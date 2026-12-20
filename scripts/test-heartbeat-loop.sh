#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# Tests for heartbeat-loop.sh. Run: sh scripts/test-heartbeat-loop.sh
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
failures=0

check() {
    if [ "$2" = "$3" ]; then
        echo "ok   $1"
    else
        echo "FAIL $1: expected '$3', got '$2'"
        failures=$((failures + 1))
    fi
}

contains() {
    case "$2" in
        *"$3"*) echo "ok   $1" ;;
        *)
            echo "FAIL $1: '$2' does not contain '$3'"
            failures=$((failures + 1))
            ;;
    esac
}

# --- the checks, with curl and openssl replaced by functions ------------------
CALLS="$WORK/calls"
CURL_FAIL=""
CERT_RC=0

curl() {
    echo "$*" >>"$CALLS"
    if [ -n "$CURL_FAIL" ]; then
        case "$*" in
            *"$CURL_FAIL"*) return 22 ;;
        esac
    fi
    return 0
}

openssl() {
    case "$1" in
        s_client) cat >/dev/null ;;
        x509) return "$CERT_RC" ;;
    esac
}

# shellcheck source=heartbeat-loop.sh
HEARTBEAT_LOOP_SOURCED=1 DOMAIN=locus.now . "$HERE/heartbeat-loop.sh"
# shellcheck disable=SC2034  # read by the functions under test
DOMAIN=locus.now
# shellcheck disable=SC2034
HEARTBEAT_URL="https://hc.example/ping/secret-id"
# The script under test sets -e; the checks below need to see failures.
set +e

: >"$CALLS"
check "everything fine prints nothing" "$(run_checks)" ""
contains "the site is asked through the loopback listener with its public name" \
    "$(cat "$CALLS")" "--resolve locus.now:8081:127.0.0.1 https://locus.now:8081/api/categories/"
contains "the API is asked on its own port" "$(cat "$CALLS")" "http://127.0.0.1:8000/healthz/"

CURL_FAIL="healthz"
contains "a dead API is reported" "$(run_checks)" "the API does not answer"
CURL_FAIL="8081/api/categories/"
contains "a dead API route behind nginx is reported" "$(run_checks)" "nginx does not answer 200 for /api/categories/"
CURL_FAIL=":8081/"
out=$(run_checks)
contains "a dead client route is reported" "$out" "nginx does not answer 200 for /"
CURL_FAIL=""

CERT_RC=1
contains "a certificate close to expiry is reported" "$(run_checks)" "the certificate served by nginx expires within 14 days"
CERT_RC=0
check "a good certificate is not reported" "$(run_checks)" ""

# --- ping_monitor ------------------------------------------------------------------
: >"$CALLS"
ping_monitor "" "ok"
contains "a good round calls the URL itself" "$(cat "$CALLS")" "--data-raw ok https://hc.example/ping/secret-id"
: >"$CALLS"
ping_monitor "/fail" "the API does not answer"
contains "a failing round calls /fail with the reasons" "$(cat "$CALLS")" "https://hc.example/ping/secret-id/fail"
contains "the reasons travel as the body" "$(cat "$CALLS")" "--data-raw the API does not answer"
CURL_FAIL="hc.example"
out=$(ping_monitor "" "ok")
check "an unreachable monitor is not fatal" "$?" 0
contains "an unreachable monitor is logged" "$out" "the monitor could not be reached"
case "$out" in
    *secret-id*) check "the URL is never logged" leaked clean ;;
    *) check "the URL is never logged" clean clean ;;
esac
CURL_FAIL=""

# --- is_number -----------------------------------------------------------------------
for good in 0 5 300 86400; do
    is_number "$good"
    check "accepts $good" "$?" 0
done
for bad in "" -1 3.5 abc "5 " " 5"; do
    is_number "$bad"
    check "rejects '$bad'" "$?" 1
done

# --- main, run for real with fake commands ---------------------------------------
BIN="$WORK/bin"
mkdir -p "$BIN"
cat >"$BIN/curl" <<'FAKE'
#!/bin/sh
echo "$*" >>"$FAKE_LOG"
case "$*" in
    *healthz*) [ "${FAKE_API_RC:-0}" = 0 ] || exit 22 ;;
esac
exit 0
FAKE
cat >"$BIN/openssl" <<'FAKE'
#!/bin/sh
case "$1" in
    s_client) cat >/dev/null ;;
    x509) exit 0 ;;
esac
FAKE
# Each sleep counts itself; the one after $FAKE_ROUNDS rounds ends the script,
# so the endless loop can be run in a test.
cat >"$BIN/sleep" <<'FAKE'
#!/bin/sh
n=$(($(cat "$FAKE_COUNT" 2>/dev/null || echo 0) + 1))
echo "$n" >"$FAKE_COUNT"
[ "$n" -gt "$FAKE_ROUNDS" ] && exit 9
exit 0
FAKE
chmod +x "$BIN/curl" "$BIN/openssl" "$BIN/sleep"

FAKE_LOG="$WORK/main.log"
FAKE_COUNT="$WORK/count"
export FAKE_LOG FAKE_COUNT

run_main() {
    : >"$FAKE_LOG"
    rm -f "$FAKE_COUNT"
    env PATH="$BIN:$PATH" "$@" sh "$HERE/heartbeat-loop.sh" 2>&1
}

out=$(run_main HEARTBEAT_URL= DOMAIN=locus.now FAKE_ROUNDS=0)
check "without a URL the loop only sleeps" "$?" 9
contains "without a URL it says so" "$out" "HEARTBEAT_URL is not set"

out=$(run_main HEARTBEAT_URL=https://hc.example/p/x FAKE_ROUNDS=0)
contains "without a domain it says so" "$out" "DOMAIN is not set"

out=$(run_main HEARTBEAT_URL=https://hc.example/p/x DOMAIN=locus.now HEARTBEAT_INTERVAL=soon FAKE_ROUNDS=0)
check "a bad number stops the loop" "$?" 1
contains "a bad number is explained" "$out" "must be whole numbers"

# The sleeps are the start delay and one after each round, and the first one
# beyond FAKE_ROUNDS ends the script: FAKE_ROUNDS=2 gives two rounds.
out=$(run_main HEARTBEAT_URL=https://hc.example/p/x DOMAIN=locus.now FAKE_ROUNDS=2 FAKE_API_RC=0)
pings=$(grep -c "https://hc.example/p/x$" "$FAKE_LOG")
check "two good rounds ping twice" "$pings" 2
check "a good round never calls /fail" "$(grep -c "/fail" "$FAKE_LOG")" 0
case "$out" in
    *"hc.example"*) check "the loop does not log the URL" leaked clean ;;
    *) check "the loop does not log the URL" clean clean ;;
esac

# Three failing rounds: with the default two failures in a row the first round
# only logs and the next two call /fail.
out=$(run_main HEARTBEAT_URL=https://hc.example/p/x DOMAIN=locus.now FAKE_ROUNDS=3 FAKE_API_RC=1)
check "a failing round is silent, then it calls /fail twice" "$(grep -c "https://hc.example/p/x/fail" "$FAKE_LOG")" 2
check "a failing round never pings OK" "$(grep -c "https://hc.example/p/x$" "$FAKE_LOG")" 0
contains "the first failing round is logged" "$out" "round failed (1)"

if [ "$failures" -gt 0 ]; then
    echo "$failures failure(s)"
    exit 1
fi
echo "all passed"
