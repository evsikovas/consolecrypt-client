//! Opt-in tests for isolated local brokers. Seed orders.events with one record
//! (Kafka/Redpanda), one ready message (RabbitMQ) or a failed job (BullMQ).
//! CC_QUEUE_{KAFKA,REDPANDA,RABBITMQ,BULLMQ}_PORT select the fixture ports.
use cc_queue_core::{Broker, Connection, Request};
use serde_json::{json, Value};

const TOPIC: &str = "orders.events";
async fn open(kind: &str) -> Broker {
    let port = std::env::var(format!("CC_QUEUE_{}_PORT", kind.to_uppercase()))
        .unwrap()
        .parse::<u16>()
        .unwrap();
    let user = if kind == "rabbitmq" {
        std::env::var("CC_QUEUE_RABBIT_USER").unwrap()
    } else {
        String::new()
    };
    let pass = if kind == "rabbitmq" {
        std::env::var("CC_QUEUE_RABBIT_PASSWORD").unwrap()
    } else {
        String::new()
    };
    let c: Connection = serde_json::from_value(
        json!({"kind":kind,"host":"127.0.0.1","port":port,"tls":false,"username":user}),
    )
    .unwrap();
    Broker::connect(c, pass.into()).await.unwrap()
}
async fn read(b: &Broker, r: Value) -> Vec<Value> {
    b.inspect(serde_json::from_value::<Request>(r).unwrap())
        .await
        .unwrap()
        .as_array()
        .unwrap()
        .clone()
}
async fn logs(kind: &str) {
    let b = open(kind).await;
    assert!(read(&b, json!({"op":"list"}))
        .await
        .iter()
        .any(|q| q["name"] == TOPIC));
    let parts = read(&b, json!({"op":"detail","name":TOPIC})).await;
    assert_eq!(parts.len(), 2);
    let p = parts
        .iter()
        .find(|p| p["end"].as_i64().unwrap() > p["first"].as_i64().unwrap())
        .unwrap();
    let data = read(
        &b,
        json!({"op":"messages","name":TOPIC,"partition":p["partition"]}),
    )
    .await;
    assert!(data
        .iter()
        .any(|r| r["value"].as_str().is_some_and(|s| s.starts_with("queue-"))));
    let groups = read(&b, json!({"op":"groups"})).await;
    assert!(groups.iter().any(|g| g["name"] == "ccq-inspect"));
    let lag = read(&b, json!({"op":"lag","name":TOPIC,"group":"ccq-inspect"})).await;
    assert!(lag.iter().any(|r| r["lag"].as_i64().is_some_and(|v| v > 0)));
}
#[tokio::test]
#[ignore = "requires an isolated Kafka fixture"]
async fn kafka() {
    logs("kafka").await;
}
#[tokio::test]
#[ignore = "requires an isolated Redpanda fixture"]
async fn redpanda() {
    logs("redpanda").await;
}
#[tokio::test]
#[ignore = "requires an isolated RabbitMQ fixture"]
async fn rabbitmq() {
    let b = open("rabbitmq").await;
    assert!(read(&b, json!({"op":"list"}))
        .await
        .iter()
        .any(|r| r["vhost"] == "/" && r["name"] == TOPIC));
    let row = read(&b, json!({"op":"detail","name":TOPIC,"vhost":"/"})).await;
    assert_eq!(row[0]["ready"], 1);
    let op = |confirmed| json!({"op":"sample","name":TOPIC,"vhost":"/","confirmed":confirmed});
    assert!(b
        .inspect(serde_json::from_value(op(false)).unwrap())
        .await
        .is_err());
    for _ in 0..2 {
        assert_eq!(read(&b, op(true)).await[0]["value"], "queue-rabbit-record");
    }
}
#[tokio::test]
#[ignore = "requires an isolated Redis/BullMQ fixture"]
async fn bullmq() {
    let b = open("bullmq").await;
    assert!(read(&b, json!({"op":"list"}))
        .await
        .iter()
        .any(|r| r["name"] == TOPIC));
    assert!(read(&b, json!({"op":"detail","name":TOPIC}))
        .await
        .iter()
        .any(|r| r["state"] == "failed" && r["count"] == 1));
    let failed = read(&b, json!({"op":"jobs","name":TOPIC,"state":"failed"})).await;
    assert_eq!(failed[0]["failedReason"], "test delivery failed");
}
