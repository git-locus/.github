#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# Tests that the production nginx file caps the body of the requests that carry
# pictures, each at what the API accepts for it, and leaves the rest as it is.
# With a container runtime the locations are run through nginx itself.
# Run: sh scripts/test-nginx-upload-cap.sh
# The patterns that look for nginx variables are meant to stay literal.
# shellcheck disable=SC2016
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
file="$HERE/../nginx/nginx.fullstack.conf"
failures=0

check() {
    if [ "$2" = "ok" ]; then
        echo "PASS $1"
    else
        echo "FAIL $1"
        failures=$((failures + 1))
    fi
}

# The cap set inside the location whose line holds $1 (as a fixed string).
cap() {
    awk -v head="$1" '
        index($0, head) && /location/ { inside = 1 }
        inside && /client_max_body_size/ { sub(/;/, "", $2); print $2; exit }
        inside && /^        }/ { exit }' "$file"
}

pictures='^/api/(account/upload_avatar|posts/upload_image)/'
messages='^/api/chat/[0-9]+/messages/$'
tickets='= /api/support/tickets/'

[ "$(cap "$pictures")" = "12M" ] && ok=ok || ok=no
check "a post image or an avatar is capped at 12M" "$ok"
[ "$(cap "$messages")" = "12M" ] && ok=ok || ok=no
check "a chat message is capped at 12M" "$ok"
[ "$(cap "$tickets")" = "32M" ] && ok=ok || ok=no
check "a support ticket is capped at 32M" "$ok"
grep -q '^        client_max_body_size 100M;' "$file" && ok=ok || ok=no
check "the rest of the server keeps 100M" "$ok"

runtime=$(command -v podman || command -v docker || true)
if [ -n "$runtime" ]; then
    conf=$(mktemp)
    cat > "$conf" <<CONF
events {}
http {
    access_log off;
    server { listen 8098; client_max_body_size 0; return 204; }
    server {
        listen 8099;
        client_max_body_size 100M;
        location ~ $pictures { client_max_body_size 12M; proxy_pass http://127.0.0.1:8098; }
        location ~ $messages { client_max_body_size 12M; proxy_pass http://127.0.0.1:8098; }
        location $tickets { client_max_body_size 32M; proxy_pass http://127.0.0.1:8098; }
        location / { proxy_pass http://127.0.0.1:8098; }
    }
}
CONF
    # The status nginx answers to a POST of $2 MiB on the path $1.
    status() {
        "$runtime" run --rm -v "$conf:/etc/nginx/nginx.conf:ro,z" docker.io/library/nginx:alpine sh -c "
            nginx; sleep 1
            head -c $(($2 * 1048576)) /dev/zero | tr '\\0' a >/tmp/body
            wget -S -q -O /dev/null --post-file=/tmp/body 'http://127.0.0.1:8099$1' 2>&1 |
                grep -o 'HTTP/1\.1 [0-9][0-9][0-9]' | tail -n 1 | cut -d ' ' -f 2" 2>/dev/null | tail -n 1
    }
    for case in "/api/posts/upload_image/ 11 204" "/api/posts/upload_image/ 13 413" \
        "/api/chat/7/messages/ 13 413" "/api/support/tickets/ 31 204" \
        "/api/support/tickets/ 33 413" "/admin/geo/ 40 204"; do
        # shellcheck disable=SC2086
        set -- $case
        got=$(status "$1" "$2")
        [ "$got" = "$3" ] && ok=ok || ok=no
        check "$2 MB on $1 answers $3 (got ${got:-nothing})" "$ok"
    done
    rm -f "$conf"
else
    echo "SKIP the run through nginx (no podman or docker)"
fi

[ "$failures" -eq 0 ] && echo "All good" || echo "$failures failure(s)"
exit "$failures"
