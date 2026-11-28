#!/usr/bin/env bash
set -euo pipefail

# Helper to manage the companion vllm-gke cluster from this repository:
#   - expose [extra-cidr...]  Expose vllm-gke Envoy Gateway via LoadBalancer restricted
#                             to kagent-cluster's static Cloud NAT IP (+ optional extra CIDRs)
#   - lock                    Revert vllm-gke Envoy Gateway back to ClusterIP
#   - wake                    Pin KEDA HTTPScaledObject min=1 and wait for vllm-server Ready
#   - sleep                   Restore KEDA HTTPScaledObject min=0 (re-enable scale-to-zero)
#   - status                  Show vllm-gke GPU scaling state and Envoy Gateway endpoint
#
# Targets the kubeconfig context in VLLM_KUBE_CONTEXT, or auto-detects a context
# ending in '_vllm-cluster' if unset.

VLLM_NS="vllm"
ENVOY_NS="envoy-gateway-system"
PROXY_NAME="semantic-router"
HSO_NAME="vllm-http-scaledobject"
VLLM_DEPLOY="vllm-server"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat >&2 <<EOF
Usage: $0 {expose [extra-cidr...]|lock|wake|sleep|status}

Environment variables:
  VLLM_KUBE_CONTEXT   kubeconfig context for vllm-cluster (auto-detected if unset)
  KAGENT_NAT_IP       override kagent-cluster static NAT IP (otherwise read from Terraform)
EOF
  exit 1
}

for cmd in kubectl jq; do
  command -v "${cmd}" >/dev/null 2>&1 || die "required tool '${cmd}' not found in PATH"
done

resolve_vllm_ctx() {
  if [ -n "${VLLM_KUBE_CONTEXT:-}" ]; then
    printf '%s' "${VLLM_KUBE_CONTEXT}"
    return
  fi
  local found
  found="$(kubectl config get-contexts -o name | grep -E '_vllm-cluster$|^vllm-cluster$' | head -1 || true)"
  [ -n "${found}" ] || die "VLLM_KUBE_CONTEXT is unset and no '*_vllm-cluster' context was found in kubeconfig"
  printf '%s' "${found}"
}

[ $# -ge 1 ] || usage
action="$1"
shift

VLLM_CTX="$(resolve_vllm_ctx)"
k_vllm() { kubectl --context "${VLLM_CTX}" "$@"; }

case "${action}" in
  expose)
    nat_ip="${KAGENT_NAT_IP:-}"
    if [ -z "${nat_ip}" ]; then
      nat_ip="$(terraform -chdir="${REPO_ROOT}/infra/environments/dev" output -raw nat_ip 2>/dev/null)" \
        || die "KAGENT_NAT_IP unset and terraform output nat_ip failed; apply infra or export KAGENT_NAT_IP=<ip>"
    fi
    cidrs=("${nat_ip}/32")
    for extra in "$@"; do
      cidrs+=("${extra}")
    done
    ranges_json="$(printf '%s\n' "${cidrs[@]}" | jq -R . | jq -s .)"

    echo "Exposing EnvoyProxy/${PROXY_NAME} on ${VLLM_CTX} restricted to: ${cidrs[*]}"
    k_vllm patch envoyproxy "${PROXY_NAME}" -n "${VLLM_NS}" --type merge -p "$(
      jq -n --argjson ranges "${ranges_json}" '{
        spec: {
          provider: {
            type: "Kubernetes",
            kubernetes: {
              envoyService: {
                type: "LoadBalancer",
                loadBalancerSourceRanges: $ranges
              }
            }
          }
        }
      }'
    )"

    echo "Waiting for Envoy Gateway LoadBalancer IP..."
    lb_ip=""
    for _ in $(seq 1 60); do
      svc="$(k_vllm get svc -n "${ENVOY_NS}" \
        --selector="gateway.envoyproxy.io/owning-gateway-namespace=${VLLM_NS},gateway.envoyproxy.io/owning-gateway-name=${PROXY_NAME}" \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
      if [ -n "${svc}" ]; then
        lb_ip="$(k_vllm get svc "${svc}" -n "${ENVOY_NS}" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
        [ -n "${lb_ip}" ] && break
      fi
      sleep 5
    done
    [ -n "${lb_ip}" ] || die "timed out waiting for LoadBalancer IP on ${VLLM_CTX}"
    echo "VLLM_LB_IP=${lb_ip}"
    echo "Next: export VLLM_LB_IP=${lb_ip} && ./scripts/apply-agent.sh"
    ;;
  lock)
    echo "Reverting EnvoyProxy/${PROXY_NAME} on ${VLLM_CTX} to ClusterIP..."
    k_vllm patch envoyproxy "${PROXY_NAME}" -n "${VLLM_NS}" --type merge -p '{
      "spec": {
        "provider": {
          "type": "Kubernetes",
          "kubernetes": {
            "envoyService": {
              "type": "ClusterIP",
              "loadBalancerSourceRanges": null
            }
          }
        }
      }
    }'
    echo "vllm-gke Envoy Gateway locked back to ClusterIP."
    ;;
  wake)
    echo "Pinning HTTPScaledObject/${HSO_NAME} replicas.min=1 on ${VLLM_CTX}..."
    k_vllm patch httpscaledobject "${HSO_NAME}" -n "${VLLM_NS}" --type merge \
      -p '{"spec":{"replicas":{"min":1}}}'
    echo "Waiting for deployment/${VLLM_DEPLOY} to become ready (up to 10m for cold GPU boot)..."
    k_vllm rollout status "deployment/${VLLM_DEPLOY}" -n "${VLLM_NS}" --timeout=600s
    echo "vllm-gke GPU tier is warm and pinned up."
    ;;
  sleep)
    echo "Restoring HTTPScaledObject/${HSO_NAME} replicas.min=0 on ${VLLM_CTX}..."
    k_vllm patch httpscaledobject "${HSO_NAME}" -n "${VLLM_NS}" --type merge \
      -p '{"spec":{"replicas":{"min":0}}}'
    echo "vllm-gke scale-to-zero re-enabled (GPU scales down after idle scaledownPeriod)."
    ;;
  status)
    echo "Context: ${VLLM_CTX}"
    k_vllm get httpscaledobject "${HSO_NAME}" -n "${VLLM_NS}" \
      -o jsonpath='HTTPScaledObject: min={.spec.replicas.min} max={.spec.replicas.max} scaledownPeriod={.spec.scaledownPeriod}{"\n"}'
    k_vllm get deployment "${VLLM_DEPLOY}" -n "${VLLM_NS}"
    svc="$(k_vllm get svc -n "${ENVOY_NS}" \
      --selector="gateway.envoyproxy.io/owning-gateway-namespace=${VLLM_NS},gateway.envoyproxy.io/owning-gateway-name=${PROXY_NAME}" \
      -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
    if [ -n "${svc}" ]; then
      k_vllm get svc "${svc}" -n "${ENVOY_NS}" \
        -o jsonpath='Gateway service: type={.spec.type} ip={.status.loadBalancer.ingress[0].ip} sourceRanges={.spec.loadBalancerSourceRanges}{"\n"}'
    fi
    ;;
  *)
    usage
    ;;
esac
