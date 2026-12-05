#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# Tests that the fullstack image runs nginx and certbot without root and that
# nginx still does its job that way: the HTTP to HTTPS redirect, the ACME
# challenge path, the HTTPS listener, the admin SSO gate, the reload that the
# certbot deploy hook performs, the access log in the container logs, and a
# certificate volume that an earlier root-run container left behind.
# The container has no network, so certbot fails fast and the self-signed
# fallback certificate is used.
# Run (needs a built image and podman or docker):
#   podman build -t locus-fullstack -f .github/Dockerfile .
#   sh .github/scripts/test-nginx-non-root.sh [image]
set -u

IMAGE=${1:-locus-fullstack}
ENGINE=${ENGINE:-podman}
NAME="locus-non-root-test-$$"
HOST=locus.example
failures=0

cleanup() { "$ENGINE" rm -f "$NAME" >/dev/null 2>&1; }
trap cleanup EXIT

ok() { echo "ok   $1"; }
fail() {
    echo "FAIL $1"
    failures=$((failures + 1))
}
check() { # check <description> <expected> <actual>
    if [ "$2" = "$3" ]; then ok "$1"; else fail "$1 (expected '$2', got '$3')"; fi
}
in_container() { "$ENGINE" exec "$NAME" sh -c "$1"; }
code() { # code <curl arguments>: the status line of a request made inside the container
    in_container "curl -sk -o /dev/null -w '%{http_code} %{redirect_url}' --resolve $HOST:8081:127.0.0.1 -H 'Host: $HOST' $*"
}
wait_for_https() {
    for _ in $(seq 1 60); do
        [ "$(code https://$HOST:8081/ | cut -d' ' -f1)" = 200 ] && return 0
        sleep 1
    done
    return 1
}

"$ENGINE" run -d --name "$NAME" --network none \
    -e DOMAIN="$HOST" -e LETS_ENCRYPT_EMAIL=ops@example.com \
    -e OAUTH2_PROXY_CLIENT_ID=test -e OAUTH2_PROXY_CLIENT_SECRET=test \
    -e OAUTH2_PROXY_COOKIE_SECRET=0123456789abcdef0123456789abcdef \
    -e SECRET_KEY=test -e JWT_SECRET=test \
    "$IMAGE" >/dev/null || {
    echo "FAIL could not start $IMAGE"
    exit 1
}

if ! wait_for_https; then
    echo "FAIL nginx never answered over HTTPS"
    "$ENGINE" logs "$NAME" 2>&1 | grep -v '^{"time"' | tail -20
    exit 1
fi

# --- Who runs what ----------------------------------------------------------
users_of() { # users_of <pattern>: the owners of the processes whose command line matches
    in_container "for p in \$(pgrep -f '$1'); do stat -c %U /proc/\$p; done | sort -u | tr '\n' ' '"
}
# The shell and the pipeline of this very check are root too, the rest must not be.
roots=$(in_container "for p in /proc/[0-9]*; do [ \$(stat -c %U \$p) = root ] && cat \$p/comm; done 2>/dev/null | grep -vx -e sh -e cat -e grep -e tr | tr '\n' ' '")
check "supervisord is the only process left as root" "supervisord " "$roots"
check "nginx master runs as nginx" "nginx " "$(users_of '[n]ginx: master process')"
check "nginx workers run as nginx" "nginx " "$(users_of '[n]ginx: worker process')"
check "the renewal loop runs as nginx" "nginx " "$(users_of '[c]ertbot renew')"
check "the certificate belongs to nginx" "nginx" "$(in_container "stat -c %U /etc/letsencrypt/live/$HOST/privkey.pem")"

# --- What nginx still does --------------------------------------------------
check "HTTP redirects to HTTPS" "301 https://$HOST/some/page" "$(in_container "curl -s -o /dev/null -w '%{http_code} %{redirect_url}' -H 'Host: $HOST' http://127.0.0.1:8080/some/page")"
in_container "echo challenge > /var/www/certbot/probe && chown nginx /var/www/certbot/probe && mkdir -p /var/www/certbot/.well-known/acme-challenge && mv /var/www/certbot/probe /var/www/certbot/.well-known/acme-challenge/probe"
check "the ACME challenge path serves the webroot" "challenge" "$(in_container "curl -s -H 'Host: $HOST' http://127.0.0.1:8080/.well-known/acme-challenge/probe")"
check "HTTPS answers" "200" "$(code https://$HOST:8081/ | cut -d' ' -f1)"
check "the admin is behind the SSO gate" "302 github.com" "$(code https://$HOST:8081/admin/ | awk '{ split($2, u, "/"); print $1, u[3] }')"
check "an unknown host is dropped" "000" "$(in_container "curl -sk -o /dev/null -w '%{http_code}' --resolve other.example:8081:127.0.0.1 https://other.example:8081/ || true")"

# --- The reload of the certbot deploy hook ----------------------------------
hook=$(in_container "sed -n \"s/.*--deploy-hook '\\([^']*\\)'.*/\\1/p\" /etc/supervisord.conf")
before=$(in_container "pgrep -f '[n]ginx: worker process' | sort | tr '\n' ' '")
in_container "su-exec nginx sh -c '$hook'"
sleep 3
after=$(in_container "pgrep -f '[n]ginx: worker process' | sort | tr '\n' ' '")
if [ -n "$hook" ] && [ -n "$before" ] && [ "$before" != "$after" ]; then ok "the deploy hook replaces the workers"; else fail "the deploy hook did not reload nginx (hook '$hook', workers '$before' then '$after')"; fi
check "HTTPS answers after the reload" "200" "$(code https://$HOST:8081/ | cut -d' ' -f1)"

# --- Logs --------------------------------------------------------------------
code "https://$HOST:8081/log-probe-$$" >/dev/null
sleep 1
if "$ENGINE" logs "$NAME" 2>&1 | grep -q "log-probe-$$"; then ok "the access log reaches the container logs"; else fail "the access log is missing from the container logs"; fi

# --- A volume that a root-run container filled -------------------------------
in_container "chown -R root:root /etc/letsencrypt /var/lib/nginx /var/log/nginx"
"$ENGINE" restart "$NAME" >/dev/null 2>&1
if wait_for_https; then ok "nginx starts again on root-owned state"; else fail "nginx did not start on root-owned state"; fi
check "the state is handed back to nginx" "nginx" "$(in_container "stat -c %U /etc/letsencrypt/live/$HOST/privkey.pem")"

if [ "$failures" -gt 0 ]; then
    echo "$failures check(s) failed"
    exit 1
fi
echo "all checks passed"
