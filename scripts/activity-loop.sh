#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# Nightly scheduler of the sign-in and activity records, run by supervisord
# (program `activity`) next to the API. Once a day at ACTIVITY_RUN_AT_UTC it
# runs `manage.py nightly_activity`: write the totals of the days and weeks
# that are missing, merge the small groups of the periods older than 90 days,
# then delete the records older than 90 days and the reads by the team older
# than 12 months, and copy the figures of the external services (Cloudflare,
# Google, Bing, Azure). The deletion is what keeps the promise of the Data Retention
# Policy, so this loop is always on and has no switch. The command is safe to
# run twice and catches up on days it missed, so a container that restarts
# across the run time only delays the work by a day.
#
# The time is plain UTC arithmetic, no time zone database needed.
set -eu

RUN_AT="${ACTIVITY_RUN_AT_UTC:-03:10}"
COMMAND="${ACTIVITY_COMMAND:-python manage.py nightly_activity}"

log() {
    echo "[activity-loop] $*"
}

valid_run_at() {
    case "$1" in
        [01][0-9]:[0-5][0-9] | 2[0-3]:[0-5][0-9]) return 0 ;;
        *) return 1 ;;
    esac
}

# Seconds to sleep from $1 (seconds since midnight UTC) until the next
# RUN_AT. Exactly at RUN_AT it answers a full day, not 0.
seconds_until_next_run() {
    # The leading 1 keeps "08" and "09" from being read as octal.
    target=$(( (1${RUN_AT%%:*} - 100) * 3600 + (1${RUN_AT##*:} - 100) * 60 ))
    wait=$(( (target - $1 + 86400) % 86400 ))
    [ "$wait" -eq 0 ] && wait=86400
    echo "$wait"
}

# A failing run is logged, never fatal: tomorrow's run must still happen.
run_command() {
    log "running: $COMMAND"
    # shellcheck disable=SC2086  # the command is meant to be word-split
    if $COMMAND; then
        log "done"
    else
        log "FAILED with status $?"
    fi
}

main() {
    if ! valid_run_at "$RUN_AT"; then
        log "ACTIVITY_RUN_AT_UTC must be HH:MM (24 hours), got '$RUN_AT'"
        exit 1
    fi
    log "nightly activity work on, at $RUN_AT UTC"
    while true; do
        sleep "$(seconds_until_next_run $(( $(date -u +%s) % 86400 )))"
        run_command
    done
}

# Tests source this file to reach the functions above.
if [ -z "${ACTIVITY_LOOP_SOURCED:-}" ]; then
    main
fi
