use serde::{de::DeserializeOwned, Serialize};
use serde_json::{from_slice, from_value, json, to_vec, Value};

fn verify<A: DeserializeOwned + Serialize, B: DeserializeOwned + Serialize>(value: Value) {
    let a: A = from_value(value.clone()).unwrap();
    let b: B = from_value(value).unwrap();
    let old_msg = to_vec(&a).unwrap();
    let new_msg = to_vec(&b).unwrap();
    assert_eq!(old_msg, new_msg);
    assert_eq!(
        old_msg,
        to_vec(&from_slice::<B>(&old_msg).unwrap()).unwrap()
    );
    assert_eq!(
        new_msg,
        to_vec(&from_slice::<A>(&new_msg).unwrap()).unwrap()
    );
}

fn main() {
    let mut n = 0;
    for day in [
        "1969-12-31",
        "1970-01-01",
        "2000-02-29",
        "2026-12-17",
        "2038-01-19",
        "2100-03-01",
    ] {
        for zone in [
            "Z", "+00:00", "+03:00", "-08:00", "+05:30", "-03:30", "+14:00",
        ] {
            for sub in [
                "",
                ".0",
                ".1",
                ".010",
                ".123400",
                ".999999",
                ".000000001",
                ".999999999",
            ] {
                let s = format!("{day}T23:59:59{sub}{zone}");
                let a = s.parse::<old::Timestamp>().unwrap();
                let b = s.parse::<new::Timestamp>().unwrap();
                assert_eq!(a.timestamp_millis(), b.unix_millis());
                assert_eq!(a.to_rfc3339(), b.rfc3339_offset());
                assert_eq!(
                    a.format("%Y-%m-%dT%H:%M:%S%.6fZ").to_string(),
                    b.utc_micros()
                );
                assert_eq!(
                    [
                        a.timestamp().to_be_bytes().as_slice(),
                        &a.timestamp_subsec_nanos().to_be_bytes()
                    ]
                    .concat(),
                    [
                        b.unix_timestamp().to_be_bytes().as_slice(),
                        &b.as_utc().nanosecond().to_be_bytes()
                    ]
                    .concat()
                );
                verify::<old::Timestamp, new::Timestamp>(json!(s));
                let id = "01234567-89ab-4def-8abc-0123456789ab";
                verify::<old::auth::TokenPair, new::auth::TokenPair>(
                    json!({"session_id":id,"access_token":"fixture","access_expires_at":s,"refresh_token":"fixture","refresh_expires_at":s}),
                );
                verify::<old::events::ServerEvent, new::events::ServerEvent>(
                    json!({"type":"device_registered","device_id":id,"name":"fixture","created_at":s,"platform":"linux"}),
                );
                n += 1;
            }
        }
    }
    println!("{n} cases passed in both directions");
}
