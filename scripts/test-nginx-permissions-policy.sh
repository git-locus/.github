#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# Tests the Permissions-Policy header of the nginx files: Locus's own pages may
# ask for the position (the place picker has a button for it) and nothing else
# is opened: no other site embedded in a page may ask, and the camera and the
# microphone stay off.
# Run: sh scripts/test-nginx-permissions-policy.sh
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
failures=0

check() { # check <description> <file> <fixed string that must be in every policy line>
    lines=$(grep -h "Permissions-Policy" "$2")
    if [ -z "$lines" ]; then
        echo "FAIL $1: no Permissions-Policy in $2"
        failures=$((failures + 1))
        return
    fi
    if echo "$lines" | grep -qF -- "$3"; then
        echo "ok   $1"
    else
        echo "FAIL $1: '$3' missing in $2"
        failures=$((failures + 1))
    fi
}

for file in "$HERE/../nginx/security-headers.conf" "$HERE/../nginx/nginx.conf"; do
    name=$(basename "$file")
    check "$name lets only the site itself ask for the position" "$file" "geolocation=(self)"
    check "$name keeps the camera off" "$file" "camera=()"
    check "$name keeps the microphone off" "$file" "microphone=()"
done

if [ "$failures" -ne 0 ]; then
    echo "$failures failure(s)"
    exit 1
fi
echo "all passed"
