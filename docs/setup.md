# Setup & deployment (`vllm-gke` branch)

Deploy the end-to-end self-hosted stack: a minimal CPU-only GKE cluster running
kagent 1.0 + Agent Substrate, wired to your own self-hosted inference cluster
deployed from [vllm-gke](https://github.com/iheb24/vllm-gke).

Prefer to run without a GPU cluster? Use the `main` branch instead, which
points `ModelConfig` at an external OpenAI-compatible API key.

> **Warning: the kagent controller gRPC API (port 8083) and the Agent Substrate
> APIs must never be exposed publicly.** This installation keeps the controller
> auth mode at `insecure` (acceptable only because the API is unreachable from
> outside the cluster). Always access it with
> `kubectl port-forward svc/kagent-controller 8083:8083 -n kagent`. Never create
> a LoadBalancer or Ingress in front of it.

## Pinned versions

| Component | Version |
|---|---|
| GKE (RAPID channel) | 1.37.x (verified with `v1.37.1-gke.2097000`; kagent requires ≥ 1.37) |
| kagent chart + CLI | 1.0.0 |
| Agent Substrate charts | 1.0.0 (`substrate`, `substrate-atelet`, `substrate-crds`, `substrate-podcert`) |
| Worker image | `ghcr.io/kagent-dev/substrate/ateworker-gvisor:v1.0.0` |
| Terraform google provider | 8.12.0 (locked in `.terraform.lock.hcl`) |
| postgres + pgvector | `pgvector/pgvector:pg17` (digest-pinned in `k8s/postgres/`) |
| TEI embeddings | `ghcr.io/huggingface/text-embeddings-inference:cpu-1.9.4` (digest-pinned in `k8s/embeddings/`) |
| Demo images | built by `scripts/publish-images.sh`, referenced by digest only |

## Prerequisites

- macOS with Homebrew. Required CLIs:
  `terraform`, `kubectl`, `helm`, `gcloud`, `jq`, `openssl`, `psql`
  (`brew install libpq`), `grpcurl`, and the Agent Substrate plugin
  `kubectl-ate` v1.0.0 (see the kagent installation guide).
- `gcloud auth application-default login` done (Terraform uses ADC).
- A GCP project with the Compute, GKE, IAM, Storage, Artifact Registry, and
  Cloud Build APIs enabled.
- A deployed [vllm-gke](https://github.com/iheb24/vllm-gke) cluster (with tool
  calling enabled on the vLLM chart and its `vllm-api-key` value ready), plus
  its kubeconfig context available locally (`VLLM_KUBE_CONTEXT` if not named
  `*_vllm-cluster`).

## 1. Infrastructure (cluster, network, bucket, IAM)

```bash
cd infra/environments/dev
cp terraform.tfvars.example terraform.tfvars   # set project_id and your public IPv4
terraform init \
  -backend-config="bucket=<your-state-bucket>" \
  -backend-config="prefix=kagent-substrate"
terraform apply
```

Creates: VPC + Cloud NAT with a **static external NAT IP** (`nat_ip` output), a
zonal GKE cluster (zero GPU, private nodes, authorized networks limited to your
IP, Workload Identity), the snapshot bucket, and the service accounts. ~10
minutes.

## 2. Expose `vllm-gke` exclusively to this cluster

```bash
./scripts/vllm-gpu.sh expose
```

Reads `nat_ip` from Terraform and patches `vllm-gke`'s `EnvoyProxy/semantic-router`
to a `LoadBalancer` with `loadBalancerSourceRanges` locked strictly to
`<nat_ip>/32` (pass extra CIDRs as arguments if you also want local `curl`
access). Note the printed `VLLM_LB_IP` value for step 5.

## 3. Demo images

```bash
export PROJECT_ID=<your-gcp-project>
./scripts/publish-images.sh
```

Builds the custom MCP server and the skill OCI image with Cloud Build (no
local Docker needed), pushes them to Artifact Registry, and pins the resulting
digests into `k8s/mcp-server/deployment.yaml` and
`k8s/agent/agent-template.yaml`. Re-run it whenever either source changes.

## 4. Platform install

```bash
export VLLM_API_KEY=<your-vllm-api-key>
./scripts/install.sh
```

Ordered, idempotent install: namespaces → CRDs → in-cluster PostgreSQL +
pgvector → Substrate identity pools → issuer-aware auth ConfigMap →
PodCertificate controller → database roles/schemas and
`CREATE EXTENSION vector` → connection-string Secrets → `substrate-atelet` →
`substrate` (+ Workload Identity annotations and the exchange NetworkPolicy
workaround) → kagent.

Secrets are generated at install time and never stored in git. The `vllm-gke`
API key is read from `VLLM_API_KEY`, or from a gitignored `.env` file
containing the bare key when the variable is unset, and stored in Secret
`vllm-api-key`.

## 5. Demo workloads

```bash
export VLLM_LB_IP=<ip-printed-in-step-2>
./scripts/apply-agent.sh
```

Wires an in-cluster `Service` (`vllm-upstream.kagent.svc.cluster.local`) and
`EndpointSlice` pointing to `VLLM_LB_IP` so Agent Substrate's `atenet-egress`
routes to `vllm-gke` by hostname (Substrate egress policies reject raw IP
origins). If you have your own DNS name in front of `vllm-gke`, set
`VLLM_BASE_URL` instead.

Then deploys the TEI embedding server and the custom MCP server, and applies
the ModelConfigs (`Qwen/Qwen2.5-Coder-14B-Instruct-AWQ` on `vllm-gke`),
RemoteMCPServer, Harness (long-term memory on), AgentTemplate, and Agent. The
snapshot bucket name is substituted from the Terraform output, so no
project-specific value is committed.

The Agent is ready when all its conditions are true:

```bash
kubectl get agent demo-agent -n kagent \
  -o jsonpath='{range .status.conditions[*]}{.type}{"="}{.status}{"\n"}{end}'
```

`Ready=False` with reason `ActorTemplateRetrying` in the first minutes is
expected while the golden snapshot is built. See `docs/usage.md` if it
persists.

## 6. The demo (with KEDA GPU wake/sleep)

`vllm-gke` scales its L4 GPU node to zero when idle. Pin the GPU up before the
demo so KEDA does not scale it down mid-walkthrough, then hand control back
afterward:

```bash
./scripts/vllm-gpu.sh wake
./scripts/demo.sh
./scripts/vllm-gpu.sh sleep
```

Or let `demo.sh` handle both automatically (`./scripts/demo.sh --manage-gpu`).
See `docs/usage.md` for a guided, step-by-step description of what it does and
what you should see.

## 7. Teardown

```bash
./scripts/teardown.sh
```

Re-enables scale-to-zero and locks the `vllm-gke` Envoy Gateway back to
`ClusterIP` (when the `vllm-cluster` context is reachable), then destroys
everything created above (terraform destroy, Artifact Registry repo,
kubeconfig entries) and prints a billing audit. Persistent disks created from
PVCs are not covered by terraform state — the audit lists remaining disks with
creation dates so you can delete any orphan.
