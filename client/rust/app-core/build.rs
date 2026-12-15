use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{env, fs, path::PathBuf};

fn main() {
    let packages =
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../session-agent/bundle/services");
    println!("cargo:rerun-if-changed={}", packages.display());
    let mut names: Vec<_> = fs::read_dir(&packages)
        .expect("bundled Runner packages")
        .map(|entry| {
            entry
                .expect("package entry")
                .file_name()
                .into_string()
                .expect("package name")
        })
        .filter(|name| name.ends_with(".tgz"))
        .collect();
    names.sort();
    let catalog: serde_json::Map<String, Value> =
        serde_json::from_slice(&fs::read(packages.join("catalog.json")).expect("Runner catalog"))
            .expect("Runner catalog JSON");
    assert_eq!(
        names.len(),
        catalog.len(),
        "Runner catalog/package mismatch"
    );
    assert!(
        !names.is_empty(),
        "the desktop build needs a bundled Runner"
    );
    let mut table = String::from("&[\n");
    for name in names {
        assert!(name
            .bytes()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || b"-_.".contains(&c)));
        let id = name.strip_suffix(".tgz").unwrap();
        let archive = fs::read(packages.join(&name)).expect("Runner package file");
        assert!(
            archive.len() <= 64 * 1024 * 1024,
            "Runner package too large"
        );
        assert_eq!(
            catalog[id]["sha256"],
            hex::encode(Sha256::digest(archive)),
            "Runner package {id} checksum mismatch"
        );
        // A universal binary would embed the same compressed archives twice.
        let source = if env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos")
            && env::var("PROFILE").as_deref() == Ok("release")
        {
            format!("Archive::Resource({name:?})")
        } else {
            format!(r#"Archive::Embedded(include_bytes!(concat!(env!("CARGO_MANIFEST_DIR"), "/../../session-agent/bundle/services/{name}")))"#)
        };
        table.push_str(&format!("({id:?}, {source}),\n"));
    }
    table.push(']');
    fs::write(
        PathBuf::from(env::var_os("OUT_DIR").unwrap()).join("service_packages.rs"),
        table,
    )
    .unwrap();
}
