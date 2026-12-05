#!/usr/bin/env bash
# Native ARM64 packages for the release workflow or an unpublished experiment.
set -euo pipefail
repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_dir"
[[ "$(uname -s)" == Linux && "$(uname -m)" == aarch64 ]]
export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-2}"
export CMAKE_BUILD_PARALLEL_LEVEL=1 CARGO_INCREMENTAL=0
python3 client/scripts/verify-release-identity.py
if [[ "${CC_ARM64_RELEASE:-false}" == true ]]; then
  # Release candidates always compile this checkout; cached repackaging is only
  # for explicitly requested experiments, never for a tagged release.
  [[ "$#" == 0 && -n "${CC_BUILD_NUMBER:-}" ]]
  python3 client/scripts/bump-version.py --root "$repo_dir"
  python3 client/scripts/verify-release-identity.py
fi
python3 -m unittest discover -s client/scripts -p test_linux_packaging.py -v
python3 -m unittest discover -s client/ci/linux-arm64 -p test_bundle_cache.py -v
version="$(python3 -c "import re,pathlib; print(re.search(r'^version: (.+)$',pathlib.Path('client/flutter/pubspec.yaml').read_text(),re.M)[1])")"
binary_source="$(git rev-parse HEAD)"
cache=/opt/cc-arm64
bundle="$cache/flutter-build-3.47.5/linux/arm64/release/bundle"
manifest="$cache/native-bundle.json"
if [[ "${1:-}" == --repackage-from ]]; then
  [[ "$#" == 2 && "$2" =~ ^[0-9a-f]{40}$ ]]
  binary_source="$2"
  python3 client/ci/linux-arm64/bundle-cache.py verify --repo "$repo_dir" \
    --bundle "$bundle" --manifest "$manifest" --source "$binary_source"
else
  [[ "$#" == 0 ]]
  cd client/flutter
  if [[ ! -e build && ! -L build ]]; then
    mkdir -p /opt/cc-arm64/flutter-build-3.47.5
    ln -s /opt/cc-arm64/flutter-build-3.47.5 build
  fi
  flutter pub get
  flutter build linux --release --target-platform linux-arm64 --dart-define=CC_MOCK=false
  cd "$repo_dir/client/rust"
  # Cargokit passes an explicit --target-dir, overriding CARGO_TARGET_DIR. Reuse
  # that same native target/toolchain for CLI dependencies rather than rebuilding
  # the complete core in a second tree on the Raspberry Pi.
  bridge_target="$repo_dir/client/flutter/build/linux/arm64/release/plugins/cc_bridge/cargokit_build"
  test -f "$bridge_target/aarch64-unknown-linux-gnu/release/libcc_bridge.so"
  cargo +stable build --release --locked --target aarch64-unknown-linux-gnu \
    --target-dir "$bridge_target" -p cc-cli
  bundle="$repo_dir/client/flutter/build/linux/arm64/release/bundle"
  install -m 0755 "$bridge_target/aarch64-unknown-linux-gnu/release/consolecrypt-cli" "$bundle/consolecrypt-cli"
  cd "$repo_dir"
  python3 client/ci/linux-arm64/bundle-cache.py record --repo "$repo_dir" \
    --bundle "$bundle" --manifest "$manifest" --source "$binary_source"
fi
export CC_ARM64_BINARY_SOURCE="$binary_source"
python3 client/scripts/package-linux.py --root "$repo_dir" --bundle "$bundle" \
  --output "$repo_dir/dist/linux-arm64" --version "$version" --architecture arm64
"$bundle/consolecrypt-cli" --help >/dev/null
for binary in "$bundle/consolecrypt" "$bundle/lib/libcc_bridge.so"; do
  if ldd "$binary" | grep 'not found'; then
    echo "Missing runtime dependency: $binary" >&2
    exit 1
  fi
done
python3 client/ci/linux-arm64/smoke.py "$bundle"
python3 - "$version" <<'PY'
import json, os, pathlib, platform, subprocess, sys
path = pathlib.Path('dist/linux-arm64/experimental-build.json')
path.write_text(json.dumps({
    'experimental': True, 'release_candidate': os.environ.get('CC_ARM64_RELEASE') == 'true',
    'version': sys.argv[1], 'platform': 'linux-arm64',
    'source': os.environ['CC_ARM64_BINARY_SOURCE'],
    'packaging_source': subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip(),
    'reused_native_bundle': os.environ['CC_ARM64_BINARY_SOURCE'] != subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip(),
    'runner': os.environ.get('RUNNER_NAME'), 'machine': platform.machine(),
    'release_published': False, 'feed_updated': False,
    'validation': ['packaging-tests', 'all-bundle-ELF-architecture', 'CLI-help', 'native-loader', 'headless-window'],
}, indent=2) + '\n')
PY
