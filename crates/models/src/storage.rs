//! Portable file-storage destinations. Authentication secrets live in separate vault objects.
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum Connection {
    S3(S3),
    Rustfs(S3),
    Minio(S3),
    Ceph(S3),
    Nfs(Nfs),
    Smb(Smb),
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct S3 {
    pub endpoint: String,
    pub region: String,
    pub bucket: String,
    pub access_key: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Nfs {
    pub host: String,
    pub export: String,
    pub uid: u32,
    pub gid: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub port: Option<u16>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mount_port: Option<u16>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Smb {
    pub host: String,
    pub share: String,
    pub username: String,
    #[serde(default)]
    pub domain: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub port: Option<u16>,
}

impl Connection {
    pub fn username(&self) -> Option<&str> {
        match self {
            Self::S3(c) | Self::Rustfs(c) | Self::Minio(c) | Self::Ceph(c) => Some(&c.access_key),
            Self::Smb(c) => Some(&c.username),
            Self::Nfs(_) => None,
        }
    }

    /// Also used to open access keys sealed by older clients. Keep the provider names
    /// and the serialized order of the four S3 configuration fields stable.
    pub fn s3_target(&self) -> Option<(&'static str, &S3)> {
        match self {
            Self::S3(c) => Some(("s3", c)),
            Self::Minio(c) => Some(("minio", c)),
            Self::Rustfs(c) => Some(("rustfs", c)),
            Self::Ceph(c) => Some(("ceph", c)),
            _ => None,
        }
    }
}
