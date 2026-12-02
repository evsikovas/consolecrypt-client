//! Direct, bounded broker inspection shared by every ConsoleCrypt client.
mod bull;
mod kafka;
mod rabbit;
mod rabbit_admin;
mod rabbit_management;
pub use rabbit_admin::RabbitOperation;
pub use rabbit_management::RabbitResource;

use secrecy::SecretString;
use serde::Deserialize;
use serde_json::Value;
use std::time::Duration;
use url::{Host, Url};

pub use cc_models::queue::{Connection, Kind, Sasl};

#[derive(Debug, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum Request {
    List,
    Detail {
        name: String,
        #[serde(default)]
        vhost: String,
    },
    Groups,
    RabbitOverview,
    RabbitList {
        resource: RabbitResource,
        page: u32,
        #[serde(default = "rabbit_management::default_page_size")]
        page_size: u32,
    },
    Lag {
        name: String,
        group: String,
    },
    Messages {
        name: String,
        partition: i32,
    },
    Sample {
        name: String,
        vhost: String,
        confirmed: bool,
    },
    Jobs {
        name: String,
        state: String,
    },
}

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum Error {
    #[error("invalid")]
    Invalid,
    #[error("authentication")]
    Authentication,
    #[error("forbidden")]
    Forbidden,
    #[error("not_found")]
    NotFound,
    #[error("exists")]
    Exists,
    #[error("precondition")]
    Precondition,
    #[error("unknown_outcome")]
    UnknownOutcome,
    #[error("network")]
    Network,
    #[error("timeout")]
    Timeout,
    #[error("limit")]
    Limit,
    #[error("protocol")]
    Protocol,
}
pub type Result<T> = std::result::Result<T, Error>;
pub(crate) const DEADLINE: Duration = Duration::from_secs(15);
pub(crate) const MAX_BYTES: usize = 4 * 1024 * 1024;
pub(crate) const MAX_ROWS: usize = 4096;

pub fn validate_connection(c: &Connection) -> Result<()> {
    c.url("tcp")?;
    if c.host.len() > 255 || c.username.len() > 512 || c.prefix.len() > 512 || (c.kind == Kind::Bullmq && c.prefix.is_empty()) { return Err(Error::Invalid); }
    Ok(())
}

trait ConnectionUrl { fn url(&self, scheme: &str) -> Result<Url>; }
impl ConnectionUrl for Connection {
    fn url(&self, scheme: &str) -> Result<Url> {
        let host = self
            .host
            .trim()
            .trim_start_matches('[')
            .trim_end_matches(']');
        if self.port == 0
            || host.is_empty()
            || host
                .chars()
                .any(|c| c.is_whitespace() || "/?#@%\\".contains(c))
        {
            return Err(Error::Invalid);
        }
        let host = if let Ok(ip) = host.parse::<std::net::Ipv6Addr>() {
            format!("[{ip}]")
        } else {
            Host::parse(host).map_err(|_| Error::Invalid)?.to_string()
        };
        Url::parse(&format!("{scheme}://{host}:{}/", self.port)).map_err(|_| Error::Invalid)
    }
}

enum Driver {
    Kafka(krafka::Kafka),
    Rabbit(rabbit::Rabbit),
    Bull(bull::Bull),
}
pub struct Broker(Driver);
impl std::fmt::Debug for Broker {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Broker(..)")
    }
}
impl Broker {
    pub async fn connect(c: Connection, password: SecretString) -> Result<Self> {
        tokio::time::timeout(DEADLINE, async {
            let driver = match c.kind {
                Kind::Kafka | Kind::Redpanda => Driver::Kafka(kafka::connect(&c, &password).await?),
                Kind::Rabbitmq => Driver::Rabbit(rabbit::Rabbit::connect(&c, password).await?),
                Kind::Bullmq => Driver::Bull(bull::Bull::connect(&c, &password).await?),
            };
            Ok(Self(driver))
        })
        .await
        .map_err(|_| Error::Timeout)?
    }
    pub async fn inspect(&self, request: Request) -> Result<Value> {
        tokio::time::timeout(DEADLINE, async {
            match &self.0 {
                Driver::Kafka(k) => kafka::inspect(k, request).await,
                Driver::Rabbit(r) => r.inspect(request).await,
                Driver::Bull(b) => b.inspect(request).await,
            }
        })
        .await
        .map_err(|_| Error::Timeout)?
    }

    pub async fn rabbit_admin(&self, operation: RabbitOperation, password: Option<SecretString>) -> Result<Value> {
        let Driver::Rabbit(rabbit) = &self.0 else {
            return Err(Error::Invalid);
        };
        tokio::time::timeout(DEADLINE, rabbit.administer(operation, password))
            .await.map_err(|_| Error::Timeout)?
    }
}

fn bounded_text(value: &[u8]) -> String {
    let n = value.len().min(4096);
    let mut text = match std::str::from_utf8(&value[..n]) {
        Ok(v) => v.to_owned(),
        Err(_) => {
            use base64::Engine;
            format!(
                "base64:{}",
                base64::engine::general_purpose::STANDARD.encode(&value[..n])
            )
        }
    };
    if n < value.len() {
        text.push('…');
    }
    text
}
