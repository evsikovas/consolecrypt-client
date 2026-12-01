use super::*;
use krafka::{
    admin::{ListConsumerGroupOffsetsOptions, OffsetSpec},
    auth::{AuthConfig, TlsConfig},
    consumer::{AutoOffsetReset, TopicPartition},
    Kafka, KrafkaError,
};
use secrecy::ExposeSecret;
use serde_json::json;

fn classify(e: KrafkaError) -> Error {
    match e {
        KrafkaError::Auth { .. } => Error::Authentication,
        KrafkaError::Network(_) => Error::Network,
        KrafkaError::Timeout { .. } => Error::Timeout,
        KrafkaError::Config { .. } => Error::Invalid,
        KrafkaError::Broker { code, .. } if matches!(i16::from(code), 29..=31 | 53 | 65) => {
            Error::Forbidden
        }
        _ => Error::Protocol,
    }
}
pub async fn connect(c: &Connection, password: &SecretString) -> Result<Kafka> {
    let url = c.url("tcp")?;
    let mut auth = match c.sasl {
        Sasl::None => AuthConfig::plaintext(),
        Sasl::Plain => AuthConfig::sasl_plain(&c.username, password.expose_secret()),
        Sasl::Scram256 => AuthConfig::sasl_scram_sha256(&c.username, password.expose_secret()),
        Sasl::Scram512 => AuthConfig::sasl_scram_sha512(&c.username, password.expose_secret()),
    };
    if c.tls {
        auth = auth.with_tls(TlsConfig::new());
    }
    Kafka::builder(format!(
        "{}:{}",
        url.host_str().ok_or(Error::Invalid)?,
        c.port
    ))
    .client_id("consolecrypt-queues")
    .security(auth)
    .connect_timeout(Duration::from_secs(5))
    .request_timeout(Duration::from_secs(8))
    .max_response_size(MAX_BYTES)
    .connect()
    .await
    .map_err(classify)
}

async fn topic(k: &Kafka, name: &str) -> Result<krafka::admin::TopicDescription> {
    k.admin()
        .describe_topics([name], Default::default())
        .await
        .map_err(classify)?
        .remove(name)
        .ok_or(Error::Protocol)?
        .map_err(classify)
}
// Offsets outside the retained log are not a measurable backlog.
fn partition_lag(first: Option<i64>, committed: Option<i64>, end: Option<i64>) -> Option<i64> {
    let (first, committed, end) = (first?, committed?, end?);
    (0 <= first && first <= committed && committed <= end).then(|| end - committed)
}

pub async fn inspect(k: &Kafka, req: Request) -> Result<Value> {
    let admin = k.admin();
    let rows = match req {
        Request::List => {
            let mut names = admin
                .list_topics(Default::default())
                .await
                .map_err(classify)?;
            if names.len() > MAX_ROWS {
                return Err(Error::Limit);
            }
            names.sort();
            names.into_iter().map(|name| json!({"name":name})).collect()
        }
        Request::Detail { name, .. } => {
            let t = topic(k, &name).await?;
            let keys: Vec<_> = t
                .partitions
                .iter()
                .map(|p| TopicPartition::new(&name, p.partition))
                .collect();
            let (low, high) = tokio::try_join!(
                admin.list_offsets(
                    keys.iter().cloned().map(|k| (k, OffsetSpec::Earliest)),
                    Default::default()
                ),
                admin.list_offsets(
                    keys.iter().cloned().map(|k| (k, OffsetSpec::Latest)),
                    Default::default()
                )
            )
            .map_err(classify)?;
            let mut out = Vec::new();
            for (p, key) in t.partitions.iter().zip(keys) {
                let first = low
                    .get(&key)
                    .and_then(|r| r.as_ref().ok())
                    .map(|r| r.offset);
                let end = high
                    .get(&key)
                    .and_then(|r| r.as_ref().ok())
                    .map(|r| r.offset);
                out.push(json!({"partition":p.partition,"leader":p.leader,"replicas":p.replicas,"isr":p.isr,"first":first,"end":end}));
            }
            out
        }
        Request::Groups => {
            let mut out = Vec::new();
            for groups in admin
                .list_consumer_groups(Default::default())
                .await
                .map_err(classify)?
                .into_values()
            {
                for g in groups.map_err(classify)? {
                    out.push(json!({"name":g.group_id,"state":g.state}));
                }
            }
            out.sort_by(|a, b| a["name"].as_str().cmp(&b["name"].as_str()));
            out
        }
        Request::Lag { name, group } => {
            let t = topic(k, &name).await?;
            let keys: Vec<_> = t
                .partitions
                .iter()
                .map(|p| TopicPartition::new(&name, p.partition))
                .collect();
            let (commits, low, high) = tokio::try_join!(
                admin.list_consumer_group_offsets(
                    group,
                    ListConsumerGroupOffsetsOptions::default().partitions(keys.clone())
                ),
                admin.list_offsets(
                    keys.iter().cloned().map(|k| (k, OffsetSpec::Earliest)),
                    Default::default()
                ),
                admin.list_offsets(
                    keys.iter().cloned().map(|k| (k, OffsetSpec::Latest)),
                    Default::default()
                )
            )
            .map_err(classify)?;
            keys.iter()
                .map(|key| {
                    let first = low.get(key).and_then(|r| r.as_ref().ok()).map(|r| r.offset);
                    let end = high
                        .get(key)
                        .and_then(|r| r.as_ref().ok())
                        .map(|r| r.offset);
                    let commit = commits
                        .get(key)
                        .and_then(|r| r.as_ref().ok())
                        .and_then(|r| r.offset);
                    let lag = partition_lag(first, commit, end);
                    json!({"partition":key.partition,"committed":commit,"end":end,"lag":lag})
                })
                .collect()
        }
        Request::Messages { name, partition } if partition >= 0 => {
            let consumer = k
                .consumer_without_group()
                .auto_offset_reset(AutoOffsetReset::Earliest)
                .fetch_max_bytes(1024 * 1024)
                .max_poll_records(20)
                .build()
                .await
                .map_err(classify)?;
            consumer
                .assign(&name, vec![partition])
                .await
                .map_err(classify)?;
            let records = consumer.poll(Duration::from_secs(3)).await;
            consumer.close().await.map_err(classify)?;
            records.map_err(classify)?.into_iter().take(20).map(|r|json!({
                "offset":r.offset,"partition":r.partition,"timestamp":r.timestamp,
                "key":r.key.as_deref().map(bounded_text),"value":r.value.as_deref().map(bounded_text)
            })).collect()
        }
        _ => return Err(Error::Invalid),
    };
    Ok(Value::Array(rows))
}

#[cfg(test)]
mod tests {
    use super::partition_lag;

    #[test]
    fn only_valid_commits_have_measurable_lag() {
        assert_eq!(partition_lag(Some(2), Some(3), Some(10)), Some(7));
        assert_eq!(partition_lag(Some(2), Some(10), Some(10)), Some(0));
        for offset in [None, Some(-1), Some(1), Some(11)] {
            assert_eq!(partition_lag(Some(2), offset, Some(10)), None);
        }
        assert_eq!(partition_lag(None, Some(3), Some(10)), None);
        assert_eq!(partition_lag(Some(2), Some(3), None), None);
    }
}
