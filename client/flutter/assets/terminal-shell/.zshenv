# Restore the user's startup directory before loading any of their scripts.
. "$ZDOTDIR/imgcat.sh"
if (( ${+CONSOLECRYPT_USER_ZDOTDIR} )); then
    export ZDOTDIR="$CONSOLECRYPT_USER_ZDOTDIR"
    unset CONSOLECRYPT_USER_ZDOTDIR
else
    unset ZDOTDIR
fi
if [[ -o rcs && -r "${ZDOTDIR-$HOME}/.zshenv" ]]; then
    . "${ZDOTDIR-$HOME}/.zshenv"
fi
