use super::*;
use reqwest::{Client, StatusCode};
use secrecy::ExposeSecret;
use serde_json::json;

pub struct Rabbit {
    root: Url,
    client: Client,
    user: String,
    pass: SecretString,
}
fn transport(e: reqwest::Error) -> Error {
    if e.is_timeout() {
        Error::Timeout
    } else {
        Error::Network
    }
}
impl Rabbit {
    pub async fn connect(c: &Connection, pass: SecretString) -> Result<Self> {
        let root = c.url(if c.tls { "https" } else { "http" })?;
        let client = Client::builder()
            .timeout(DEADLINE)
            .redirect(reqwest::redirect::Policy::none())
            .retry(reqwest::retry::never())
            .no_proxy()
            .build()
            .map_err(transport)?;
        let r = Self {
            root,
            client,
            user: c.username.clone(),
            pass,
        };
        r.call(&["whoami"], &[], None).await?;
        Ok(r)
    }
    async fn call(
        &self,
        path: &[&str],
        query: &[(&str, String)],
        body: Option<Value>,
    ) -> Result<Value> {
        if path
            .iter()
            .any(|s| s.is_empty() || matches!(*s, "." | ".."))
        {
            return Err(Error::Invalid);
        }
        let mut url = self.root.clone();
        url.path_segments_mut()
            .map_err(|_| Error::Invalid)?
            .clear()
            .push("api")
            .extend(path.iter().copied());
        if !query.is_empty() {
            url.query_pairs_mut()
                .extend_pairs(query.iter().map(|(k, v)| (*k, v)));
        }
        let request = if let Some(value) = body {
            self.client.post(url).json(&value)
        } else {
            self.client.get(url)
        };
        let mut response = request
            .basic_auth(&self.user, Some(self.pass.expose_secret()))
            .send()
            .await
            .map_err(transport)?;
        match response.status() {
            StatusCode::UNAUTHORIZED => return Err(Error::Authentication),
            StatusCode::FORBIDDEN => return Err(Error::Forbidden),
            s if !s.is_success() => return Err(Error::Protocol),
            _ => {}
        }
        let mut bytes = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(transport)? {
            if bytes.len() + chunk.len() > MAX_BYTES {
                return Err(Error::Limit);
            }
            bytes.extend_from_slice(&chunk);
        }
        serde_json::from_slice(&bytes).map_err(|_| Error::Protocol)
    }
    pub async fn inspect(&self, req: Request) -> Result<Value> {
        let fields = "name,vhost,messages_ready,messages_unacknowledged,consumers,type,state";
        match req {
            Request::List => {
                let mut out = Vec::new();
                for page in 1.. {
                    let result = self
                        .call(
                            &["queues"],
                            &[
                                ("page", page.to_string()),
                                ("page_size", "100".into()),
                                ("pagination", "true".into()),
                                ("columns", fields.into()),
                            ],
                            None,
                        )
                        .await?;
                    let items = result["items"].as_array().ok_or(Error::Protocol)?;
                    out.extend(items.iter().map(summary));
                    if out.len() > MAX_ROWS {
                        return Err(Error::Limit);
                    }
                    if page >= result["page_count"].as_u64().ok_or(Error::Protocol)? {
                        break;
                    }
                }
                Ok(Value::Array(out))
            }
            Request::Detail { name, vhost } => {
                let queue = self.call(&["queues", &vhost, &name], &[], None).await?;
                let mut detail = summary(&queue);
                let stats = &queue["message_stats"];
                for (field, metric) in [
                    ("publishedPerSecond", "publish_details"),
                    ("ackedPerSecond", "ack_details"),
                ] {
                    if let Some(rate) = stats[metric]["rate"].as_f64() {
                        detail[field] = json!(rate);
                    }
                }
                Ok(json!([detail]))
            }
            Request::Sample {
                name,
                vhost,
                confirmed: true,
            } => {
                let records=self.call(&["queues",&vhost,&name,"get"],&[],Some(json!({"count":1,"ackmode":"ack_requeue_true","encoding":"auto","truncate":4096}))).await?;
                Ok(Value::Array(records.as_array().ok_or(Error::Protocol)?.iter().take(1).map(|r|json!({
                    "routing_key":r["routing_key"],"exchange":r["exchange"],"encoding":r["payload_encoding"],
                    "bytes":r["payload_bytes"],"value":r["payload"]
                })).collect()))
            }
            _ => Err(Error::Invalid),
        }
    }
}
fn summary(q: &Value) -> Value {
    json!({"name":q["name"],"vhost":q["vhost"],"ready":q["messages_ready"],"unacked":q["messages_unacknowledged"],"consumers":q["consumers"],"type":q["type"],"state":q["state"]})
}
