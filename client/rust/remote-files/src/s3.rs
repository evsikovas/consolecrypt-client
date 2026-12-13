use crate::{valid_name, Entry, Error, Page, Result, PREVIEW_BYTES};
use cc_models::storage::S3 as Config;
use reqwest::{header, Body, RequestBuilder, Response, Url};
use rusty_s3::{actions::ListObjectsV2, Bucket, Credentials, S3Action, UrlStyle};
use secrecy::{ExposeSecret, SecretString};
use std::time::Duration;
use tokio::{fs::File, io::AsyncWriteExt};

const SIGN_FOR: Duration = Duration::from_secs(300);
pub struct Client {
    http: reqwest::Client,
    bucket: Bucket,
    credentials: Credentials,
}
fn transport(e: reqwest::Error) -> Error {
    if e.is_timeout() {
        Error::Timeout
    } else {
        Error::Network
    }
}
async fn send(request: RequestBuilder) -> Result<Response> {
    let reply = request.send().await.map_err(transport)?;
    match reply.status().as_u16() {
        200..=299 => Ok(reply),
        401 | 403 => Err(Error::Denied),
        404 => Err(Error::Missing),
        409 | 412 => Err(Error::Exists),
        408 | 504 => Err(Error::Timeout),
        _ => Err(Error::Protocol),
    }
}
async fn limited(mut response: Response, limit: usize, overflow: Error) -> Result<Vec<u8>> {
    let mut buffer = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(transport)? {
        if chunk.len() > limit - buffer.len() {
            return Err(overflow);
        }
        buffer.extend_from_slice(&chunk);
    }
    Ok(buffer)
}

pub(crate) fn url(c: &Config) -> Result<Url> {
    let url = Url::parse(&c.endpoint).map_err(|_| Error::Invalid)?;
    if !matches!(url.scheme(), "http" | "https")
        || !url.has_host()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
        || !valid_name(&c.bucket)
        || c.bucket.len() > 63
        || c.region.is_empty()
        || c.access_key.is_empty()
        || (url.scheme() == "http"
            && !match url.host_str() {
                Some(name) if name.eq_ignore_ascii_case("localhost") => true,
                Some(name) => name
                    .trim_start_matches('[')
                    .trim_end_matches(']')
                    .parse::<std::net::IpAddr>()
                    .is_ok_and(|address| address.is_loopback()),
                None => false,
            })
    {
        return Err(Error::Invalid);
    }
    Ok(url)
}
impl Client {
    pub fn new(c: Config, secret: SecretString) -> Result<Self> {
        let url = url(&c)?;
        if secret.expose_secret().is_empty() {
            return Err(Error::Invalid);
        }
        let bucket =
            Bucket::new(url, UrlStyle::Path, c.bucket, c.region).map_err(|_| Error::Invalid)?;
        let http = reqwest::Client::builder()
            .connect_timeout(Duration::from_secs(15))
            .read_timeout(Duration::from_secs(60))
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .map_err(|_| Error::Network)?;
        Ok(Self {
            http,
            bucket,
            credentials: Credentials::new(c.access_key, secret.expose_secret()),
        })
    }
    pub async fn list(&self, path: &str, cursor: Option<String>) -> Result<Page> {
        let prefix = if path.is_empty() {
            String::new()
        } else {
            format!("{path}/")
        };
        let mut action = self.bucket.list_objects_v2(Some(&self.credentials));
        action.with_prefix(prefix.as_str());
        action.with_delimiter("/");
        action.with_max_keys(500);
        if let Some(token) = cursor {
            action.with_continuation_token(token);
        }
        let response = send(self.http.get(action.sign(SIGN_FOR))).await?;
        let xml = limited(response, 4 * 1024 * 1024, Error::Protocol).await?;
        let page =
            ListObjectsV2::parse_response(std::str::from_utf8(&xml).map_err(|_| Error::Protocol)?)
                .map_err(|_| Error::Protocol)?;
        let mut entries = Vec::new();
        for row in page.common_prefixes {
            if let Some(name) = row
                .prefix
                .strip_prefix(&prefix)
                .and_then(|s| s.strip_suffix('/'))
                .filter(|s| valid_name(s))
            {
                entries.push(Entry {
                    name: name.into(),
                    kind: "folder",
                    size: None,
                });
            }
        }
        for row in page.contents {
            if let Some(name) = row.key.strip_prefix(&prefix).filter(|s| valid_name(s)) {
                entries.push(Entry {
                    name: name.into(),
                    kind: "file",
                    size: row.size,
                });
            }
        }
        Ok(Page {
            entries,
            next: page.next_continuation_token,
        })
    }

    pub async fn preview(&self, path: &str) -> Result<Vec<u8>> {
        let url = self
            .bucket
            .get_object(Some(&self.credentials), path)
            .sign(SIGN_FOR);
        // A capped reader handles empty objects as well as servers that ignore Range.
        limited(
            send(self.http.get(url)).await?,
            PREVIEW_BYTES,
            Error::Preview,
        )
        .await
    }
    pub async fn download(&self, path: &str, file: &mut File) -> Result<()> {
        let url = self
            .bucket
            .get_object(Some(&self.credentials), path)
            .sign(SIGN_FOR);
        let mut response = send(self.http.get(url)).await?;
        while let Some(chunk) = response.chunk().await.map_err(transport)? {
            file.write_all(&chunk).await.map_err(|_| Error::Local)?;
        }
        Ok(())
    }
    async fn put(&self, path: &str, body: Body, len: u64, replace: bool) -> Result<()> {
        // Older RGW versions ignore conditional PUT. Check existing objects there too,
        // while keeping the conditional request for gateways that enforce it atomically.
        if !replace {
            let url = self
                .bucket
                .head_object(Some(&self.credentials), path)
                .sign(SIGN_FOR);
            match send(self.http.head(url)).await {
                Err(Error::Missing) => {}
                Ok(_) => return Err(Error::Exists),
                Err(e) => return Err(e),
            }
        }
        let mut action = self.bucket.put_object(Some(&self.credentials), path);
        if !replace {
            action.headers_mut().insert("if-none-match", "*");
        }
        let mut request = self
            .http
            .put(action.sign(SIGN_FOR))
            .header(header::CONTENT_LENGTH, len);
        if !replace {
            request = request.header(header::IF_NONE_MATCH, "*");
        }
        send(request.body(body)).await?;
        Ok(())
    }
    pub async fn upload(&self, path: &str, file: File, replace: bool) -> Result<()> {
        let size = file.metadata().await.map_err(|_| Error::Local)?.len();
        if size > 5 * 1024 * 1024 * 1024 {
            return Err(Error::Large);
        }
        self.put(
            path,
            Body::wrap_stream(tokio_util::io::ReaderStream::new(file)),
            size,
            replace,
        )
        .await
    }
    pub async fn mkdir(&self, path: &str) -> Result<()> {
        self.put(&format!("{path}/"), Body::from(""), 0, false)
            .await
    }
    pub async fn delete(&self, path: &str, directory: bool) -> Result<()> {
        let key = if directory {
            let page = self.list(path, None).await?;
            if !page.entries.is_empty() || page.next.is_some() {
                return Err(Error::NotEmpty);
            }
            format!("{path}/")
        } else {
            path.to_owned()
        };
        let url = self
            .bucket
            .delete_object(Some(&self.credentials), &key)
            .sign(SIGN_FOR);
        send(self.http.delete(url)).await?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn config(endpoint: &str) -> Config {
        Config {
            endpoint: endpoint.into(),
            region: "test".into(),
            bucket: "bucket".into(),
            access_key: "access".into(),
        }
    }

    #[test]
    fn plain_http_is_limited_to_loopback() {
        for endpoint in [
            "http://localhost:9000",
            "http://127.0.0.1:9000",
            "http://[::1]:9000",
            "https://storage.example.org",
        ] {
            assert_eq!(url(&config(endpoint)).map(|_| ()), Ok(()), "{endpoint}");
        }
        for endpoint in [
            "http://storage.example.org",
            "http://192.168.1.10:9000",
            "http://localhost.example.org:9000",
        ] {
            assert_eq!(url(&config(endpoint)), Err(Error::Invalid), "{endpoint}");
        }
    }
}
