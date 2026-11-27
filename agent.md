# Agent Instructions — kagent-substrate

Guidelines for agentic contributors (Kimi and others). Reviewers hold human
contributors to the same rules.

## 1. Project intent

- Self-contained PoC of a self-hosted agentic runtime on GKE using
  kagent 1.0 and Agent Substrate. This repo provisions everything it needs — a minimal GKE
  cluster (zero GPU, K8s ≥ 1.37), the platform, and the demo workloads — and
  must stay deployable by a reader with only a GCP project and an API key.
- The interest is the framework and its production-shaped setup, not the demo
  agent's personality — keep the demo agent deliberately simple.
- This repo will become public: the standards below apply from commit #1. It
  must never depend on another repository's live environment; conventions
  adapted from `vllm-gke` are credited in the README but are not a dependency.

## 2. Hard rules

- `pre-commit run --all-files` must pass before every commit; commit messages
  follow Conventional Commits (`feat|fix|docs|chore|ci|build|refactor|test`).
- Image references are digest-pinned (`@sha256:`) everywhere; no `:tag`
  references under `k8s/` (CI-enforced).
- No secrets in git, ever. Secrets are created imperatively
  (`kubectl create secret …`); document the command, never the value.
- GCP access via Workload Identity only; no service-account JSON keys.
- Documentation is limited to setup/deployment (`docs/setup.md`) and usage
  (`docs/usage.md`) plus the README quickstart. Architecture rationale, ADRs,
  threat model, and deferred practices live outside this repo.
- kagent controller gRPC (8083) and Substrate APIs are port-forward only —
  never expose them via LoadBalancer or Ingress.

## 3. Where things live

- `infra/environments/dev/` — Terraform (GCS snapshot bucket, Workload Identity
  bindings, optional agent pool). Never commit real `*.tfvars`; update
  `terraform.tfvars.example` instead.
- `k8s/kagent/` — Helm values files (`substrate.yaml`, `kagent.yaml`,
  `memory.yaml`). Everything reproducible from git.
- `k8s/postgres/` — pgvector database manifests.
- `k8s/agent/` — Harness, AgentTemplate, Agent, ModelConfigs, RemoteMCPServer.
- `k8s/mcp-server/` — Deployment + Service for the custom MCP server.
- `mcp-server/` — MCP server source + Dockerfile.
- `skills/` — skill sources, published as OCI artifacts via
  `scripts/publish-images.sh` (prints digests; manifests reference digests only).
- `scripts/` — `install.sh` (ordered platform install), `publish-images.sh`,
  `demo.sh` (the acceptance test — must pass end to end).

## 4. Verify on cluster — do not assume

kagent 1.0 is freshly GA. These items are verified on the cluster during
bring-up, not assumed from docs:

1. Whether the Harness `allowedAgentTemplates` selector is required in 1.0.0
   (GA docs examples omit it — confirm via the installed CRD).
2. Snapshot URI form for the GCS backend (`gs://` presumed): proven at the
   first real Actor suspend; auth is Workload Identity (decided).
3. The in-cluster TEI server answers `/v1/embeddings` and the memory
   `ModelConfig` retrieves with its 768-dim truncation (proven by the memory
   demo step).
4. Chat `baseUrl`: decided — hosted OpenAI-compatible endpoint
   (`https://api.kimi.ai/coding/v1`, key injected at the egress gateway).
   Verify the `Authorization` header flow end to end on the first invoke.
5. gVisor worker requirements: decided — user-space kernel, runs on the
   `e2-standard-4` system pool. Watch that nodes can fetch gVisor assets from
   the public `gs://gvisor/...` bucket at first worker boot (egress via NAT).
6. Cluster K8s version ≥ 1.37 (`PodCertificateRequest`/`ClusterTrustBundle`
   GA requirement) — the Terraform pins the RAPID channel; confirm the
   provisioned version at install.
7. Exact `kagent-tool-server` tool names via `.status.discoveredTools`
   post-install, before hard-coding any tool name in the AgentTemplate.

## 5. Public-readiness checklist

Before flipping the repository public:

- [ ] `gitleaks detect` over full history: clean
- [ ] No project IDs, IPs, or internal DNS hard-coded (commit `.example`
      files only)
- [ ] LICENSE present (Apache-2.0)
- [ ] README quickstart validated from a clean machine
- [ ] `docs/` contains only setup/deployment + usage
- [ ] CI green on `main`; branch protection enabled
- [ ] Pinned-versions table (kagent chart/CLI, Substrate images, GKE version)
      in `docs/setup.md`
