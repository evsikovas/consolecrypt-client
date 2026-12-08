# Read-only discovery for a minimal host that cannot run the Python helper yet.
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH LC_ALL=C
if command -v python3 >/dev/null && python3 -I -c 'import sys; sys.exit(sys.version_info < (3, 8))'; then
    exit 1
fi
# A minimal probe cannot authenticate saved identities. Never report a fresh
# host if an earlier service exists and its full discovery helper failed.
if test -e /etc/consolecrypt-service || test -L /etc/consolecrypt-service; then
    test -d /etc/consolecrypt-service && test -r /etc/consolecrypt-service &&
        test -x /etc/consolecrypt-service || exit 1
    for pointer in /etc/consolecrypt-service/*.json; do
        if test -e "$pointer" || test -L "$pointer"; then exit 1; fi
    done
fi
manager=0
if test -d /run/systemd/system; then
    manager=$(systemctl --version | awk 'NR == 1 {print $2}')
fi
release=/etc/os-release
test -r "$release" || release=/usr/lib/os-release
field() { sed -n "s/^$1=//p" "$release" | head -n 1 | tr -d '"'; }
packages=unknown
for name in apt-get dnf yum pacman; do
    if test -x "/usr/bin/$name"; then packages=$name; break; fi
done
userns=default
for control in /proc/sys/kernel/unprivileged_userns_clone /proc/sys/user/max_user_namespaces; do
    if test -r "$control" && test "$(cat "$control")" = 0; then userns=disabled; fi
done
printf '%s\n' "$(uname -s)" "$(uname -m)" "$(getconf LONG_BIT)" "$(getconf GNU_LIBC_VERSION)" \
    "$manager" "$(id -u)" "$(field ID)" "$(field VERSION_ID)" "$packages" "$userns"
