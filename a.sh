#!/usr/bin/env bash
set -Eeuo pipefail

cd "$(dirname "$0")"

command -v kubectl >/dev/null 2>&1 || {
  echo "kubectl is required and must be configured."
  exit 1
}

[[ -x ./bootstrap.sh ]] || chmod +x ./bootstrap.sh

echo "=== Kubernetes node capacity ==="
kubectl get nodes -o wide
kubectl describe nodes | sed -n '/Capacity:/,/Allocatable:/p' || true

if kubectl top nodes >/dev/null 2>&1; then
  echo "=== Current node usage ==="
  kubectl top nodes
else
  echo "Metrics API unavailable; skipping live CPU/memory usage."
fi

echo "=== Storage classes ==="
kubectl get storageclass || true

echo "=== Deploying ILA stack ==="
exec ./bootstrap.sh "$@"
