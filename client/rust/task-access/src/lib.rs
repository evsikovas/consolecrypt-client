//! One short-lived local endpoint per approved task. TLS pins the issuing GUI's
//! ephemeral certificate. The independent random bearer authorizes one task.
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
use rustls::{
    pki_types::{CertificateDer, PrivatePkcs8KeyDer, ServerName},
    ClientConfig, RootCertStore, ServerConfig,
};
use serde_json::Value;
use std::{future::Future, io, net::Ipv4Addr, sync::Arc, time::Duration};
use subtle::ConstantTimeEq;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    time::timeout,
};
use tokio_rustls::{TlsAcceptor, TlsConnector};
use zeroize::Zeroizing;

const SERVER_NAME: &str = "localhost";
const MAX_REPLY: usize = 32768;
pub const GRANT_LIFETIME: Duration = Duration::from_secs(900);

fn invalid() -> io::Error {
    io::Error::other("invalid task access")
}
pub fn valid_id(id: &str) -> bool {
    id.len() == 32
        && id
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Operation {
    Start = 1,
    Status = 2,
    Result = 3,
}

pub struct Endpoint {
    listener: TcpListener,
    tls: TlsAcceptor,
    token: Zeroizing<[u8; 32]>,
    id: String,
}
impl std::fmt::Debug for Endpoint {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Endpoint")
            .field("id", &self.id)
            .finish_non_exhaustive()
    }
}

impl Endpoint {
    pub async fn new(id: &str) -> io::Result<(Self, String)> {
        if !valid_id(id) {
            return Err(invalid());
        }
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
        let port = listener.local_addr()?.port();
        let mut token = Zeroizing::new([0; 32]);
        getrandom::fill(token.as_mut()).map_err(|_| invalid())?;
        let key = rcgen::generate_simple_self_signed(vec![SERVER_NAME.to_owned()])
            .map_err(io::Error::other)?;
        let certificate = key.cert.der().clone();
        let server =
            ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
                .with_protocol_versions(&[&rustls::version::TLS13])
                .map_err(io::Error::other)?
                .with_no_client_auth()
                .with_single_cert(
                    vec![certificate.clone()],
                    PrivatePkcs8KeyDer::from(key.signing_key.serialize_der()).into(),
                )
                .map_err(io::Error::other)?;
        let ticket = format!(
            "cct1.{port}.{id}.{}.{}",
            B64.encode(&token[..]),
            B64.encode(certificate.as_ref())
        );
        Ok((
            Self {
                listener,
                tls: TlsAcceptor::from(Arc::new(server)),
                token,
                id: id.into(),
            },
            ticket,
        ))
    }

    /// The caller cancels this future when the original SSH transport, profile
    /// or unlocked vault closes. Serial requests also bound remote work.
    pub async fn serve<F, Fut>(self, call: F)
    where
        F: Fn(Operation) -> Fut,
        Fut: Future<Output = Value>,
    {
        let _ = timeout(GRANT_LIFETIME, async {
            while let Ok((socket, _)) = self.listener.accept().await {
                let Ok(Ok((mut conn, request))) = timeout(Duration::from_secs(2), async {
                    let mut conn = self.tls.accept(socket).await?;
                    let mut request = Zeroizing::new([0u8; 65]);
                    conn.read_exact(&mut request[..]).await?;
                    Ok::<_, io::Error>((conn, request))
                })
                .await
                else {
                    continue;
                };
                if !bool::from(self.token[..].ct_eq(&request[..32]))
                    || self.id.as_bytes() != &request[33..]
                {
                    continue;
                }
                let op = match request[32] {
                    1 => Operation::Start,
                    2 => Operation::Status,
                    3 => Operation::Result,
                    _ => continue,
                };
                let Ok(value) = timeout(Duration::from_secs(20), call(op)).await else {
                    continue;
                };
                let Ok(bytes) = serde_json::to_vec(&value) else {
                    continue;
                };
                if bytes.len() <= MAX_REPLY {
                    let _ = timeout(Duration::from_secs(2), async {
                        conn.write_u32(bytes.len() as u32).await?;
                        conn.write_all(&bytes).await?;
                        conn.shutdown().await
                    })
                    .await;
                }
            }
        })
        .await;
    }
}

pub async fn request(ticket: &str, id: &str, operation: Operation) -> io::Result<Value> {
    if ticket.len() > 4096 || !valid_id(id) {
        return Err(invalid());
    }
    let mut parts = ticket.trim().split('.');
    if parts.next() != Some("cct1") {
        return Err(invalid());
    }
    let port: u16 = parts
        .next()
        .and_then(|v| v.parse().ok())
        .filter(|p| *p != 0)
        .ok_or_else(invalid)?;
    if parts.next() != Some(id) {
        return Err(invalid());
    }
    let token = Zeroizing::new(
        B64.decode(parts.next().ok_or_else(invalid)?)
            .map_err(|_| invalid())?,
    );
    let cert = B64
        .decode(parts.next().ok_or_else(invalid)?)
        .map_err(|_| invalid())?;
    if parts.next().is_some() || token.len() != 32 {
        return Err(invalid());
    }
    let mut roots = RootCertStore::empty();
    roots
        .add(CertificateDer::from(cert))
        .map_err(|_| invalid())?;
    let cfg =
        ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_protocol_versions(&[&rustls::version::TLS13])
            .map_err(io::Error::other)?
            .with_root_certificates(roots)
            .with_no_client_auth();
    timeout(Duration::from_secs(25), async {
        let socket = TcpStream::connect((Ipv4Addr::LOCALHOST, port)).await?;
        let mut conn = TlsConnector::from(Arc::new(cfg))
            .connect(
                ServerName::try_from(SERVER_NAME).map_err(|_| invalid())?,
                socket,
            )
            .await?;
        let mut frame = Zeroizing::new([0u8; 65]);
        frame[..32].copy_from_slice(&token);
        frame[32] = operation as u8;
        frame[33..].copy_from_slice(id.as_bytes());
        conn.write_all(&frame[..]).await?;
        let len = conn.read_u32().await? as usize;
        if len > MAX_REPLY {
            return Err(invalid());
        }
        let mut bytes = vec![0; len];
        conn.read_exact(&mut bytes).await?;
        serde_json::from_slice(&bytes).map_err(io::Error::other)
    })
    .await?
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn pin_token_and_id_are_independently_required() {
        let id = "11111111111111111111111111111111";
        let (server, grant) = Endpoint::new(id).await.unwrap();
        let (_other, other) = Endpoint::new(id).await.unwrap();
        let run = tokio::spawn(
            server.serve(|_| async { serde_json::json!({"state":"finished","exit_code":7}) }),
        );
        assert_eq!(
            request(&grant, id, Operation::Status).await.unwrap()["exit_code"],
            7
        );
        let mut parts: Vec<_> = grant.split('.').collect();
        let foreign: Vec<_> = other.split('.').collect();
        parts[3] = foreign[3];
        assert!(request(&parts.join("."), id, Operation::Result)
            .await
            .is_err());
        parts[3] = grant.split('.').nth(3).unwrap();
        parts[4] = foreign[4];
        assert!(request(&parts.join("."), id, Operation::Start)
            .await
            .is_err());
        assert!(
            request(&grant, "22222222222222222222222222222222", Operation::Start)
                .await
                .is_err()
        );
        run.abort();
    }
}
