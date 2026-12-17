#!/usr/bin/env bash
# Generate strong random secrets and create/update the Kubernetes Secrets
# referenced by helm/override.yaml. Secrets are never written to disk or
# printed to stdout/stderr.
#
# Usage:
#   ./examples/generate-secrets.sh
#
# Environment overrides:
#   NAMESPACE=airflow
#   AIRFLOW_ADMIN_USERNAME=airflow
#   AIRFLOW_ADMIN_EMAIL=airflow@example.com
#   AIRFLOW_ADMIN_PASSWORD=<if unset, a random password is generated>
#   POSTGRES_PASSWORD=<if unset, a random password is generated>
#   REDIS_PASSWORD=<if unset, a random password is generated>
#   FORCE=1   # allow overwriting existing Secrets (rotates credentials)
#
# WARNING: rotating the PostgreSQL password after the database volume has been
# initialized will make Airflow unable to reach the database unless the
# PostgreSQL data directory/credentials are also updated. Keep FERNET_KEY
# stable: changing it invalidates all stored TOTP enrollments (delete rows in
# airflow_totp_enrollment and re-enroll).
set -euo pipefail

NAMESPACE="${NAMESPACE:-airflow}"
ADMIN_USERNAME="${AIRFLOW_ADMIN_USERNAME:-airflow}"
ADMIN_EMAIL="${AIRFLOW_ADMIN_EMAIL:-airflow@example.com}"

for cmd in kubectl openssl python3; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "error: required command not found: $cmd" >&2
    exit 1
  fi
done

SECRET_NAMES=(
  airflow-fernet-key
  airflow-jwt-secret
  airflow-api-secret-key
  airflow-postgres-secret
  airflow-metadata-secret
  airflow-result-backend-secret
  airflow-redis-secret
  airflow-broker-url-secret
  airflow-admin-secret
)

existing=()
for name in "${SECRET_NAMES[@]}"; do
  if kubectl -n "$NAMESPACE" get secret "$name" >/dev/null 2>&1; then
    existing+=("$name")
  fi
done

if ((${#existing[@]} > 0)) && [[ "${FORCE:-0}" != "1" ]]; then
  echo "Refusing to overwrite existing Secrets in namespace '${NAMESPACE}':" >&2
  printf '  %s\n' "${existing[@]}" >&2
  echo "Re-run with FORCE=1 only if you intentionally want to rotate credentials." >&2
  exit 1
fi

random_hex() {
  openssl rand -hex "${1:-32}"
}

urlencode() {
  python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"
}

fernet_key() {
  python3 - <<'PY'
import base64
import os
print(base64.urlsafe_b64encode(os.urandom(32)).decode())
PY
}

kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

apply_secret() {
  local name="$1"
  shift
  kubectl -n "$NAMESPACE" create secret generic "$name" "$@" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
}

FERNET_KEY="$(fernet_key)"
JWT_SECRET="$(random_hex 32)"
API_SECRET_KEY="$(random_hex 32)"
POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-$(random_hex 24)}"
POSTGRES_REPLICATION_PASSWORD="$(random_hex 24)"
REDIS_PASSWORD="${REDIS_PASSWORD:-$(random_hex 24)}"
ADMIN_PASSWORD="${AIRFLOW_ADMIN_PASSWORD:-$(random_hex 16)}"

PG_PASSWORD_ENCODED="$(urlencode "$POSTGRES_PASSWORD")"
REDIS_PASSWORD_ENCODED="$(urlencode "$REDIS_PASSWORD")"
METADATA_CONN="postgresql+psycopg://postgres:${PG_PASSWORD_ENCODED}@airflow-postgresql:5432/postgres"
RESULT_BACKEND_CONN="db+postgresql+psycopg://postgres:${PG_PASSWORD_ENCODED}@airflow-postgresql:5432/postgres"
BROKER_URL="redis://:${REDIS_PASSWORD_ENCODED}@airflow-redis:6379/0"

apply_secret airflow-fernet-key \
  --from-literal=fernet-key="$FERNET_KEY"
apply_secret airflow-jwt-secret \
  --from-literal=jwt-secret="$JWT_SECRET"
apply_secret airflow-api-secret-key \
  --from-literal=api-secret-key="$API_SECRET_KEY"
apply_secret airflow-postgres-secret \
  --from-literal=postgres-password="$POSTGRES_PASSWORD" \
  --from-literal=password="$POSTGRES_PASSWORD" \
  --from-literal=replication-password="$POSTGRES_REPLICATION_PASSWORD"
apply_secret airflow-metadata-secret \
  --from-literal=connection="$METADATA_CONN"
apply_secret airflow-result-backend-secret \
  --from-literal=connection="$RESULT_BACKEND_CONN"
apply_secret airflow-redis-secret \
  --from-literal=password="$REDIS_PASSWORD"
apply_secret airflow-broker-url-secret \
  --from-literal=connection="$BROKER_URL"
apply_secret airflow-admin-secret \
  --from-literal=username="$ADMIN_USERNAME" \
  --from-literal=password="$ADMIN_PASSWORD" \
  --from-literal=email="$ADMIN_EMAIL"

echo "Created/updated ${#SECRET_NAMES[@]} Secrets in namespace '${NAMESPACE}'."
echo "Admin username: ${ADMIN_USERNAME}"
echo "Retrieve the generated admin password with:"
echo "  kubectl -n ${NAMESPACE} get secret airflow-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo"
