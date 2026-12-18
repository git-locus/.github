#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# Tests that the production nginx file limits a crawler that reads category
# pages narrowed by subcategories, and nothing else: people, and crawlers on
# any other page, are never counted. With a container runtime the rules are run
# through nginx itself.
# Run: sh scripts/test-nginx-crawler-limit.sh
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

grep -q 'limit_req_zone  \$crawl_key zone=crawl_zone' "$file" && ok=ok || ok=no
check "the crawl zone is keyed on the crawl key" "$ok"
awk '/^    server {/{s=1} s&&/location \/ {/{f=1} f&&/limit_req zone=crawl_zone/{found=1} END{exit !found}' "$file" && ok=ok || ok=no
check "the page location applies the crawl zone" "$ok"
grep -q 'limit_req_zone  \$deep_filter_key zone=deep_filter_zone' "$file" && ok=ok || ok=no
check "the deep filter zone is keyed on the deep filter key" "$ok"
awk '/^    server {/{s=1} s&&/location \/ {/{f=1} f&&/limit_req zone=deep_filter_zone/{found=1} END{exit !found}' "$file" && ok=ok || ok=no
check "the page location applies the deep filter zone" "$ok"

runtime=$(command -v podman || command -v docker || true)
if [ -n "$runtime" ]; then
    maps=$(awk '/map \$http_user_agent \$crawler_agent/,/^    }/{print} /map "\$crawler_agent:/,/^    }/{print}' "$file")
    zone=$(grep 'limit_req_zone  \$crawl_key' "$file")
    deep_map=$(awk '/map "\$http_rsc:/,/^    }/{print}' "$file")
    deep_zone=$(grep 'limit_req_zone  \$deep_filter_key' "$file")
    conf=$(mktemp)
    cat > "$conf" <<CONF
events {}
http {
    limit_req_status 429;
$maps
$zone
$deep_map
$deep_zone
    # \`return\` answers before the request limit is looked at, so the page
    # location proxies to a second server, as the real one does.
    server {
        listen 8098;
        return 204;
    }
    server {
        listen 8099;
        location / { limit_req zone=crawl_zone burst=5 nodelay; limit_req zone=deep_filter_zone burst=10 nodelay; proxy_pass http://127.0.0.1:8098; }
    }
}
CONF
    # Twelve requests in a row; prints how many were refused.
    refused() {
        "$runtime" run --rm -v "$conf:/etc/nginx/nginx.conf:ro,z" docker.io/library/nginx:alpine sh -c "
            nginx & sleep 1
            n=0
            for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
                wget -q -O /dev/null -U '$1' --header '${3:-X-None: 1}' 'http://127.0.0.1:8099$2' 2>/dev/null || n=\$((n + 1))
            done
            echo \$n" 2>/dev/null | tail -n 1
    }
    bot='Mozilla/5.0 (compatible; ClaudeBot/1.0)'
    person='Mozilla/5.0 (X11; Linux x86_64) Firefox/130.0'
    got=$(refused "$bot" '/home/category/5?subcategories=1.2')
    [ "${got:-0}" -gt 0 ] && ok=ok || ok=no
    check "a crawler on a narrowed category is refused after its burst (refused ${got:-nothing} of 12)" "$ok"
    got=$(refused "$bot" '/home/category/5')
    [ "$got" = "0" ] && ok=ok || ok=no
    check "a crawler on the category itself is never refused (refused ${got:-nothing})" "$ok"
    got=$(refused "$bot" '/home/category/5?subcategories=')
    [ "$got" = "0" ] && ok=ok || ok=no
    check "a crawler with an empty filter is never refused (refused ${got:-nothing})" "$ok"
    got=$(refused "$person" '/home/category/5?subcategories=1')
    [ "$got" = "0" ] && ok=ok || ok=no
    check "a person on a category narrowed by one subcategory is never refused (refused ${got:-nothing})" "$ok"
    got=$(refused "$person" '/home/category/5?subcategories=1.2.3.4.5')
    [ "${got:-0}" -gt 0 ] && ok=ok || ok=no
    check "a whole-document request for a filter of five subcategories is refused after its burst (refused ${got:-nothing} of 12)" "$ok"
    got=$(refused "$person" '/home/category/5?subcategories=1.2.3.4.5' 'RSC: 1')
    [ "$got" = "0" ] && ok=ok || ok=no
    check "the app moving to a filter of five subcategories is never refused (refused ${got:-nothing})" "$ok"
    got=$(refused "$person" '/home/category/5?subcategories=1.2')
    [ "${got:-0}" -gt 0 ] && ok=ok || ok=no
    check "a whole-document request for a filter of two subcategories is refused after its burst (refused ${got:-nothing} of 12)" "$ok"
    got=$(refused "$person" '/home/category/5?subcategories=1.2' 'RSC: 1')
    [ "$got" = "0" ] && ok=ok || ok=no
    check "the app moving to a filter of two subcategories is never refused (refused ${got:-nothing})" "$ok"
    got=$(refused "$person" '/home/category/5?subcategories=1')
    [ "$got" = "0" ] && ok=ok || ok=no
    check "a filter of one subcategory is never refused (refused ${got:-nothing})" "$ok"
    got=$(refused "$person" '/home/category/5')
    [ "$got" = "0" ] && ok=ok || ok=no
    check "a category without a filter is never refused (refused ${got:-nothing})" "$ok"
    rm -f "$conf"
else
    echo "SKIP the run through nginx (no podman or docker)"
fi

[ "$failures" -eq 0 ] && echo "All good" || echo "$failures failure(s)"
exit "$failures"
