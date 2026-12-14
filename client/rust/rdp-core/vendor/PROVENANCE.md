# IronRDP connector compatibility patch

Source: published `ironrdp-connector` 0.10.0 archive from crates.io, corresponding to upstream IronRDP 0.17.0. Upstream license: MIT OR Apache-2.0. Upstream: https://github.com/Devolutions/IronRDP/tree/ironrdp-v0.17.0/crates/ironrdp-connector

The normalized Cargo.toml pins picky 7.0.0-rc.31 and SSPI 0.24.0 and requests picky-asn1-x509 0.16. These versions support the workspace's stable RSA and Dalek dependencies. Cargo.toml.orig is the unmodified published source manifest.

The local changes in src/credssp.rs propagate errors from TsRequest::buffer_len, use the SSPI constructors for Kerberos KDC URL resolution and Negotiate, and adapt the smart-card PIN wrapper and optional CA field to the updated API. No extra CA certificate is supplied. Other vendored source files are retained from the official published archive. Remove this patch when a published connector supports these dependencies directly.

The upstream changelog has normalized line endings and trailing whitespace; its content is unchanged.
