#!/bin/sh
set -eu

TEMPLATE=/etc/nginx/nginx.conf.template
TARGET=/etc/nginx/nginx.conf

# Discover the in-cluster DNS resolver IP from /etc/resolv.conf, which
# kubelet populates per-pod with the real CoreDNS/kube-dns Service IP.
# Falls back to the eksctl-default kube-dns IP only if resolv.conf somehow
# has no nameserver line (should not happen inside a real pod).
RESOLVER_IP=$(awk '/^nameserver/ { print $2; exit }' /etc/resolv.conf 2>/dev/null || true)
if [ -z "${RESOLVER_IP:-}" ]; then
  echo "WARN: could not read nameserver from /etc/resolv.conf, falling back to 10.100.0.10" >&2
  RESOLVER_IP="10.100.0.10"
fi

BACKEND_SERVICE_HOST="${BACKEND_SERVICE_HOST:-backend-service.shopsphere.svc.cluster.local}"
BACKEND_SERVICE_PORT="${BACKEND_SERVICE_PORT:-5000}"

echo "Configuring nginx: resolver=${RESOLVER_IP} backend=${BACKEND_SERVICE_HOST}:${BACKEND_SERVICE_PORT}"

sed \
  -e "s/RESOLVER_IP/${RESOLVER_IP}/g" \
  -e "s/BACKEND_SERVICE_HOST/${BACKEND_SERVICE_HOST}/g" \
  -e "s/BACKEND_SERVICE_PORT/${BACKEND_SERVICE_PORT}/g" \
  "$TEMPLATE" > "$TARGET"

exec nginx -g "daemon off;"
