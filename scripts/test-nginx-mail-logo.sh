#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# Tests that both nginx configurations publish the mail logo (BIMI) at
# /bimi.svg, the address of the DNS record, from the API's endpoint.
# Run: sh scripts/test-nginx-mail-logo.sh
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
failures=0

for conf in nginx.fullstack.conf nginx.conf; do
    block=$(sed -n '/^ *location = \/bimi\.svg {$/,/^ *}$/p' "$HERE/../nginx/$conf")
    case "$block" in
        *"proxy_pass http://django/api/media/mail-logo/;"*)
            echo "ok   $conf publishes /bimi.svg" ;;
        *)
            echo "FAIL $conf does not send /bimi.svg to the API"
            failures=$((failures + 1)) ;;
    esac
done

if [ "$failures" -ne 0 ]; then
    echo "$failures failure(s)"
    exit 1
fi
echo "all passed"
