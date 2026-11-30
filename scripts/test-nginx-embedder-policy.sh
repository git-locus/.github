#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# Tests that both nginx files exempt the landing, at its plain address and at
# its address in another language (/it), from the embedder policy, and nothing
# else: the landing embeds Instagram's player, which sends no embedder policy.
# The language rule must also parse: a regular expression with braces has to
# be quoted. With a container runtime the rule is run through nginx itself.
# Run: sh scripts/test-nginx-embedder-policy.sh
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
failures=0

check() {
    if [ "$2" = "ok" ]; then
        echo "PASS $1"
    else
        echo "FAIL $1"
        failures=$((failures + 1))
    fi
}

for conf in nginx.conf nginx.fullstack.conf; do
    file="$HERE/../nginx/$conf"
    map=$(awk '/map \$uri \$embedder_policy/,/^[[:space:]]*}/' "$file")
    case "$map" in *'default "require-corp";'*) ok=ok ;; *) ok=no ;; esac
    check "$conf requires an embedder policy by default" "$ok"
    case "$map" in *'/ "unsafe-none";'*) ok=ok ;; *) ok=no ;; esac
    check "$conf exempts the landing" "$ok"
    case "$map" in *'"~^/[a-z]{2,3}/?$" "unsafe-none";'*) ok=ok ;; *) ok=no ;; esac
    check "$conf exempts the landing in another language, quoted" "$ok"
    count=$(printf '%s\n' "$map" | grep -c 'unsafe-none')
    [ "$count" -eq 2 ] && ok=ok || ok=no
    check "$conf exempts nothing else" "$ok"
done

runtime=$(command -v podman || command -v docker || true)
if [ -n "$runtime" ]; then
    map=$(awk '/map \$uri \$embedder_policy/,/^[[:space:]]*}/' "$HERE/../nginx/nginx.conf")
    conf=$(mktemp)
    cat > "$conf" <<CONF
events {}
http {
$map
    server {
        listen 8099;
        location / { add_header X-Policy \$embedder_policy always; return 204; }
    }
}
CONF
    for pair in "/:unsafe-none" "/it:unsafe-none" "/it/:unsafe-none" "/it/about/plan:require-corp" "/login:require-corp" "/about/plan:require-corp"; do
        path=${pair%%:*}
        want=${pair#*:}
        # `nginx -t` cannot show a header: run a throwaway server and ask it.
        got=$("$runtime" run --rm -v "$conf:/etc/nginx/nginx.conf:ro,z" docker.io/library/nginx:alpine \
            sh -c "nginx & sleep 1; wget -q -S -O /dev/null http://127.0.0.1:8099$path 2>&1 | grep -i '^ *x-policy:' | tr -d '\r' | awk '{print \$2}'" 2>/dev/null | tail -n 1)
        [ "$got" = "$want" ] && ok=ok || ok=no
        check "nginx answers $path with $want (got ${got:-nothing})" "$ok"
    done
    rm -f "$conf"
else
    echo "SKIP the run through nginx (no podman or docker)"
fi

[ "$failures" -eq 0 ] && echo "All good" || echo "$failures failure(s)"
exit "$failures"
