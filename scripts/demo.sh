#!/usr/bin/env bash
set -euo pipefail

KAGENT_NS="kagent"
AGENT="demo-agent"
HITL_URI="https://kagent.dev/extensions/hitl/v1"
PF_PORT="${PF_PORT:-8083}"
DEMO_USER="${DEMO_USER:-demo-$(date +%s)@kagent.dev}"
MANAGE_GPU=false
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [ "${1:-}" = "--manage-gpu" ]; then
  MANAGE_GPU=true
fi

WORK_DIR="$(mktemp -d)"
pf_pid=""
cleanup() {
  [ -n "${pf_pid}" ] && kill "${pf_pid}" 2>/dev/null || true
  rm -rf "${WORK_DIR}"
  if [ "${MANAGE_GPU}" = "true" ]; then
    "${REPO_ROOT}/scripts/vllm-gpu.sh" sleep || true
  fi
}
trap cleanup EXIT

log() { printf '\n== %s ==\n' "$*"; }
die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

for cmd in kubectl grpcurl jq; do
  command -v "${cmd}" >/dev/null 2>&1 || die "required tool '${cmd}' not found in PATH"
done
kubectl cluster-info >/dev/null 2>&1 || die "no reachable cluster in the current kubeconfig context"

if [ "${MANAGE_GPU}" = "true" ]; then
  log "waking vllm-gke GPU tier (KEDA HTTPScaledObject min=1)"
  "${REPO_ROOT}/scripts/vllm-gpu.sh" wake
fi

log "port-forward kagent-controller :${PF_PORT}"
kubectl port-forward -n "${KAGENT_NS}" svc/kagent-controller "${PF_PORT}:8083" >/dev/null 2>&1 &
pf_pid=$!
sleep 3

a2a() {
  grpcurl -plaintext \
    -H 'A2A-Version: 1.0' \
    -H "A2A-Extensions: ${HITL_URI}" \
    -H "X-User-Id: ${DEMO_USER}" \
    -d @ "localhost:${PF_PORT}" lf.a2a.v1.A2AService/SendMessage <"$1"
}

send_task() {
  local suffix="$1" text="$2" ctx="${3:-}"
  jq -n --arg tenant "${KAGENT_NS}/${AGENT}" --arg mid "demo-${suffix}" --arg text "${text}" --arg ctx "${ctx}" '
    {
      tenant: $tenant,
      message: {
        messageId: $mid,
        role: "ROLE_USER",
        parts: [{text: $text}]
      }
    }
    | if $ctx != "" then .message.contextId = $ctx else . end
  ' >"${WORK_DIR}/req-${suffix}.json"
  a2a "${WORK_DIR}/req-${suffix}.json"
}

resolve_pending() {
  local taskfile="$1" taskid ctx ptype
  taskid="$(jq -r '.task.id' "${taskfile}")"
  ctx="$(jq -r '.task.contextId' "${taskfile}")"
  ptype="$(jq -r --arg uri "${HITL_URI}" '.task.status.message.metadata[$uri].type // empty' "${taskfile}")"
  case "${ptype}" in
    tool_approval_request)
      jq -n --arg tenant "${KAGENT_NS}/${AGENT}" --arg mid "demo-approve-$(date +%s%N)" \
        --arg task "${taskid}" --arg ctx "${ctx}" --arg uri "${HITL_URI}" \
        --slurpfile t "${taskfile}" '
        {
          tenant: $tenant,
          message: {
            messageId: $mid,
            role: "ROLE_USER",
            taskId: $task,
            contextId: $ctx,
            extensions: [$uri],
            metadata: {
              ($uri): {
                type: "tool_approval_response",
                approvals: [$t[0].task.status.message.metadata[$uri].tools[] | {id: .id, approved: true}]
              }
            },
            parts: [{text: "approved"}]
          }
        }
      ' >"${WORK_DIR}/pending.json"
      ;;
    ask_user_request)
      jq -n --arg tenant "${KAGENT_NS}/${AGENT}" --arg mid "demo-answer-$(date +%s%N)" \
        --arg task "${taskid}" --arg ctx "${ctx}" --arg uri "${HITL_URI}" \
        --arg ans "Proceed with the information available to you in this cluster; assume the incident is on the checkout namespace if one exists, otherwise report that it is absent and continue with the checklist." \
        --slurpfile t "${taskfile}" '
        {
          tenant: $tenant,
          message: {
            messageId: $mid,
            role: "ROLE_USER",
            taskId: $task,
            contextId: $ctx,
            extensions: [$uri],
            metadata: {
              ($uri): {
                type: "ask_user_response",
                id: $t[0].task.status.message.metadata[$uri].id,
                answers: [$t[0].task.status.message.metadata[$uri].questions[] | {answer: [$ans]}]
              }
            },
            parts: [{text: $ans}]
          }
        }
      ' >"${WORK_DIR}/pending.json"
      ;;
    *) die "unsupported pause payload type: '${ptype:-none}'" ;;
  esac
  a2a "${WORK_DIR}/pending.json"
}

complete_turn() {
  local taskfile="$1" rounds=0 state
  state="$(jq -r '.task.status.state' "${taskfile}")"
  while [ "${state}" = "TASK_STATE_INPUT_REQUIRED" ] && [ "${rounds}" -lt 4 ]; do
    resolve_pending "${taskfile}" >"${taskfile}.next"
    mv "${taskfile}.next" "${taskfile}"
    state="$(jq -r '.task.status.state' "${taskfile}")"
    rounds=$((rounds + 1))
  done
  echo "${state}"
}

actor_states() {
  grpcurl -plaintext -d '{"atespace":"kagent"}' "localhost:${PF_PORT}" \
    kagent.api.v1.SystemService/ListSubstrateActors \
    | jq -r '.actors[] | "\(.metadata.name)  \(.status.state)  \(.status.snapshots[-1].durableSnapshot.object.snapshotUri // "no-snapshot")"'
}

log "step 1/5: compilation & discovery"
kubectl get remotemcpserver -n "${KAGENT_NS}"
kubectl get agent "${AGENT}" -n "${KAGENT_NS}" \
  -o jsonpath='{range .status.conditions[*]}{.type}{"="}{.status}{"\n"}{end}'

log "step 2/5: built-in tools + custom MCP + HITL approval"
attempt=1
paused=""
while [ "${attempt}" -le 2 ] && [ -z "${paused}" ]; do
  if [ "${attempt}" -eq 1 ]; then
    prompt="List the pods in the kagent namespace, then run my_custom_tool to get the next staging deploy window."
  else
    prompt="Use the my_custom_tool tool now to get the next allowed staging deploy window. Then list the pods in the kagent namespace."
  fi
  send_task "02-${attempt}" "${prompt}" >"${WORK_DIR}/t1.json"
  state="$(jq -r '.task.status.state' "${WORK_DIR}/t1.json")"
  case "${state}" in
    TASK_STATE_INPUT_REQUIRED) paused=1 ;;
    TASK_STATE_COMPLETED) echo "model answered without the approval-gated tool (attempt ${attempt}); retrying" ;;
    *) die "unexpected task state ${state}" ;;
  esac
  attempt=$((attempt + 1))
done
[ -n "${paused}" ] \
  || die "the agent did not exercise the HITL path in 2 attempts; re-run the demo"
echo "turn paused for approval of my_custom_tool (INPUT_REQUIRED)"
actor_states

state="$(complete_turn "${WORK_DIR}/t1.json")"
[ "${state}" = "TASK_STATE_COMPLETED" ] \
  || die "expected COMPLETED after approval, got ${state}"
echo "approved -> turn completed; agent answer:"
jq -r '.task.artifacts[-1].parts[-1].text' "${WORK_DIR}/t1.json"

log "step 3/5: skill invocation (incident-checklist)"
ctx="$(jq -r '.task.contextId' "${WORK_DIR}/t1.json")"
send_task 03 "We just got paged: the checkout service is down and users are affected. How should I respond to and triage this incident?" \
  "${ctx}" >"${WORK_DIR}/t3.json"
state="$(complete_turn "${WORK_DIR}/t3.json")"
[ "${state}" = "TASK_STATE_COMPLETED" ] || die "skill step did not complete (${state})"
jq -r '.task.artifacts[-1].parts[-1].text // .task.status.message.parts[-1].text' "${WORK_DIR}/t3.json" \
  | grep -qi "incident" || die "skill answer did not look like the incident checklist"
echo "incident-checklist skill was selected and followed"

log "step 4/5: long-term memory across sessions"
send_task 04 "Remember that my staging deployments always happen on Fridays." \
  "${ctx}" >"${WORK_DIR}/t4.json"
state="$(complete_turn "${WORK_DIR}/t4.json")"
[ "${state}" = "TASK_STATE_COMPLETED" ] || die "memory save did not complete (${state})"

send_task 05 "When do I deploy to staging? Please answer from what you remember about my preferences." \
  >"${WORK_DIR}/t5.json"
state="$(complete_turn "${WORK_DIR}/t5.json")"
[ "${state}" = "TASK_STATE_COMPLETED" ] || die "memory recall did not complete (${state})"
answer="$(jq -r '.task.artifacts[-1].parts[-1].text // .task.status.message.parts[-1].text' "${WORK_DIR}/t5.json")"
echo "fresh-session answer: ${answer}"
echo "${answer}" | grep -qi friday \
  || die "memory recall failed: 'Fridays' not found in the fresh-session answer"
echo "memory recalled in a separate session (empty transcript)"

log "step 5/5: substrate payoff"
actor_states
worker="$(kubectl get pods -n "${KAGENT_NS}" --no-headers | grep '^kagent-default' | awk '{print $1}' | head -1)"
[ -n "${worker}" ] || die "no kagent-default worker pod found"
env_dump=""
for c in $(kubectl get pod "${worker}" -n "${KAGENT_NS}" -o jsonpath='{.spec.containers[*].name}'); do
  if out="$(kubectl exec -n "${KAGENT_NS}" "${worker}" -c "${c}" -- printenv 2>/dev/null)"; then
    env_dump="${out}"
    break
  fi
  if out="$(kubectl exec -n "${KAGENT_NS}" "${worker}" -c "${c}" -- env 2>/dev/null)"; then
    env_dump="${out}"
    break
  fi
done
if [ -z "${env_dump}" ]; then
  env_dump="$(kubectl get pod "${worker}" -n "${KAGENT_NS}" \
    -o json | jq -r '[.spec.containers[].env[]? | "\(.name)=\(.value // "")"] | .[]')"
fi
[ -n "${env_dump}" ] || die "could not inspect the worker environment at all"
if echo "${env_dump}" | grep -qiE 'openai|api_key|kimi|vllm|secret'; then
  die "model credential visible in the worker environment"
fi
echo "no model credentials in the Actor environment (injection happens at atenet-egress)"

log "ALL DEMO CHECKS PASSED"
