#!/usr/bin/env bash
set -euo pipefail

KAGENT_NS="kagent"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PLACEHOLDER_DIGEST="sha256:0000000000000000000000000000000000000000000000000000000000000000"

log() { printf '\n== %s ==\n' "$*"; }
die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

for cmd in kubectl openssl sed; do
  command -v "${cmd}" >/dev/null 2>&1 || die "required tool '${cmd}' not found in PATH"
done

log "digest checks"
if grep -q "${PLACEHOLDER_DIGEST}" "${REPO_ROOT}/k8s/mcp-server/deployment.yaml" \
  || grep -q "${PLACEHOLDER_DIGEST}" "${REPO_ROOT}/k8s/agent/agent-template.yaml"; then
  die "placeholder digest in the MCP server or skill reference; run scripts/publish-images.sh first"
fi
if grep -q "${PLACEHOLDER_DIGEST}" "${REPO_ROOT}/k8s/embeddings/deployment.yaml"; then
  die "placeholder digest in k8s/embeddings/deployment.yaml; pin the TEI image digest first, e.g.:
  docker buildx imagetools inspect ghcr.io/huggingface/text-embeddings-inference:cpu-1.9.4"
fi

log "snapshot bucket"
if [ -z "${SNAPSHOT_BUCKET:-}" ]; then
  SNAPSHOT_BUCKET="$(terraform -chdir="${REPO_ROOT}/infra/environments/dev" output -raw snapshot_bucket_name 2>/dev/null)" \
    || die "SNAPSHOT_BUCKET unset and terraform output failed; export SNAPSHOT_BUCKET=<bucket> or apply infra first"
fi
echo "using snapshot bucket: ${SNAPSHOT_BUCKET}"

log "embedding secret"
if ! kubectl get secret tei-embed-apikey -n "${KAGENT_NS}" >/dev/null 2>&1; then
  kubectl create secret generic tei-embed-apikey -n "${KAGENT_NS}" \
    --from-literal=api-key="$(openssl rand -hex 24)"
fi

log "embeddings (TEI)"
kubectl apply -f "${REPO_ROOT}/k8s/embeddings/"

log "custom MCP server"
kubectl apply -f "${REPO_ROOT}/k8s/mcp-server/"

log "vllm-gke upstream wiring"
VLLM_PORT="${VLLM_PORT:-80}"
if [ -n "${VLLM_BASE_URL:-}" ]; then
  echo "using explicit VLLM_BASE_URL=${VLLM_BASE_URL}"
else
  if [ -z "${VLLM_LB_IP:-}" ]; then
    VLLM_LB_IP="$(kubectl get endpointslice vllm-upstream-1 -n "${KAGENT_NS}" \
      -o jsonpath='{.endpoints[0].addresses[0]}' 2>/dev/null || true)"
  fi
  [ -n "${VLLM_LB_IP:-}" ] \
    || die "set VLLM_LB_IP (from './scripts/vllm-gpu.sh expose') or VLLM_BASE_URL before applying agent resources"
  echo "wiring vllm-upstream.${KAGENT_NS}.svc.cluster.local:${VLLM_PORT} -> ${VLLM_LB_IP}:${VLLM_PORT}"
  kubectl apply -f - <<EOF
apiVersion: v1
kind: Service
metadata:
  name: vllm-upstream
  namespace: ${KAGENT_NS}
spec:
  ports:
    - name: http
      protocol: TCP
      port: ${VLLM_PORT}
      targetPort: ${VLLM_PORT}
---
apiVersion: discovery.k8s.io/v1
kind: EndpointSlice
metadata:
  name: vllm-upstream-1
  namespace: ${KAGENT_NS}
  labels:
    kubernetes.io/service-name: vllm-upstream
addressType: IPv4
ports:
  - name: http
    protocol: TCP
    port: ${VLLM_PORT}
endpoints:
  - addresses:
      - "${VLLM_LB_IP}"
EOF
fi

log "agent resources"
sed "s|gs://PROJECT_ID-kagent-snapshots/kagent/|gs://${SNAPSHOT_BUCKET}/kagent/|" \
  "${REPO_ROOT}/k8s/agent/harness.yaml" | kubectl apply -f -
if [ -n "${VLLM_BASE_URL:-}" ]; then
  sed "s|http://vllm-upstream.kagent.svc.cluster.local/v1|${VLLM_BASE_URL}|" \
    "${REPO_ROOT}/k8s/agent/model-config.yaml" | kubectl apply -f -
else
  kubectl apply -f "${REPO_ROOT}/k8s/agent/model-config.yaml"
fi
kubectl apply -f "${REPO_ROOT}/k8s/agent/embedding-model-config.yaml"
kubectl apply -f "${REPO_ROOT}/k8s/agent/remote-mcp-server.yaml"
kubectl apply -f "${REPO_ROOT}/k8s/agent/agent-template.yaml"
kubectl apply -f "${REPO_ROOT}/k8s/agent/agent.yaml"

log "status"
kubectl rollout status deployment/tei-embed -n "${KAGENT_NS}" --timeout=300s
kubectl rollout status deployment/my-custom-mcp -n "${KAGENT_NS}" --timeout=300s
kubectl get remotemcpserver -n "${KAGENT_NS}"
kubectl get agent -n "${KAGENT_NS}"
echo "demo-agent conditions:"
kubectl get agent demo-agent -n "${KAGENT_NS}" \
  -o jsonpath='{range .status.conditions[*]}{.type}{"="}{.status}{" "}{.reason}{"\n"}{end}' || true
