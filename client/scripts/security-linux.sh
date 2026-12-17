#!/usr/bin/env bash
set -euo pipefail
# Exercise the GLib iterator in an optimized build and isolate the GTK clipboard from the desktop.
cargo test --locked --release \
  --manifest-path client/flutter/vendor/super_native_extensions/rust/Cargo.toml \
  --test glib_security
CC_GTK_TEST_DISPLAY=xvfb GDK_BACKEND=x11 xvfb-run -a cargo test --locked --release \
  --manifest-path client/flutter/vendor/super_native_extensions/rust/Cargo.toml \
  --test gtk_smoke -- --ignored
cargo test --locked --release --manifest-path client/rust/Cargo.toml \
  -p cc-sftp-core --lib
cargo test --locked --release --manifest-path client/rust/Cargo.toml \
  -p cc-platform-core --all-targets
