#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# Heartbeat to an external monitor, run by supervisord (program `heartbeat`).
# Every HEARTBEAT_INTERVAL seconds it checks, from inside the container, that
# the API answers, that the client answers through nginx over HTTPS with the
# certificate nginx really serves, and that this certificate is valid for at
# least HEARTBEAT_MIN_CERT_DAYS more days. Then it calls HEARTBEAT_URL, the
# ping URL of a heartbeat monitor in the style of Healthchecks.io: the URL
# itself when every check passes, the URL plus /fail (with the reasons as the
# body) after HEARTBEAT_FAILURES_BEFORE_ALERT failing rounds in a row. The
# monitor alerts when the pings stop (the VM or the container is down) or when
# a /fail arrives.
#
# The URL is a credential (whoever has it can send pings): it is never logged
# and curl's own messages are discarded. Off unless HEARTBEAT_URL is set: the
# process then just sleeps, so supervisord has nothing to restart.
#
# The checks go to 127.0.0.1 and never through the public network, so they do
# not depend on what a CDN does to automated clients. They do not see a
# problem that only exists between the visitor and the CDN.
set -eu

INTERVAL="${HEARTBEAT_INTERVAL:-300}"
START_DELAY="${HEARTBEAT_START_DELAY:-90}"
MIN_CERT_DAYS="${HEARTBEAT_MIN_CERT_DAYS:-14}"
FAILURES_BEFORE_ALERT="${HEARTBEAT_FAILURES_BEFORE_ALERT:-2}"
HTTPS_PORT="${HEARTBEAT_HTTPS_PORT:-8081}"
API_URL="${HEARTBEAT_API_URL:-http://127.0.0.1:8000/healthz/}"

log() {
    echo "[heartbeat-loop] $*"
}

is_number() {
    case "$1" in
        '' | *[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

check_api() {
    curl -fsS --max-time 10 -o /dev/null "$API_URL" 2>/dev/null ||
        echo "the API does not answer on $API_URL"
}

# The public name is resolved to the loopback listener, so the certificate is
# verified as a visitor's browser would verify it.
check_site() {
    for path in / /api/categories/; do
        curl -fsS --max-time 15 -o /dev/null \
            --resolve "${DOMAIN}:${HTTPS_PORT}:127.0.0.1" \
            "https://${DOMAIN}:${HTTPS_PORT}${path}" 2>/dev/null ||
            echo "nginx does not answer 200 for ${path}"
    done
}

check_certificate() {
    if ! echo | openssl s_client -connect "127.0.0.1:${HTTPS_PORT}" \
        -servername "$DOMAIN" 2>/dev/null |
        openssl x509 -noout -checkend $((MIN_CERT_DAYS * 86400)) >/dev/null 2>&1; then
        echo "the certificate served by nginx expires within ${MIN_CERT_DAYS} days or cannot be read"
    fi
}

# One line per failing check; nothing when everything is fine.
run_checks() {
    check_api
    check_site
    check_certificate
}

# Calls the monitor. $1 is the suffix of the URL ("" or "/fail"), $2 the
# message. A monitor that cannot be reached is logged without the URL.
ping_monitor() {
    if curl -fs --max-time 10 --retry 3 --retry-delay 2 -o /dev/null \
        --data-raw "$2" "${HEARTBEAT_URL}$1" 2>/dev/null; then
        return 0
    fi
    log "the monitor could not be reached"
    return 0
}

main() {
    if [ -z "${HEARTBEAT_URL:-}" ]; then
        log "HEARTBEAT_URL is not set: no heartbeat"
        while true; do sleep 86400; done
    fi
    if [ -z "${DOMAIN:-}" ]; then
        log "DOMAIN is not set: no heartbeat"
        while true; do sleep 86400; done
    fi
    for value in "$INTERVAL" "$START_DELAY" "$MIN_CERT_DAYS" "$FAILURES_BEFORE_ALERT"; do
        if ! is_number "$value"; then
            log "the HEARTBEAT_* numbers must be whole numbers, got '$value'"
            exit 1
        fi
    done
    log "heartbeat every ${INTERVAL}s, certificate alert under ${MIN_CERT_DAYS} days"
    sleep "$START_DELAY"
    failing_rounds=0
    while true; do
        failures=$(run_checks)
        if [ -z "$failures" ]; then
            failing_rounds=0
            ping_monitor "" "ok"
        else
            failing_rounds=$((failing_rounds + 1))
            log "round failed ($failing_rounds): $(echo "$failures" | tr '\n' ';')"
            if [ "$failing_rounds" -ge "$FAILURES_BEFORE_ALERT" ]; then
                ping_monitor "/fail" "$failures"
            fi
        fi
        sleep "$INTERVAL"
    done
}

# Tests source this file to reach the functions above.
if [ -z "${HEARTBEAT_LOOP_SOURCED:-}" ]; then
    main
fi
