#!/usr/bin/env bash
# Source this in the setup step; exported GitHub paths apply to later steps.
set -euo pipefail
export RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}"
export CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-12.0}"
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
echo "RUSTUP_HOME=$RUSTUP_HOME" >> "$GITHUB_ENV"
echo "CARGO_HOME=$CARGO_HOME" >> "$GITHUB_ENV"
echo "MACOSX_DEPLOYMENT_TARGET=$MACOSX_DEPLOYMENT_TARGET" >> "$GITHUB_ENV"
echo "$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin" >> "$GITHUB_PATH"
rustup toolchain install stable --profile minimal
if ! command -v flutter >/dev/null; then
  cc_flutter_sdk="${RUNNER_TOOL_CACHE:?}/consolecrypt-flutter-3.47.5"
  if [[ ! -d "$cc_flutter_sdk/.git" ]]; then
    git clone --depth 1 --branch 3.47.5 https://github.com/flutter/flutter.git "$cc_flutter_sdk"
  fi
  [[ "$(git -C "$cc_flutter_sdk" rev-parse HEAD)" == 6a19cca56475dbfba1478ee68d7bd0c2ef891da1 ]]
  export PATH="$cc_flutter_sdk/bin:$PATH"
  echo "$cc_flutter_sdk/bin" >> "$GITHUB_PATH"
fi
if [[ "${1:-}" == --xcode ]]; then
  if [[ -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    echo "DEVELOPER_DIR=$DEVELOPER_DIR" >> "$GITHUB_ENV"
  fi
  xcodebuild -version
  command -v pod >/dev/null
fi
flutter --version
rustup show active-toolchain
