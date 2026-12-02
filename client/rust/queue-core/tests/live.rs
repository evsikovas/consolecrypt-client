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
    let op = format!("{} {}", r["op"], r["resource"]);
    b.inspect(serde_json::from_value::<Request>(r).unwrap())
        .await
        .unwrap_or_else(|e| panic!("{op}: {e}"))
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
#[ignore = "requires an isolated local RabbitMQ administrator and CC_QUEUE_TEST_PASSWORD"]
async fn rabbit_management() {
    let b = open("rabbitmq").await;
    let mutate = |op, pass| async {
        b.rabbit_admin(serde_json::from_value(op).unwrap(), pass)
            .await
    };
    let suffix = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let vhost = format!("cc-http-test/{suffix}");
    let user = format!("cc-http-test-{suffix}");
    let password = std::env::var("CC_QUEUE_TEST_PASSWORD").unwrap();
    let overview = read(&b, json!({"op":"rabbit_overview"})).await;
    assert!(overview[0]["rabbitmq_version"].is_string());
    for resource in [
        "nodes",
        "connections",
        "channels",
        "consumers",
        "exchanges",
        "bindings",
        "queues",
        "users",
        "permissions",
        "policies",
        "vhosts",
    ] {
        let rows = read(
            &b,
            json!({"op":"rabbit_list","resource":resource,"page":1,"page_size":8}),
        )
        .await;
        assert!(rows[0]["items"].is_array(), "{resource}");
        assert!(rows[0]["items"].as_array().unwrap().len() <= 8);
        assert!(!rows[0].to_string().contains("password_hash"));
    }
    let create = json!({"op":"put_vhost","name":vhost,"create_only":true});
    mutate(create.clone(), None).await.unwrap();
    assert_eq!(
        mutate(create, None).await,
        Err(cc_queue_core::Error::Exists)
    );
    mutate(
        json!({"op":"put_user","name":user,"tags":"management","create_only":true}),
        Some(password.clone().into()),
    )
    .await
    .unwrap();
    let restricted: Connection = serde_json::from_value(json!({
        "kind":"rabbitmq","host":"127.0.0.1",
        "port":std::env::var("CC_QUEUE_RABBITMQ_PORT").unwrap().parse::<u16>().unwrap(),
        "tls":false,"username":user
    })).unwrap();
    assert!(matches!(Broker::connect(restricted.clone(), format!("{password}wrong").into()).await,
                     Err(cc_queue_core::Error::Authentication)));
    let monitor = Broker::connect(restricted, password.into()).await.unwrap();
    let prohibited = serde_json::from_value(json!({"op":"put_vhost","name":format!("{vhost}-forbidden")})).unwrap();
    assert!(matches!(monitor.rabbit_admin(prohibited, None).await,
                     Err(cc_queue_core::Error::Authentication | cc_queue_core::Error::Forbidden)));
    assert_eq!(
        mutate(
            json!({"op":"put_user","name":user,"tags":"management"}),
            None
        )
        .await,
        Err(cc_queue_core::Error::Invalid)
    );
    for op in [
        json!({"op":"put_permission","vhost":vhost,"user":user,"read":"^q$","write":"^$","configure":"^$"}),
        json!({"op":"put_policy","vhost":vhost,"name":"ttl","apply_to":"queues","pattern":"^q$","priority":0,"definition":{"message-ttl":90000}}),
        json!({"op":"put_queue","vhost":vhost,"name":"q","durable":true,"auto_delete":false}),
        json!({"op":"put_exchange","vhost":vhost,"name":"x","exchange_type":"direct","durable":true,"auto_delete":false}),
        json!({"op":"put_binding","vhost":vhost,"source":"x","destination":"q","destination_type":"queue","routing_key":"r"}),
    ] {
        mutate(op, None).await.unwrap();
    }
    let published = mutate(json!({"op":"publish","vhost":vhost,"exchange":"x","routing_key":"r","payload":"hello","payload_encoding":"string"}), None).await.unwrap();
    assert_eq!(published["routed"], true);
    let delete_nonempty = mutate(json!({"op":"delete_queue","vhost":vhost,"name":"q"}), None).await;
    assert!(delete_nonempty.is_err(), "conditional delete must refuse outstanding messages");
    let msg = read(
        &b,
        json!({"op":"sample","vhost":vhost,"name":"q","confirmed":true}),
    )
    .await;
    assert_eq!(msg[0]["value"], "hello");
    for op in [
        json!({"op":"purge_queue","vhost":vhost,"name":"q"}),
        json!({"op":"delete_binding","vhost":vhost,"source":"x","destination":"q","destination_type":"queue","properties_key":"r"}),
        json!({"op":"delete_exchange","vhost":vhost,"name":"x"}),
        json!({"op":"delete_queue","vhost":vhost,"name":"q"}),
        json!({"op":"delete_policy","vhost":vhost,"name":"ttl"}),
        json!({"op":"delete_permission","vhost":vhost,"user":user}),
        json!({"op":"delete_user","name":user}),
        json!({"op":"delete_vhost","name":vhost}),
    ] {
        let name = op["op"].to_string();
        mutate(op, None)
            .await
            .unwrap_or_else(|e| panic!("{name}: {e}"));
    }
}

#[tokio::test]
#[ignore = "requires an explicitly named disposable AMQP connection"]
async fn rabbit_close_test_connection() {
    let b = open("rabbitmq").await;
    let name = std::env::var("CC_QUEUE_TEST_CONNECTION_NAME").unwrap();
    let rows = read(&b, json!({"op":"rabbit_list","resource":"connections","page":1,"page_size":100})).await;
    assert!(rows[0]["items"].as_array().unwrap().iter().any(|r| r["name"] == name));
    let op = json!({"op":"close_connection","name":name});
    b.rabbit_admin(serde_json::from_value(op).unwrap(), None).await.unwrap();
    for _ in 0..30 {
        let rows = read(&b, json!({"op":"rabbit_list","resource":"connections","page":1,"page_size":100})).await;
        if !rows[0]["items"].as_array().unwrap().iter().any(|r| r["name"] == name) { return; }
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
    }
    panic!("broker did not close the disposable connection");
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
