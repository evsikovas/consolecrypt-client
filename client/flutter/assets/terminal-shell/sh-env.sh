. "${ENV%/*}/imgcat.sh"
if [ "${CONSOLECRYPT_USER_ENV+x}" = x ]; then
    export ENV="$CONSOLECRYPT_USER_ENV"
    unset CONSOLECRYPT_USER_ENV
    if [ -r "$ENV" ]; then . "$ENV"; fi
else
    unset ENV
fi
