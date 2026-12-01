use super::*;
use redis::{aio::MultiplexedConnection, cmd};
use secrecy::ExposeSecret;
use serde_json::json;
use std::collections::BTreeSet;

const STATES: [(&str, bool); 8] = [
    ("wait", true),
    ("active", true),
    ("paused", true),
    ("delayed", false),
    ("failed", false),
    ("completed", false),
    ("prioritized", false),
    ("waiting-children", false),
];
pub struct Bull {
    redis: MultiplexedConnection,
    prefix: String,
}
fn classify(e: redis::RedisError) -> Error {
    if e.is_timeout() {
        Error::Timeout
    } else if matches!(e.kind(), redis::ErrorKind::AuthenticationFailed) {
        Error::Authentication
    } else if e.is_io_error() {
        Error::Network
    } else {
        match e.code() {
            Some("WRONGPASS" | "NOAUTH") => Error::Authentication,
            Some("NOPERM") => Error::Forbidden,
            _ => Error::Protocol,
        }
    }
}
impl Bull {
    pub async fn connect(c: &Connection, pass: &SecretString) -> Result<Self> {
        if c.prefix.is_empty()
            || c.prefix.len() > 128
            || c.prefix.contains(['*', '?', '[', ']', '\\'])
        {
            return Err(Error::Invalid);
        }
        // redis-rs uses the process-wide provider; the client also links AWS-LC.
        if c.tls {
            let _ = rustls::crypto::ring::default_provider().install_default();
        }
        let mut url = c.url(if c.tls { "rediss" } else { "redis" })?;
        url.set_username(&c.username).map_err(|_| Error::Invalid)?;
        if !pass.expose_secret().is_empty() {
            url.set_password(Some(pass.expose_secret()))
                .map_err(|_| Error::Invalid)?;
        }
        url.set_path(&c.database.to_string());
        let redis = redis::Client::open(url)
            .map_err(classify)?
            .get_multiplexed_async_connection()
            .await
            .map_err(classify)?;
        let b = Self {
            redis,
            prefix: c.prefix.clone(),
        };
        cmd("PING")
            .query_async::<String>(&mut b.redis.clone())
            .await
            .map_err(classify)?;
        Ok(b)
    }
    fn base(&self, name: &str) -> Result<String> {
        if name.is_empty() || name.contains(':') || name.len() > 512 {
            return Err(Error::Invalid);
        }
        Ok(format!("{}:{name}:", self.prefix))
    }
    pub async fn inspect(&self, req: Request) -> Result<Value> {
        let mut conn = self.redis.clone();
        match req {
            Request::List => {
                let prefix = format!("{}:", self.prefix);
                let mut cursor = 0u64;
                let mut names = BTreeSet::new();
                loop {
                    let (next, keys): (u64, Vec<String>) = cmd("SCAN")
                        .arg(cursor)
                        .arg("MATCH")
                        .arg(format!("{prefix}*:meta"))
                        .arg("COUNT")
                        .arg(256)
                        .query_async(&mut conn)
                        .await
                        .map_err(classify)?;
                    for key in keys {
                        if let Some(name) = key
                            .strip_prefix(&prefix)
                            .and_then(|s| s.strip_suffix(":meta"))
                            .filter(|s| !s.is_empty() && !s.contains(':'))
                        {
                            names.insert(name.to_owned());
                        }
                    }
                    if names.len() > MAX_ROWS {
                        return Err(Error::Limit);
                    }
                    cursor = next;
                    if cursor == 0 {
                        break;
                    }
                }
                Ok(json!(names
                    .into_iter()
                    .map(|name| json!({"name":name}))
                    .collect::<Vec<_>>()))
            }
            Request::Detail { name, .. } => {
                let base = self.base(&name)?;
                let mut pipe = redis::pipe();
                for (state, list) in STATES {
                    pipe.cmd(if list { "LLEN" } else { "ZCARD" })
                        .arg(format!("{base}{state}"));
                }
                let counts: Vec<u64> = pipe.query_async(&mut conn).await.map_err(classify)?;
                Ok(json!(STATES
                    .iter()
                    .zip(counts)
                    .map(|((state, _), count)| json!({"state":state,"count":count}))
                    .collect::<Vec<_>>()))
            }
            Request::Jobs { name, state } => {
                let base = self.base(&name)?;
                let (_, list) = STATES
                    .iter()
                    .find(|(s, _)| *s == state)
                    .ok_or(Error::Invalid)?;
                let ids: Vec<String> = cmd(if *list { "LRANGE" } else { "ZREVRANGE" })
                    .arg(format!("{base}{state}"))
                    .arg(0)
                    .arg(19)
                    .query_async(&mut conn)
                    .await
                    .map_err(classify)?;
                let mut out = Vec::new();
                for id in ids {
                    if id == "0" || id.starts_with("0:") {
                        continue;
                    }
                    let row: Vec<Option<Vec<u8>>> = cmd("HMGET")
                        .arg(format!("{base}{id}"))
                        .arg(&["name", "failedReason", "atm", "timestamp"][..])
                        .query_async(&mut conn)
                        .await
                        .map_err(classify)?;
                    if row[0].is_none() {
                        continue;
                    }
                    let field = |i: usize| row[i].as_deref().map(bounded_text);
                    out.push(json!({"id":id,"name":field(0),"failedReason":field(1),"attempts":field(2),"timestamp":field(3)}));
                }
                Ok(Value::Array(out))
            }
            _ => Err(Error::Invalid),
        }
    }
}
