#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# Tests for activity-loop.sh. Run: sh scripts/test-activity-loop.sh
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
failures=0

check() {
    if [ "$2" = "$3" ]; then
        echo "ok   $1"
    else
        echo "FAIL $1: expected '$3', got '$2'"
        failures=$((failures + 1))
    fi
}

load() {
    # shellcheck source=activity-loop.sh
    ACTIVITY_LOOP_SOURCED=1 ACTIVITY_RUN_AT_UTC="$1" . "$HERE/activity-loop.sh"
    # shellcheck disable=SC2034  # read by the functions under test
    RUN_AT="$1"
    # The script under test sets -e; the checks below need to see failures.
    set +e
}

# --- seconds_until_next_run ---------------------------------------------
load 03:10
check "midnight waits until 03:10" "$(seconds_until_next_run 0)" 11400
check "one second before waits one second" "$(seconds_until_next_run 11399)" 1
check "exactly at run time waits a day" "$(seconds_until_next_run 11400)" 86400
check "after run time waits for tomorrow" "$(seconds_until_next_run 50000)" 47800

load 08:09
check "08:09 is not read as octal" "$(seconds_until_next_run 0)" 29340

# --- valid_run_at -----------------------------------------------------------
for good in 00:00 03:10 12:05 23:59; do
    valid_run_at "$good"; check "accepts $good" "$?" 0
done
for bad in "" 6:30 24:00 07:60 0630 06:30:00 ab:cd " 06:30"; do
    valid_run_at "$bad"; check "rejects '$bad'" "$?" 1
done

# --- run_command ----------------------------------------------------------
# shellcheck disable=SC2034  # COMMAND is read by run_command
COMMAND="true"
out=$(run_command)
case "$out" in
    *"] done") check "a good run logs done" ok ok ;;
    *) check "a good run logs done" "$out" "...] done" ;;
esac
# shellcheck disable=SC2034
COMMAND="false"
out=$(run_command); check "a failing run returns" "$?" 0
case "$out" in
    *FAILED*) check "a failing run is logged" ok ok ;;
    *) check "a failing run is logged" "$out" "FAILED" ;;
esac
check "the command defaults to nightly_activity" \
    "$(ACTIVITY_LOOP_SOURCED=1 sh -c '. "$1"; echo "$COMMAND"' sh "$HERE/activity-loop.sh")" \
    "python manage.py nightly_activity"

# --- main -------------------------------------------------------------------
out=$(ACTIVITY_RUN_AT_UTC=25:99 sh "$HERE/activity-loop.sh" 2>&1)
check "a bad time exits 1" "$?" 1
case "$out" in
    *"must be HH:MM"*) check "a bad time says why" ok ok ;;
    *) check "a bad time says why" "$out" "must be HH:MM" ;;
esac

# It is always on: it waits, then runs the command. A fake `sleep` logs how
# long it was asked to wait and returns after a second.
real_sleep=$(command -v sleep)
bin=$(mktemp -d)
sleeplog="$bin/sleeps"
cat > "$bin/sleep" <<FAKE
#!/bin/sh
echo "\$1" >> "$sleeplog"
exec "$real_sleep" 1
FAKE
chmod +x "$bin/sleep"
sentinel="$bin/ran"
PATH="$bin:$PATH" ACTIVITY_COMMAND="touch $sentinel" \
    sh "$HERE/activity-loop.sh" >/dev/null 2>&1 &
pid=$!
"$real_sleep" 2.5
kill "$pid" 2>/dev/null
first=$(head -n 1 "$sleeplog")
check "sleeps a bounded time first" \
    "$([ "${first:-0}" -ge 1 ] && [ "${first:-0}" -le 86400 ] && echo yes || echo no)" yes
check "runs the command after sleeping" \
    "$([ -e "$sentinel" ] && echo ran || echo idle)" ran

# A failing run does not end the loop: the next day's run still happens.
runs="$bin/runs"
printf '#!/bin/sh\necho x >> "%s"\nexit 1\n' "$runs" > "$bin/failing"
chmod +x "$bin/failing"
PATH="$bin:$PATH" ACTIVITY_COMMAND="$bin/failing" \
    sh "$HERE/activity-loop.sh" >/dev/null 2>&1 &
pid=$!
"$real_sleep" 3.5
kill "$pid" 2>/dev/null
check "a failing run does not stop the loop" \
    "$([ "$(wc -l < "$runs")" -ge 2 ] && echo again || echo once)" again

if [ "$failures" -ne 0 ]; then
    echo "$failures failure(s)"
    exit 1
fi
echo "all passed"
