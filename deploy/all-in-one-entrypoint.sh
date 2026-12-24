#!/bin/sh
set -eu

export AIGW_MODE="${AIGW_MODE:-standalone}"
export AIGW_HTTP_PORT="${AIGW_HTTP_PORT:-${GATEWAY_HTTP_PORT:-10080}}"
export AIGW_HTTPS_PORT="${AIGW_HTTPS_PORT:-${GATEWAY_HTTPS_PORT:-10443}}"
export AIGW_DATA_PLANE_URL="${AIGW_DATA_PLANE_URL:-http://127.0.0.1:${AIGW_HTTP_PORT}}"
export AIGW_PUBLIC_DATA_PLANE_URL="${AIGW_PUBLIC_DATA_PLANE_URL:-}"
export AIGW_CA_ENABLED="${AIGW_CA_ENABLED:-true}"
export AIGW_CA_DATA_DIR="${AIGW_CA_DATA_DIR:-/var/lib/aigw/ca}"
# DEV ONLY defaults — override AIGW_JOIN_TOKEN and AIGW_MASTER_KEY via env in production.
export AIGW_JOIN_TOKEN="${AIGW_JOIN_TOKEN:-aigw-allinone-join-token}"
export AIGW_NODE_ID="${AIGW_NODE_ID:-govoy-allinone-01}"
export AIGW_ALLOWED_SERVICE_ACCOUNTS="${AIGW_ALLOWED_SERVICE_ACCOUNTS:-docker/*}"
# Ensure a deterministic shared master key when running in all-in-one mode so
# control-plane and optional standalone console share the exact same key ring.
export AIGW_MASTER_KEY="${AIGW_MASTER_KEY:-0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef}"

/usr/local/bin/aigw-control-plane -c /etc/aigw/control-plane.yaml &
CP_PID=$!

# Wait for control-plane readiness and root CA generation.
i=0
while [ "$i" -lt 30 ]; do
  if /usr/local/bin/aigw-control-plane -healthcheck http://127.0.0.1:18080/readyz >/dev/null 2>&1; then
    break
  fi
  i=$((i + 1))
  sleep 1
done

# Only launch the standalone aigw-console process when a shared PostgreSQL DSN is
# configured; in in-memory mode, aigw-control-plane already serves the Web UI and
# Admin API on :18080 from the single authoritative store.
CONSOLE_PID=""
if [ -n "${AIGW_POSTGRES_DSN:-}" ]; then
  /usr/local/bin/aigw-console -c /etc/aigw/control-plane.yaml -listen 0.0.0.0:18081 &
  CONSOLE_PID=$!
fi

# Match JoinTokenAuthenticator SPIFFE ID: spiffe://cluster.local/ns/docker/sa/<AIGW_NODE_ID>
export POD_NAMESPACE="${POD_NAMESPACE:-docker}"
export POD_SERVICE_ACCOUNT="${POD_SERVICE_ACCOUNT:-${AIGW_NODE_ID}}"
export AIGW_CONTROL_PLANE_HOST="${AIGW_CONTROL_PLANE_HOST:-localhost}"
export AIGW_ADS_ADDRESS="${AIGW_ADS_ADDRESS:-localhost:18010}"
export AIGW_USAGE_GRPC_ADDRESS="${AIGW_USAGE_GRPC_ADDRESS:-localhost:18011}"
export AIGW_BILLING_GRPC_ADDRESS="${AIGW_BILLING_GRPC_ADDRESS:-localhost:18012}"
export AIGW_CA_ADDRESS="${AIGW_CA_ADDRESS:-localhost:18013}"
export AIGW_ROOT_CA_FILE="${AIGW_ROOT_CA_FILE:-/var/lib/aigw/ca/root-cert.pem}"
export AIGW_GOVOY_BIN="/usr/local/bin/govoy"
export AIGW_RUNTIME_DIR="/var/run/govoy"

/usr/local/bin/govoy-agent -base-bootstrap /etc/govoy/bootstrap.yaml &
AGENT_PID=$!

trap 'kill -TERM $AGENT_PID $CONSOLE_PID $CP_PID 2>/dev/null || true; wait' INT TERM
wait $AGENT_PID
