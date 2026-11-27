# Setup & deployment

Deploy the whole PoC from this repository: a minimal GKE cluster, kagent 1.0 +
Agent Substrate, and the demo workloads. A GCP project and a model API key are
the only external requirements.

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
- A model API key (the PoC was validated with a
  [Kimi Code](https://www.kimi.com/code/docs/en/) key; any OpenAI-compatible
  provider works by editing `k8s/agent/model-config.yaml`).

## 1. Infrastructure (cluster, network, bucket, IAM)

```bash
cd infra/environments/dev
cp terraform.tfvars.example terraform.tfvars   # set project_id and your public IPv4
terraform init \
  -backend-config="bucket=<your-state-bucket>" \
  -backend-config="prefix=kagent-substrate"
terraform apply
```

Creates: VPC + Cloud NAT, a zonal GKE cluster (zero GPU, private nodes,
authorized networks limited to your IP, Workload Identity), the snapshot
bucket, and the service accounts. ~10 minutes.

## 2. Demo images

```bash
export PROJECT_ID=<your-gcp-project>
./scripts/publish-images.sh
```

Builds the custom MCP server and the skill OCI image with Cloud Build (no
local Docker needed), pushes them to Artifact Registry, and pins the resulting
digests into `k8s/mcp-server/deployment.yaml` and
`k8s/agent/agent-template.yaml`. Re-run it whenever either source changes.

## 3. Platform install

```bash
./scripts/install.sh
```

Ordered, idempotent install: namespaces → CRDs → in-cluster PostgreSQL +
pgvector → Substrate identity pools → issuer-aware auth ConfigMap →
PodCertificate controller → database roles/schemas and
`CREATE EXTENSION vector` → connection-string Secrets → `substrate-atelet` →
`substrate` (+ Workload Identity annotations and the exchange NetworkPolicy
workaround) → kagent.

Secrets are generated at install time and never stored in git. The model key
is read from `OPENAI_API_KEY`, or from a gitignored `.env` file containing the
bare key when the variable is unset.

## 4. Demo workloads

```bash
./scripts/apply-agent.sh
```

Deploys the TEI embedding server and the custom MCP server, then applies the
ModelConfigs, RemoteMCPServer, Harness (long-term memory on), AgentTemplate,
and Agent. The snapshot bucket name is substituted from the Terraform output,
so no project-specific value is committed.

The Agent is ready when all its conditions are true:

```bash
kubectl get agent demo-agent -n kagent \
  -o jsonpath='{range .status.conditions[*]}{.type}{"="}{.status}{"\n"}{end}'
```

`Ready=False` with reason `ActorTemplateRetrying` in the first minutes is
expected while the golden snapshot is built. See `docs/usage.md` if it
persists.

## 5. The demo

```bash
./scripts/demo.sh
```

Executable acceptance walkthrough — see `docs/usage.md` for a guided,
step-by-step description of what it does and what you should see.

## 6. Teardown

```bash
./scripts/teardown.sh
```

Destroys everything created above (terraform destroy, Artifact Registry repo,
kubeconfig entries) and prints a billing audit. Persistent disks created from
PVCs are not covered by terraform state — the audit lists remaining disks with
creation dates so you can delete any orphan.
