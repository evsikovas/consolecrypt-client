#!/usr/bin/env bash
# Tools live only in the disposable runner filesystem and its dedicated PVC.
set -euo pipefail
[[ "$(uname -m)" == aarch64 ]] || { echo 'Native ARM64 runner required' >&2; exit 1; }
[[ "$(. /etc/os-release; printf '%s' "$VERSION_ID")" == 24.04 ]] || { echo 'Ubuntu 24.04 builder baseline required' >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
sudo -n apt-get update
sudo -n apt-get install -y --no-install-recommends \
  ca-certificates curl git unzip xz-utils zip python3 \
  clang cmake ninja-build pkg-config libgtk-3-dev libwayland-dev \
  libstdc++-12-dev build-essential perl libssl-dev file binutils dpkg-dev rpm \
  desktop-file-utils dbus dbus-x11 gnome-keyring xvfb xauth xdotool \
  libgles2 libegl1 libgl1-mesa-dri fonts-dejavu-core \
  xdg-desktop-portal xdg-desktop-portal-gtk

cache=/opt/cc-arm64
export CARGO_HOME="$cache/cargo" RUSTUP_HOME="$cache/rustup" PUB_CACHE="$cache/pub"
export PATH="$cache/flutter/bin:$CARGO_HOME/bin:$PATH"
mkdir -p "$CARGO_HOME" "$RUSTUP_HOME" "$PUB_CACHE" "$cache/target"
if [[ ! -x "$CARGO_HOME/bin/rustup" ]]; then
  setup="$(mktemp -d)"
  curl --fail --location --retry 3 --connect-timeout 20 \
    https://static.rust-lang.org/rustup/dist/aarch64-unknown-linux-gnu/rustup-init -o "$setup/rustup-init"
  curl --fail --location --retry 3 --connect-timeout 20 \
    https://static.rust-lang.org/rustup/dist/aarch64-unknown-linux-gnu/rustup-init.sha256 -o "$setup/rustup-init.sha256"
  (cd "$setup" && sha256sum --check rustup-init.sha256)
  chmod 755 "$setup/rustup-init"
  "$setup/rustup-init" -y --no-modify-path --profile minimal --default-toolchain 1.98.0
fi
rustup toolchain install 1.98.0 --profile minimal
# Cargokit explicitly uses `rustup run stable`, as in the main x64 builder.
rustup toolchain install stable --profile minimal
rustup default 1.98.0
if [[ ! -d "$cache/flutter/.git" ]]; then
  git clone --depth 1 --branch 3.47.5 https://github.com/flutter/flutter.git "$cache/flutter"
fi
[[ "$(git -C "$cache/flutter" rev-parse HEAD)" == 6a19cca56475dbfba1478ee68d7bd0c2ef891da1 ]]
flutter config --no-analytics --enable-linux-desktop
flutter precache --linux
flutter --version
rustc --version
if [[ -n "${GITHUB_ENV:-}" ]]; then
  printf 'CARGO_HOME=%s\nRUSTUP_HOME=%s\nPUB_CACHE=%s\nCARGO_TARGET_DIR=%s\n' \
    "$CARGO_HOME" "$RUSTUP_HOME" "$PUB_CACHE" "$cache/target" >> "$GITHUB_ENV"
  printf '%s\n%s\n' "$cache/flutter/bin" "$CARGO_HOME/bin" >> "$GITHUB_PATH"
fi
