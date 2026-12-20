#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# Rewrites the address lines of nginx/cloudflare-real-ip.conf from the lists
# Cloudflare publishes, keeping the header comment and the real_ip_header line.
# Run: sh scripts/refresh-cloudflare-ranges.sh   (then review the diff)
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
file="$HERE/../nginx/cloudflare-real-ip.conf"
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

v4=$(curl -fsS --max-time 20 https://www.cloudflare.com/ips-v4)
v6=$(curl -fsS --max-time 20 https://www.cloudflare.com/ips-v6)
[ -n "$v4" ] && [ -n "$v6" ] || { echo "empty list, nothing changed" >&2; exit 1; }

grep '^#' "$file" > "$tmp"
printf '%s\n%s\n' "$v4" "$v6" | sed 's/^\(.*\)$/set_real_ip_from \1;/' >> "$tmp"
echo "real_ip_header CF-Connecting-IP;" >> "$tmp"
cp "$tmp" "$file"
