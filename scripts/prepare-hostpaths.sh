#!/usr/bin/env bash
# Create and permission the hostPath directories backing the static PVs in
# k8s/pv-pvc.yaml. Run this as root on the Kubernetes node that hosts the
# Airflow pods (for single-node clusters such as kind/k3d/minikube, execute it
# inside the node container or provision the same directories on that node).
#
# Usage:
#   sudo ./scripts/prepare-hostpaths.sh
set -euo pipefail

BASE_DIR="${AIRFLOW_HOSTPATH_BASE:-/var/lib/airflow}"
AIRFLOW_UID="${AIRFLOW_UID:-50000}"
AIRFLOW_GID="${AIRFLOW_GID:-0}"
POSTGRES_UID="${POSTGRES_UID:-1001}"
POSTGRES_GID="${POSTGRES_GID:-1001}"
REDIS_UID="${REDIS_UID:-0}"
REDIS_GID="${REDIS_GID:-0}"

if [[ "$(id -u)" -ne 0 ]]; then
  echo "error: run as root (or with sudo) to create and chown ${BASE_DIR}." >&2
  exit 1
fi

# DAGs (writable by Airflow UID 50000 for DagSmith deploys) and logs.
install -d -m 0775 -o "$AIRFLOW_UID" -g "$AIRFLOW_GID" \
  "${BASE_DIR}/dags" "${BASE_DIR}/logs"

# Embedded PostgreSQL runs as UID/GID 1001 (Bitnami image).
install -d -m 0700 -o "$POSTGRES_UID" -g "$POSTGRES_GID" \
  "${BASE_DIR}/postgres"

# Embedded Redis data directory (the chart runs redis-server as UID 0 with
# dropped capabilities, so root must own the directory to traverse it).
install -d -m 0750 -o "$REDIS_UID" -g "$REDIS_GID" \
  "${BASE_DIR}/redis"

echo "Prepared hostPath directories under ${BASE_DIR}:"
ls -ld \
  "${BASE_DIR}/dags" \
  "${BASE_DIR}/logs" \
  "${BASE_DIR}/postgres" \
  "${BASE_DIR}/redis"
