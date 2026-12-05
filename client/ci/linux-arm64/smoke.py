"""Check that the real ARM64 GUI creates a window on a private X11/D-Bus session."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

bundle = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(prefix='cc-arm64-smoke-') as home:
    env = {**os.environ, 'HOME': home, 'XDG_CONFIG_HOME': home + '/config',
           'XDG_DATA_HOME': home + '/data', 'XDG_CACHE_HOME': home + '/cache',
           'XDG_RUNTIME_DIR': home + '/runtime', 'LIBGL_ALWAYS_SOFTWARE': '1',
           'NO_AT_BRIDGE': '1'}
    Path(env['XDG_RUNTIME_DIR']).mkdir(mode=0o700)
    # No account or real keyring is used. A timeout is a failure, not success.
    script = '''set -eu
"$1/consolecrypt" >"$HOME/app.log" 2>&1 &
app=$!
trap 'kill "$app" 2>/dev/null || true' EXIT
for attempt in $(seq 1 45); do
  kill -0 "$app" 2>/dev/null || { tail -n 40 "$HOME/app.log"; exit 1; }
  if xdotool search --onlyvisible --pid "$app" >/dev/null 2>&1; then
    echo 'Real ARM64 application window created'
    exit 0
  fi
  sleep 1
done
tail -n 40 "$HOME/app.log"
exit 1
'''
    subprocess.run(['timeout', '65', 'xvfb-run', '-a', 'dbus-run-session',
                    'bash', '-c', script, 'smoke', str(bundle)],
                   env=env, cwd=bundle, check=True, timeout=75)
