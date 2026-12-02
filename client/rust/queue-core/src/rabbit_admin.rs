use crate::{rabbit::Rabbit, Error, Result};
use reqwest::Method;
use secrecy::{ExposeSecret, SecretString};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

type Fields = Map<String, Value>;

#[derive(Debug, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Destination {
    Queue,
    Exchange,
}

impl Destination {
    fn path(&self) -> &'static str {
        match self {
            Self::Queue => "q",
            Self::Exchange => "e",
        }
    }
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Encoding {
    String,
    Base64,
}

/// Native allowlist. Callers provide broker object names, never URLs, HTTP
/// methods, authorization headers or passwords in their JSON operation.
#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum RabbitOperation {
    PutUser {
        name: String,
        tags: String,
        #[serde(default)]
        create_only: bool,
    },
    DeleteUser {
        name: String,
    },
    PutPermission {
        vhost: String,
        user: String,
        configure: String,
        write: String,
        read: String,
        #[serde(default)]
        create_only: bool,
    },
    DeletePermission {
        vhost: String,
        user: String,
    },
    PutPolicy {
        vhost: String,
        name: String,
        pattern: String,
        definition: Fields,
        priority: i32,
        apply_to: String,
        #[serde(default)]
        create_only: bool,
    },
    DeletePolicy {
        vhost: String,
        name: String,
    },
    PutVhost {
        name: String,
        description: Option<String>,
        tags: Option<String>,
        #[serde(default)]
        create_only: bool,
    },
    DeleteVhost {
        name: String,
    },
    PutQueue {
        vhost: String,
        name: String,
        durable: bool,
        auto_delete: bool,
        #[serde(default)]
        arguments: Fields,
        #[serde(default)]
        create_only: bool,
    },
    DeleteQueue {
        vhost: String,
        name: String,
    },
    PutExchange {
        vhost: String,
        name: String,
        exchange_type: String,
        durable: bool,
        auto_delete: bool,
        #[serde(default)]
        internal: bool,
        #[serde(default)]
        arguments: Fields,
        #[serde(default)]
        create_only: bool,
    },
    DeleteExchange {
        vhost: String,
        name: String,
    },
    PutBinding {
        vhost: String,
        source: String,
        destination: String,
        destination_type: Destination,
        routing_key: String,
        #[serde(default)]
        arguments: Fields,
    },
    DeleteBinding {
        vhost: String,
        source: String,
        destination: String,
        destination_type: Destination,
        properties_key: String,
    },
    Publish {
        vhost: String,
        exchange: String,
        routing_key: String,
        payload: String,
        payload_encoding: Encoding,
        #[serde(default)]
        properties: Fields,
    },
    PurgeQueue {
        vhost: String,
        name: String,
    },
    CloseConnection {
        name: String,
    },
}

impl std::fmt::Debug for RabbitOperation {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        // Request bodies may contain private messages, headers or policy data.
        formatter.write_str("RabbitOperation(..)")
    }
}

impl Rabbit {
    async fn create_or_update<T: Serialize>(
        &self,
        path: &[&str],
        body: T,
        create_only: bool,
    ) -> Result<Value> {
        if create_only {
            match self
                .request::<Value>(Method::GET, path, &[("columns", "name".into())], None)
                .await
            {
                Ok(_) => return Err(Error::Exists),
                Err(Error::NotFound) => {}
                Err(err) => return Err(err),
            }
        }
        self.request_conditional(Method::PUT, path, &[], Some(&body), create_only)
            .await
    }

    async fn remove(&self, path: &[&str], conditions: &[(&str, String)]) -> Result<Value> {
        self.request::<Value>(Method::DELETE, path, conditions, None)
            .await
    }

    pub(crate) async fn administer(
        &self,
        operation: RabbitOperation,
        password: Option<SecretString>,
    ) -> Result<Value> {
        use RabbitOperation::*;
        if password.is_some() && !matches!(&operation, PutUser { .. }) {
            return Err(Error::Invalid);
        }
        match operation {
            PutUser {
                name,
                tags,
                create_only,
            } => {
                // Omitting the password in RabbitMQ's PUT clears an existing
                // user's password. Always require an explicit credential.
                let secret = password
                    .as_ref()
                    .map(ExposeSecret::expose_secret)
                    .filter(|s| !s.is_empty() && s.len() <= 4096)
                    .ok_or(Error::Invalid)?;
                #[derive(Serialize)]
                struct User<'a> {
                    tags: &'a str,
                    password: &'a str,
                }
                self.create_or_update(
                    &["users", &name],
                    User {
                        tags: &tags,
                        password: secret,
                    },
                    create_only,
                )
                .await?;
            }
            DeleteUser { name } => {
                self.remove(&["users", &name], &[]).await?;
            }
            PutPermission {
                vhost,
                user,
                configure,
                write,
                read,
                create_only,
            } => {
                self.create_or_update(
                    &["permissions", &vhost, &user],
                    json!({ "configure":configure,"write":write,"read":read }),
                    create_only,
                )
                .await?;
            }
            DeletePermission { vhost, user } => {
                self.remove(&["permissions", &vhost, &user], &[]).await?;
            }
            PutPolicy {
                vhost,
                name,
                pattern,
                definition,
                priority,
                apply_to,
                create_only,
            } => {
                self.create_or_update(&["policies", &vhost, &name], json!({ "pattern":pattern,"definition":definition,"priority":priority,"apply-to":apply_to }), create_only).await?;
            }
            DeletePolicy { vhost, name } => {
                self.remove(&["policies", &vhost, &name], &[]).await?;
            }
            PutVhost {
                name,
                description,
                tags,
                create_only,
            } => {
                let mut metadata = Fields::new();
                if let Some(value) = description {
                    metadata.insert("description".into(), Value::String(value));
                }
                if let Some(value) = tags {
                    metadata.insert("tags".into(), Value::String(value));
                }
                self.create_or_update(&["vhosts", &name], metadata, create_only)
                    .await?;
            }
            DeleteVhost { name } => {
                self.remove(&["vhosts", &name], &[]).await?;
            }
            PutQueue {
                vhost,
                name,
                durable,
                auto_delete,
                arguments,
                create_only,
            } => {
                self.create_or_update(
                    &["queues", &vhost, &name],
                    json!({ "durable":durable,"auto_delete":auto_delete,"arguments":arguments }),
                    create_only,
                )
                .await?;
            }
            DeleteQueue { vhost, name } => {
                self.remove(
                    &["queues", &vhost, &name],
                    &[("if-unused", "true".into()), ("if-empty", "true".into())],
                )
                .await?;
            }
            PutExchange {
                vhost,
                name,
                exchange_type,
                durable,
                auto_delete,
                internal,
                arguments,
                create_only,
            } => {
                self.create_or_update(&["exchanges",&vhost,&name], json!({ "type":exchange_type,"durable":durable,"auto_delete":auto_delete,"internal":internal,"arguments":arguments }), create_only).await?;
            }
            DeleteExchange { vhost, name } => {
                self.remove(
                    &["exchanges", &vhost, &name],
                    &[("if-unused", "true".into())],
                )
                .await?;
            }
            PutBinding {
                vhost,
                source,
                destination,
                destination_type,
                routing_key,
                arguments,
            } => {
                self.request(
                    Method::POST,
                    &[
                        "bindings",
                        &vhost,
                        "e",
                        &source,
                        destination_type.path(),
                        &destination,
                    ],
                    &[],
                    Some(&json!({"routing_key":routing_key,"arguments":arguments})),
                )
                .await?;
            }
            DeleteBinding {
                vhost,
                source,
                destination,
                destination_type,
                properties_key,
            } => {
                self.remove(
                    &[
                        "bindings",
                        &vhost,
                        "e",
                        &source,
                        destination_type.path(),
                        &destination,
                        &properties_key,
                    ],
                    &[],
                )
                .await?;
            }
            Publish {
                vhost,
                exchange,
                routing_key,
                payload,
                payload_encoding,
                properties,
            } => {
                let name = if exchange.is_empty() {
                    "amq.default"
                } else {
                    &exchange
                };
                let response = self.request(Method::POST, &["exchanges",&vhost,name,"publish"], &[],
                    Some(&json!({"routing_key":routing_key,"payload":payload,"payload_encoding":payload_encoding,"properties":properties}))).await?;
                let routed = response["routed"].as_bool().ok_or(Error::UnknownOutcome)?;
                return Ok(json!({ "routed":routed }));
            }
            PurgeQueue { vhost, name } => {
                self.remove(&["queues", &vhost, &name, "contents"], &[])
                    .await?;
            }
            CloseConnection { name } => {
                self.remove(&["connections", &name], &[]).await?;
            }
        }
        Ok(json!({}))
    }
}
