# Only for a verified portable kit on a host without a recent system Python.
# Arguments are constructed by the desktop. The SSH login or sudo is already root.
set -eu
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
umask 077
test "$(id -u)" = 0
frame_bytes=$1
kit_offset=$2
python_hash=$3
receiver=$4
shift 4
stage=$(mktemp -d /var/tmp/consolecrypt-bootstrap.XXXXXXXX)
trap 'rm -rf -- "$stage"' EXIT
trap 'exit 1' HUP INT TERM
head -c "$((frame_bytes + 1))" > "$stage/frame"
test "$(wc -c < "$stage/frame")" -eq "$frame_bytes"
tail -c "+$kit_offset" "$stage/frame" > "$stage/kit.tgz"
cd "$stage"
printf '%s  kit.tgz\n' "$1" | sha256sum --status -c -
tar -xOzf kit.tgz install/python-standalone.tar.gz > python.tgz
printf '%s  python.tgz\n' "$python_hash" | sha256sum --status -c -
tar --no-same-owner -xzf python.tgz
CC_PRIVATE_CONTROLLER=1 ./python/bin/python -I -c "$receiver" "$@" < frame
