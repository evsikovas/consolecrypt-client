use super::*;
use reqwest::{Client, Method, StatusCode};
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
        let method = if body.is_some() {
            Method::POST
        } else {
            Method::GET
        };
        self.request(method, path, query, body.as_ref()).await
    }

    pub(crate) async fn request<T: serde::Serialize>(
        &self,
        method: Method,
        path: &[&str],
        query: &[(&str, String)],
        body: Option<&T>,
    ) -> Result<Value> {
        self.request_conditional(method, path, query, body, false)
            .await
    }

    pub(crate) async fn request_conditional<T: serde::Serialize>(
        &self,
        method: Method,
        path: &[&str],
        query: &[(&str, String)],
        body: Option<&T>,
        create_only: bool,
    ) -> Result<Value> {
        if path.iter().any(|s| {
            s.is_empty()
                || s.len() > 2048
                || s.chars().any(char::is_control)
                || matches!(*s, "." | "..")
        }) {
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
        let writes = method != Method::GET;
        let mut request = self.client.request(method, url);
        if create_only {
            request = request.header(reqwest::header::IF_NONE_MATCH, "*");
        }
        if let Some(value) = body {
            request = request.json(value);
        }
        let mut response = request
            .basic_auth(&self.user, Some(self.pass.expose_secret()))
            .send()
            .await
            .map_err(transport)?;
        match response.status() {
            StatusCode::UNAUTHORIZED => return Err(Error::Authentication),
            StatusCode::FORBIDDEN => return Err(Error::Forbidden),
            StatusCode::NOT_FOUND => return Err(Error::NotFound),
            StatusCode::BAD_REQUEST => return Err(Error::Invalid),
            StatusCode::PRECONDITION_FAILED if create_only => return Err(Error::Exists),
            StatusCode::CONFLICT | StatusCode::PRECONDITION_FAILED => {
                return Err(Error::Precondition)
            }
            s if writes && s.is_server_error() => return Err(Error::UnknownOutcome),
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
        if bytes.is_empty() {
            return Ok(Value::Null);
        }
        serde_json::from_slice(&bytes).map_err(|_| if writes { Error::UnknownOutcome } else { Error::Protocol })
    }
    pub async fn inspect(&self, req: Request) -> Result<Value> {
        let fields = "name,vhost,messages_ready,messages_unacknowledged,consumers,type,state";
        match req {
            Request::RabbitOverview => self.overview().await,
            Request::RabbitList {
                resource,
                page,
                page_size,
            } => self.management_list(resource, page, page_size).await,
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
