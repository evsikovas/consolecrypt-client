# Prefer the system interpreter. Legacy GNU kits also ship a
# private CPython, which the installer attests only after verifying its tree.
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
if command -v python3 >/dev/null && python3 -I -c 'import sys; sys.exit(sys.version_info < (3, 8))'; then
    cc_python=$(command -v python3)
else
    for path in /opt /opt/cc-runtime; do
        test -d "$path" && test ! -L "$path" || exit 127
        test "$(stat -c %u "$path")" = 0 || exit 127
        perm=$(stat -c %a "$path") || exit 127
        test "$((0$perm & 022))" -eq 0 || exit 127
    done
    receipt=/opt/cc-runtime/.cc-portable-runtime.sha256
    test -f "$receipt" && test ! -L "$receipt" || exit 127
    test "$(stat -c '%u:%a:%h' "$receipt")" = 0:444:1 || exit 127
    test "$(cat "$receipt")" = 52df1baaa85836017a1492d88907f9d0595811eff250cfd329d346d09beb4897 || exit 127
    cc_python=/opt/cc-runtime/bin/python
fi
