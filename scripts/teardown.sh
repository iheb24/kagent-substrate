#!/usr/bin/env bash
set -euo pipefail

REGION="${REGION:-us-central1}"
GAR_REPO="${GAR_REPO:-kagent}"
PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

log() { printf '\n== %s ==\n' "$*"; }

command -v terraform >/dev/null 2>&1 || {
  echo "terraform not found" >&2
  exit 1
}
[ -n "${PROJECT_ID}" ] || {
  echo "PROJECT_ID unset and no gcloud default project" >&2
  exit 1
}

log "vllm-gke cleanup (lock gateway and re-enable GPU scale-to-zero if reachable)"
if "${REPO_ROOT}/scripts/vllm-gpu.sh" status >/dev/null 2>&1; then
  "${REPO_ROOT}/scripts/vllm-gpu.sh" sleep || true
  "${REPO_ROOT}/scripts/vllm-gpu.sh" lock || true
else
  echo "vllm-cluster context not reachable, skipping (run './scripts/vllm-gpu.sh sleep && ./scripts/vllm-gpu.sh lock' if still deployed)"
fi

log "telemetry debug stack (otel collector)"
if kubectl get namespace telemetry >/dev/null 2>&1; then
  helm uninstall otel-collector -n telemetry 2>/dev/null || true
  kubectl delete namespace telemetry --wait=false
else
  echo "telemetry namespace absent, skipping"
fi

log "terraform destroy (cluster, network, bucket, IAM)"
terraform -chdir="${REPO_ROOT}/infra/environments/dev" destroy -input=false -auto-approve

log "artifact registry repo '${GAR_REPO}' (${REGION})"
if gcloud artifacts repositories describe "${GAR_REPO}" --location="${REGION}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  gcloud artifacts repositories delete "${GAR_REPO}" --location="${REGION}" --project="${PROJECT_ID}" --quiet
else
  echo "repo absent, skipping"
fi

log "stale kubeconfig context"
kube_ctx="gke_${PROJECT_ID}_us-central1-a_kagent-cluster"
kubectl config delete-context "${kube_ctx}" 2>/dev/null || true
kubectl config delete-cluster "${kube_ctx}" 2>/dev/null || true
kubectl config delete-user "${kube_ctx}" 2>/dev/null || true

log "billing audit — everything below should print empty/none"
echo "-- clusters:"
gcloud container clusters list --project="${PROJECT_ID}" --format='value(name)' || true
echo "-- networks:"
gcloud compute networks list --project="${PROJECT_ID}" --format='value(name)' | grep kagent || true
echo "-- NAT routers:"
gcloud compute routers list --project="${PROJECT_ID}" --format='value(name)' | grep kagent || true
echo "-- disks (PVC orphans carry no name pattern; verify by creation date):"
gcloud compute disks list --project="${PROJECT_ID}" \
  --format='table(name, sizeGb, creationTimestamp.date(%Y-%m-%d))' || true
echo "-- buckets:"
gcloud storage buckets list --project="${PROJECT_ID}" --format='value(name)' | grep kagent || true
echo "-- GAR repos:"
gcloud artifacts repositories list --project="${PROJECT_ID}" --format='value(name)' | grep kagent || true
echo "-- service accounts:"
gcloud iam service-accounts list --project="${PROJECT_ID}" --format='value(email)' | grep kagent || true

log "done"
echo "note: terraform state remains at gs://<your-state-bucket>/kagent-substrate/ (KBs, no billing impact)"
