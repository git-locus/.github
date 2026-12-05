#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# Run as the CMD of the container:
# 1. Generate nginx.conf from the template (substitutes ${DOMAIN})
# 2. Hand the state nginx and certbot write to the `nginx` user
# 3. Get the Let's Encrypt certificate (or a self-signed one as a fallback)
# 4. Start supervisord (api, client, nginx, certbot-renew)
#
# This script runs as root; nginx and certbot run as the `nginx` user
# (su-exec below, `user=` in supervisord.conf).
set -eu

DOMAIN="${DOMAIN:?DOMAIN env var is missing}"
EMAIL="${LETS_ENCRYPT_EMAIL:?LETS_ENCRYPT_EMAIL env var is missing}"
CERT_DIR="/etc/letsencrypt/live/$DOMAIN"
WEBROOT="/var/www/certbot"

# 1. Generate nginx.conf from the template (only ${DOMAIN} is substituted,
#    nginx variables such as $host $request_uri stay intact)
envsubst '${DOMAIN}' < /etc/nginx/nginx.template.conf > /etc/nginx/nginx.conf
echo "[init-https] nginx.conf generated for domain: $DOMAIN"

# 2. Hand the state that nginx and certbot write to the `nginx` user. A
#    volume that an earlier, root-run container filled is fixed here too.
mkdir -p "$WEBROOT" /var/lib/letsencrypt /var/log/letsencrypt /var/log/nginx /run/nginx
chown -R nginx:nginx /etc/letsencrypt /var/lib/letsencrypt /var/log/letsencrypt \
    "$WEBROOT" /var/lib/nginx /var/log/nginx /run/nginx

# 3. Get the certificate if it does not exist yet
if [ ! -f "$CERT_DIR/fullchain.pem" ]; then
    echo "[init-https] No certificate found, requesting one from Let's Encrypt..."

    # Start a temporary HTTP-only nginx to answer the ACME challenge
    su-exec nginx nginx -c /etc/nginx/nginx-acme.conf
    sleep 1

    if su-exec nginx certbot certonly \
        --webroot -w "$WEBROOT" \
        -d "$DOMAIN" \
        -d "www.$DOMAIN" \
        --email "$EMAIL" \
        --agree-tos --non-interactive; then
        echo "[init-https] Let's Encrypt certificate obtained successfully"
    else
        echo "[init-https] WARNING: Let's Encrypt failed, generating a self-signed certificate"
        su-exec nginx mkdir -p "$CERT_DIR"
        su-exec nginx openssl req -x509 -nodes -newkey rsa:2048 -days 365 \
            -keyout "$CERT_DIR/privkey.pem" \
            -out "$CERT_DIR/fullchain.pem" \
            -subj "/CN=$DOMAIN" \
            -addext "subjectAltName=DNS:$DOMAIN,DNS:www.$DOMAIN"
        su-exec nginx cp "$CERT_DIR/fullchain.pem" "$CERT_DIR/chain.pem"
    fi

    # Stop the temporary nginx
    su-exec nginx nginx -s quit 2>/dev/null || true
    sleep 1
else
    echo "[init-https] Certificate already present for $DOMAIN"
fi

# 4. Start supervisor (manages api, client, nginx with HTTPS, certbot-renew)
exec /usr/bin/supervisord -c /etc/supervisord.conf
