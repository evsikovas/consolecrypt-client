imgcat() {
    # Multiplexers can limit the length of an escape sequence. Let the
    # installed sender choose its transport there and for non-image usage.
    case "${TERM-}" in
        screen*|tmux*) command imgcat "$@"; return ;;
    esac
    if [ -n "${TMUX-}${STY-}" ] || { [ "$#" -eq 0 ] && [ -t 0 ]; }; then
        command imgcat "$@"
    elif command imgcat --help </dev/null 2>&1 | command grep -F -e '--legacy' >/dev/null; then
        command imgcat --legacy "$@"
    else
        command imgcat "$@"
    fi
}
