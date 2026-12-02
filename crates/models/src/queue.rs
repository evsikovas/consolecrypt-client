//! Portable broker endpoint metadata. Secret material is stored separately.
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    Kafka,
    Redpanda,
    Rabbitmq,
    Bullmq,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Connection {
    pub kind: Kind,
    pub host: String,
    pub port: u16,
    pub tls: bool,
    #[serde(default)]
    pub username: String,
    #[serde(default)]
    pub sasl: Sasl,
    #[serde(default)]
    pub database: u8,
    #[serde(default = "default_prefix")]
    pub prefix: String,
}
fn default_prefix() -> String {
    "bull".into()
}
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Sasl {
    #[default]
    None,
    Plain,
    Scram256,
    Scram512,
}
