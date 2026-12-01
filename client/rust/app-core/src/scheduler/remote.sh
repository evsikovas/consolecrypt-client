# Invoked with sh on the connected server. Document bytes travel on SSH stdin.
set -eu
export LC_ALL=C
user=$(id -un)
metadata() {
    zone=$(cat /etc/timezone 2>/dev/null || :)
    if [ -z "$zone" ]; then
        target=$(readlink /etc/localtime 2>/dev/null || :)
        case "$target" in */zoneinfo/*) zone=${target##*/zoneinfo/} ;; esac
    fi
    printf '%s\n%s\n%s\n%s\n' "$user" "$(date +%s)" "$zone" "$(date '+%Z %z')"
}
if [ "$1" = system ]; then
    metadata
    for file in /etc/crontab /etc/cron.d/*; do
        [ -f "$file" ] || continue
        name=${file##*/}
        case "$name" in *[!A-Za-z0-9_-]*) continue ;; esac
        if [ ! -r "$file" ]; then printf '%s\t-\n' "$file"; continue; fi
        # The NUL delimiter cannot occur in a valid cron text file.
        printf '%s\t+\n' "$file"; cat "$file"; printf '\000'
    done
    exit 0
fi
command -v crontab >/dev/null || exit 69
umask 077
tmp=$(mktemp -d)
cleanup() { rm -f "$tmp/before" "$tmp/error" "$tmp/after"; rmdir "$tmp"; }
trap cleanup EXIT
read_tab() {
    if crontab -l >"$tmp/before" 2>"$tmp/error"; then return; fi
    msg=$(cat "$tmp/error")
    case "$msg" in
        "no crontab for $user"|"crontab: no crontab for $user"|"crontab: can't open '$user': No such file or directory") : >"$tmp/before" ;;
        *) cat "$tmp/error" >&2; exit 77 ;;
    esac
}
if [ "$1" = list ]; then
    read_tab; metadata; cat "$tmp/before"; exit 0
fi
[ "$1" = install ] || exit 64
cat >"$tmp/after"
# Serialize our writers, and re-read after acquiring the lock. Other cron
# clients have no portable compare-and-swap API.
if command -v flock >/dev/null; then
    exec 9<"$HOME"
    flock -n 9 || exit 75
fi
read_tab
if command -v sha256sum >/dev/null; then digest=$(sha256sum <"$tmp/before")
else digest=$(shasum -a 256 <"$tmp/before"); fi
[ "${digest%% *}" = "$2" ] || exit 73
crontab "$tmp/after"
