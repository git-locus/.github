#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# Tests that nginx takes the address of a person from CF-Connecting-IP only
# when the connection comes from one of Cloudflare's ranges, and never from
# anyone else. With a container runtime the rules are run through nginx itself.
# Run: sh scripts/test-nginx-real-ip.sh
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
ranges="$HERE/../nginx/cloudflare-real-ip.conf"
fullstack="$HERE/../nginx/nginx.fullstack.conf"
dockerfile="$HERE/../Dockerfile"
failures=0

check() {
    if [ "$2" = "ok" ]; then
        echo "PASS $1"
    else
        echo "FAIL $1"
        failures=$((failures + 1))
    fi
}

# Every range is an address with a prefix length, and the header is the one
# Cloudflare sets.
bad=$(grep '^set_real_ip_from' "$ranges" | grep -vcE '^set_real_ip_from ([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2};$|^set_real_ip_from [0-9a-f:]+/[0-9]{1,3};$')
[ "$bad" = "0" ] && ok=ok || ok=no
check "every trusted range is a CIDR (bad lines: $bad)" "$ok"
[ "$(grep -c '^set_real_ip_from' "$ranges")" -ge 20 ] && ok=ok || ok=no
check "the list holds the IPv4 and IPv6 ranges" "$ok"
grep -qx 'real_ip_header CF-Connecting-IP;' "$ranges" && ok=ok || ok=no
check "the header is CF-Connecting-IP" "$ok"
grep -q 'include /etc/nginx/cloudflare-real-ip.conf;' "$fullstack" && ok=ok || ok=no
check "the production file includes the ranges" "$ok"
grep -q 'cloudflare-real-ip.conf /etc/nginx/cloudflare-real-ip.conf' "$dockerfile" && ok=ok || ok=no
check "the image carries the ranges" "$ok"
# A range that would trust everyone lets anyone write their own address.
grep -qE '^set_real_ip_from (0\.0\.0\.0/0|::/0);' "$ranges" && ok=no || ok=ok
check "no range trusts every address" "$ok"

runtime=$(command -v podman || command -v docker || true)
if [ -n "$runtime" ]; then
    # What nginx settles on as the address, for a request that carries a forged
    # CF-Connecting-IP. $1 is the file of trusted ranges.
    seen() {
        conf=$(mktemp)
        cat > "$conf" <<CONF
events {}
http {
    include /etc/nginx/cloudflare-real-ip.conf;
    server {
        listen 8099;
        location / { add_header X-Seen \$remote_addr always; return 204; }
    }
}
CONF
        "$runtime" run --rm \
            -v "$conf:/etc/nginx/nginx.conf:ro,z" \
            -v "$1:/etc/nginx/cloudflare-real-ip.conf:ro,z" \
            docker.io/library/nginx:alpine sh -c "
            nginx -t >/dev/null 2>&1 || { echo invalid; exit 0; }
            nginx & sleep 1
            wget -q -S -O /dev/null --header 'CF-Connecting-IP: 203.0.113.9' http://127.0.0.1:8099/ 2>&1 | sed -n 's/^ *X-Seen: //p'" 2>/dev/null | tail -n 1
        rm -f "$conf"
    }
    got=$(seen "$(cd "$(dirname "$ranges")" && pwd)/$(basename "$ranges")")
    [ "$got" = "127.0.0.1" ] && ok=ok || ok=no
    check "the real file is valid nginx and a header from an address outside the ranges is ignored (saw ${got:-nothing})" "$ok"

    # The same rules with the connecting address (127.0.0.1) as the only
    # trusted range: the header is now honoured.
    trusted=$(mktemp)
    { echo 'set_real_ip_from 127.0.0.1/32;'; grep '^real_ip_header' "$ranges"; } > "$trusted"
    got=$(seen "$trusted")
    [ "$got" = "203.0.113.9" ] && ok=ok || ok=no
    check "a header from a trusted address is honoured (saw ${got:-nothing})" "$ok"
    rm -f "$trusted"
else
    echo "SKIP the run through nginx (no podman or docker)"
fi

[ "$failures" -eq 0 ] && echo "All good" || echo "$failures failure(s)"
exit "$failures"
