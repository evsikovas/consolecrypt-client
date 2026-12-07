use crate::{CliError, R};
use reqwest::{Client, Response};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::time::Duration;

fn registry_error() -> CliError {
    CliError::Usage("Could not verify the public Docker Hub tag. Retry, or use a fully qualified image pinned by digest.".into())
}

fn hub_tag(reference: &str) -> R<(String, &str)> {
    let bad = || {
        CliError::Usage(
            "Use a Docker Hub image name or a fully qualified registry image pinned by SHA-256."
                .into(),
        )
    };
    let reference = reference.strip_prefix("docker.io/").unwrap_or(reference);
    if reference.is_empty() || reference.len() > 255 {
        return Err(bad());
    }
    let (path, tag) = reference.rsplit_once(':').unwrap_or((reference, "latest"));
    if tag.is_empty()
        || tag.len() > 128
        || tag.starts_with(['-', '.'])
        || !tag
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"_.-".contains(&c))
    {
        return Err(bad());
    }
    if path
        .split_once('/')
        .is_some_and(|(first, _)| first == "localhost" || first.contains(['.', ':']))
        || !path.split('/').all(|part| {
            !part.is_empty()
                && part.as_bytes()[0].is_ascii_alphanumeric()
                && part.as_bytes()[part.len() - 1].is_ascii_alphanumeric()
                && part
                    .bytes()
                    .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || b"._-".contains(&c))
        })
    {
        return Err(bad());
    }
    Ok((
        if path.contains('/') {
            path.into()
        } else {
            format!("library/{path}")
        },
        tag,
    ))
}

async fn bounded(mut response: Response, max: usize) -> R<Vec<u8>> {
    if !response.status().is_success()
        || response
            .content_length()
            .is_some_and(|len| len > max as u64)
    {
        return Err(registry_error());
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|_| registry_error())? {
        if chunk.len() > max - bytes.len() {
            return Err(registry_error());
        }
        bytes.extend_from_slice(&chunk);
    }
    Ok(bytes)
}

#[derive(Deserialize)]
struct HubAuth {
    token: String,
}

pub(crate) async fn pin(reference: &str) -> R<String> {
    // The local broker and remote helper both validate pinned references.
    if reference.contains('@') {
        return Ok(reference.to_owned());
    }
    let (repo, tag) = hub_tag(reference)?;
    let http = Client::builder()
        .https_only(true)
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(12))
        .build()
        .map_err(|_| registry_error())?;
    let mut auth_url =
        reqwest::Url::parse("https://auth.docker.io/token").map_err(|_| registry_error())?;
    auth_url
        .query_pairs_mut()
        .append_pair("service", "registry.docker.io")
        .append_pair("scope", &format!("repository:{repo}:pull"));
    let token_response = http
        .get(auth_url)
        .send()
        .await
        .map_err(|_| registry_error())?;
    let token: HubAuth = serde_json::from_slice(&bounded(token_response, 16 * 1024).await?)
        .map_err(|_| registry_error())?;
    let url = format!("https://registry-1.docker.io/v2/{repo}/manifests/{tag}");
    let manifest = http.get(url).bearer_auth(token.token)
        .header(reqwest::header::ACCEPT, concat!("application/vnd.oci.image.index.v1+json, ",
        "application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, ",
        "application/vnd.docker.distribution.manifest.v2+json"))
        .send().await.map_err(|_| registry_error())?;
    let header = manifest
        .headers()
        .get("docker-content-digest")
        .and_then(|v| v.to_str().ok())
        .map(str::to_owned);
    let digest = format!(
        "sha256:{}",
        hex::encode(Sha256::digest(bounded(manifest, 8 * 1024 * 1024).await?))
    );
    if header.as_deref() != Some(&digest) {
        return Err(registry_error());
    }
    Ok(format!("docker.io/{repo}@{digest}"))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn short_names_expand_without_leaking_other_registries() {
        assert_eq!(hub_tag("redis:7").unwrap(), ("library/redis".into(), "7"));
        assert_eq!(
            hub_tag("docker.io/example/app").unwrap(),
            ("example/app".into(), "latest")
        );
        for other in [
            "localhost/private:1",
            "internal.company/private:1",
            "localhost:5000/private",
            "example/../app",
            "https://evil.invalid/app",
            "redis:tag?x",
            "redis:x/y",
        ] {
            assert!(hub_tag(other).is_err());
        }
    }
}
