#!/usr/bin/env bash
set -euo pipefail

PROJECT_ID="${PROJECT_ID:?set PROJECT_ID (GCP project that holds the Artifact Registry repo)}"
REGION="${REGION:-us-central1}"
GAR_REPO="${GAR_REPO:-kagent}"
REGISTRY="${REGION}-docker.pkg.dev/${PROJECT_ID}/${GAR_REPO}"
MCP_IMAGE="${REGISTRY}/my-custom-mcp"
SKILL_IMAGE="${REGISTRY}/incident-checklist"
PLACEHOLDER_DIGEST="sha256:0000000000000000000000000000000000000000000000000000000000000000"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

echo ">> ensuring Artifact Registry repo '${GAR_REPO}' exists in ${REGION} (${PROJECT_ID})"
if ! gcloud artifacts repositories describe "${GAR_REPO}" --location="${REGION}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  gcloud artifacts repositories create "${GAR_REPO}" \
    --repository-format=docker --location="${REGION}" --project="${PROJECT_ID}"
fi

build_push() {
  local name="$1" context="$2"
  local tag="${name}:latest"
  gcloud builds submit --project="${PROJECT_ID}" --tag "${tag}" "${context}" 2>&1 \
    | tee /dev/stderr \
    | grep -oE 'digest: sha256:[0-9a-f]{64}' | tail -1 | cut -d' ' -f2
}

echo ">> building and pushing the MCP server image (Cloud Build)"
mcp_digest="$(build_push "${MCP_IMAGE}" "${REPO_ROOT}/mcp-server")"
mcp_ref="${MCP_IMAGE}@${mcp_digest}"
echo "MCP_REF=${mcp_ref}"

echo ">> building and pushing the skill OCI image (Cloud Build)"
skill_digest="$(build_push "${SKILL_IMAGE}" "${REPO_ROOT}/skills/incident-checklist")"
skill_ref="${SKILL_IMAGE}@${skill_digest}"
echo "SKILL_REF=${skill_ref}"

echo ">> pinning digests into manifests"
deployment_file="${REPO_ROOT}/k8s/mcp-server/deployment.yaml"
sed -i.bak "s|image: .*/my-custom-mcp@sha256:[0-9a-f]\{64\}|image: ${mcp_ref}|" "${deployment_file}"
rm -f "${deployment_file}.bak"
template_file="${REPO_ROOT}/k8s/agent/agent-template.yaml"
sed -i.bak "s|oci: .*/incident-checklist@sha256:[0-9a-f]\{64\}|oci: ${skill_ref}|" "${template_file}"
rm -f "${template_file}.bak"

if grep -Rq "${PLACEHOLDER_DIGEST}" "${REPO_ROOT}/k8s"; then
  echo ">> WARNING: placeholder digests remain under k8s/" >&2
  exit 1
fi

echo ">> refreshing the third-party TEI image digest"
tei_file="${REPO_ROOT}/k8s/embeddings/deployment.yaml"
if command -v crane >/dev/null 2>&1; then
  docker_config="${DOCKER_CONFIG:-${HOME}/.docker}"
  if [ -f "${docker_config}/config.json" ]; then
    helper="$(jq -r '.credsStore // empty' "${docker_config}/config.json")"
    if [ -n "${helper}" ] && ! command -v "docker-credential-${helper}" >/dev/null 2>&1; then
      DOCKER_CONFIG="$(mktemp -d)"
      export DOCKER_CONFIG
      printf '{}\n' >"${DOCKER_CONFIG}/config.json"
      echo ">> docker credential helper '${helper}' missing; using anonymous registry access"
    fi
  fi
  tei_digest="$(crane digest ghcr.io/huggingface/text-embeddings-inference:cpu-1.9.4)"
  sed -i.bak "s|ghcr.io/huggingface/text-embeddings-inference:cpu-1.9.4@sha256:[0-9a-f]\{64\}|ghcr.io/huggingface/text-embeddings-inference:cpu-1.9.4@${tei_digest}|" "${tei_file}"
  rm -f "${tei_file}.bak"
  echo "TEI_REF=ghcr.io/huggingface/text-embeddings-inference:cpu-1.9.4@${tei_digest}"
else
  echo ">> crane not found — keeping the pinned TEI digest as-is"
fi

echo ">> done; review and commit the updated manifests"
