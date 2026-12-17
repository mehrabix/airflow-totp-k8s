#!/usr/bin/env bash
# Build (and optionally push) the custom Airflow image with TOTP 2FA and
# DagSmith. Change IMAGE_REPO/IMAGE_TAG here and in helm/override.yaml if you
# publish to a different registry.
#
# Usage:
#   ./scripts/build-image.sh          # build only
#   PUSH=1 ./scripts/build-image.sh   # build and push
set -euo pipefail

IMAGE_REPO="${IMAGE_REPO:-ghcr.io/mehrabix/airflow-totp}"
IMAGE_TAG="${IMAGE_TAG:-3.4.1-dagsmith}"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if ! command -v docker >/dev/null 2>&1; then
  echo "error: docker is required." >&2
  exit 1
fi

docker build -t "${IMAGE_REPO}:${IMAGE_TAG}" "${ROOT_DIR}/app"

if [[ "${PUSH:-0}" == "1" ]]; then
  docker push "${IMAGE_REPO}:${IMAGE_TAG}"
else
  echo "Built ${IMAGE_REPO}:${IMAGE_TAG} (set PUSH=1 to push)."
fi
