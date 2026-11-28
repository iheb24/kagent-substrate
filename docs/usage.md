# Usage — the guided demo

The PoC proves six first-class capabilities of the kagent + Agent Substrate
runtime backed by [vllm-gke](https://github.com/iheb24/vllm-gke). Because
`vllm-gke` scales its L4 GPU node to zero after 5 minutes idle, wake and pin
the KEDA `HTTPScaledObject` (`min=1`) before running the walkthrough, then
release it back to scale-to-zero (`min=0`) when done:

```bash
./scripts/vllm-gpu.sh wake
./scripts/demo.sh
./scripts/vllm-gpu.sh sleep
```

You can also run `./scripts/demo.sh --manage-gpu` to wake the GPU on start and
re-enable scale-to-zero automatically on exit. `scripts/demo.sh` exits non-zero
on the first failure.

The script port-forwards the controller (`svc/kagent-controller:8083`) and
drives the agent over the A2A API with `grpcurl`, under a fresh demo user per
run (`X-User-Id: demo-<timestamp>@kagent.dev`). That makes every run hermetic:
long-term memory starts empty, so the tool steps can't be answered from
memory, and the memory step proves a clean save and recall. Whenever a turn
pauses for approval (on any step), the script approves the pending calls and
drives the turn to completion. This page is the guided tour of what it does
and what you should see at each step.

## Step 1 — compilation & discovery

What happens: the script lists the RemoteMCPServers and the Agent's status
conditions.

What you should see: all three servers `ACCEPTED: True`
(`kagent-api`, `kagent-tool-server`, `my-custom-mcp`), and the Agent reporting
`Accepted`, `EgressPoliciesApplied`, `ResolvedRefs`, `Compatible`, and `Ready`
all `True`. `Ready` means Agent Substrate has prepared the golden snapshot the
agent's Actors boot from.

## Step 2 — built-in tools, custom MCP, human approval

What happens: the script sends one task: *"List the pods in the kagent
namespace, then run my_custom_tool to get the next staging deploy window."*

Why it demonstrates three capabilities at once:

- The pod list comes from `k8s_get_resources`, one of the two read-only tools
  the AgentTemplate binds from the bundled `kagent-tool-server` (least
  privilege at tool granularity).
- `my_custom_tool` is served by our own MCP server — a plain Deployment +
  Service registered through a `RemoteMCPServer` (`STREAMABLE_HTTP`).
- That second binding sets `requireApproval: true`, so the turn pauses at
  `TASK_STATE_INPUT_REQUIRED` before the call runs.

What you should see: the task pauses with a `tool_approval_request`. While it
waits, the script shows the Session's Actor in `ACTOR_STATE_SUSPENDED` — the
waiting conversation costs no worker capacity — with its snapshot under the
`gs://…-kagent-snapshots/…` bucket. The script then approves every pending
call (`tool_approval_response`), the turn resumes, and the final answer
arrives: a table of the namespace's pods, followed by the next staging deploy
window (`Friday, 10:00–16:00 UTC`, computed by `my_custom_tool`).

> The model is nondeterministic: it can answer the question without calling
> the approval-gated tool. In that case the script retries once with a more
> directive prompt, and fails rather than passing silently if the HITL path is
> still not exercised. Pauses also come in two shapes — `tool_approval_request`
> (approve the pending calls) and `ask_user_request` (the agent asks a
> clarifying question, e.g. which namespace is affected). `demo.sh` answers
> both: approvals with `tool_approval_response`, questions with a canned
> "proceed with the information available in this cluster" answer.
>
> Approving is an A2A concern: the `kagent` CLI cannot do it (it does not
> request the HITL extension). Clients must send the
> `A2A-Extensions: https://kagent.dev/extensions/hitl/v1` header on **every**
> message — a message without it strands the task at `INPUT_REQUIRED` with no
> payload to answer. `demo.sh` sets it everywhere.

## Step 3 — skill invocation

What happens: the script asks, in the same session, *"We just got paged: the
checkout service is down and users are affected. How should I respond to and
triage this incident?"*

Why: the question matches the `incident-checklist` skill's front-matter
description ("use when the user asks how to respond to, triage, or mitigate an
active incident"). The model selects the skill like a tool, and the agent
follows the instructions packaged in the OCI image — pinned by digest and
mounted read-only into the sandbox.

What you should see: an answer that walks the checklist from
`skills/incident-checklist/SKILL.md` (declare & assign roles → stabilize →
assess impact → communicate → investigate with live data → mitigate & review),
referencing the helper script mounted at
`/skills/incident-checklist/scripts/triage.sh`.

## Step 4 — long-term memory across sessions

What happens: the script tells the agent *"Remember that my staging
deployments always happen on Fridays."* in the session from steps 2–3. It then
opens a **brand-new session** (empty transcript) and asks *"When do I deploy
to staging?"*

Why: the answer can only come from pgvector-backed long-term memory —
`save_memory` / `load_memory` / `prefetch_memory` are injected by the Harness
(`spec.kagent.memory`), with embeddings served by the in-cluster TEI server
and vectors stored in the installation's PostgreSQL.

What you should see: the fresh session answers *"You deploy to staging on
**Fridays**"* (the script greps for `friday` and fails otherwise). Optional
database-level proof:

```bash
kubectl exec -n kagent deploy/postgres -- psql -U postgres -d kagent \
  -c 'SELECT left(content::text, 60), agent_name FROM kagent.memory
      ORDER BY created_at DESC LIMIT 3;'
```

## Step 5 — the Substrate payoff

What happens: the script lists Actors with their states and snapshot URIs
(via `SystemService/ListSubstrateActors` on the controller), then inspects the
worker pod's environment for model credentials.

Why: turns are short and workers are shared. Between turns the Actor suspends
to object storage, so idle sessions hold no compute. Credentials never enter
the sandbox: the egress gateway (`atenet-egress`) injects the model API key
into outbound requests, which is also why rotating the key is a one-step
operation (below).

What you should see: Actors `RUNNING` during a turn and `SUSPENDED` between
turns, snapshots under the GCS bucket, and zero matches for
`openai|api_key|kimi|vllm|secret` in the worker pod environment.

## Day-2 operations

### Rotate the `vllm-gke` API key

```bash
kubectl create secret generic vllm-api-key -n kagent \
  --from-literal=VLLM_API_KEY="<new-key>" --dry-run=client -o yaml | kubectl apply -f -
kubectl rollout restart deployment/atenet-egress -n ate-system
```

Agents never hold the key, so running sessions pick up the new value through
the gateway restart.

### Sessions

Idle sessions expire after 7 days (`config.sessions.idleTtl`). Expiry deletes
the Session record, not its stored A2A history or checkpoints. Force-delete a
Session with `kagent agent session delete <id> --force` — that one cuts a
running turn off and skips the final snapshot.

### Troubleshooting

- `kubectl get agent demo-agent -n kagent -o jsonpath='{.status.conditions}'`
  and `.status.warnings` — the first two places to look.
- Controller: `kubectl logs -n kagent deploy/kagent-controller`.
- Egress / credential injection: `kubectl logs -n ate-system deploy/atenet-egress`.
- WorkerPool health: `kubectl get workerpools -n kagent` and
  `ListSubstrateWorkers` / `ListSubstrateActors` over the forwarded controller
  port.
- The exchange port (8445) is opened by an extra NetworkPolicy from this repo
  (`k8s/substrate/networkpolicy-exchange.yaml`) — without it, snapshot uploads
  time out and Agents report `GoldenActorCrashed` retries.

### Calling the agent over A2A

Any client that speaks A2A can drive the agent through the forwarded
controller port (`lf.a2a.v1.A2AService`). Set `A2A-Version: 1.0` and the HITL
extension header above on every call. JSON field names are lowerCamel
(`message`, `messageId`, `taskId`, `contextId`).
