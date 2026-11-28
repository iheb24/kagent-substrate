# kagent-substrate (`vllm-gke` branch)

> End-to-end self-hosted agentic runtime on GKE: **kagent 1.0 + Agent Substrate**
> consuming a self-hosted **vLLM** inference stack from
> [vllm-gke](https://github.com/iheb24/vllm-gke) (`Qwen/Qwen2.5-Coder-14B-Instruct-AWQ`).
> Everything in the agentic runtime deploys from this repo — a minimal CPU-only
> GKE cluster (Kubernetes ≥ 1.37), the platform, and the demo workloads — wired
> to `vllm-gke` over a static Cloud NAT IP with gateway IP allowlisting.

Deploy with [docs/setup.md](docs/setup.md), then run the acceptance walkthrough
in [docs/usage.md](docs/usage.md) (`./scripts/vllm-gpu.sh wake && ./scripts/demo.sh`,
followed by `./scripts/vllm-gpu.sh sleep`).

Prefer to test without deploying a GPU inference cluster? Switch to the `main`
branch, which targets an external OpenAI-compatible API key instead.

## What this PoC demonstrates

- End-to-end self-hosted inference against [vllm-gke](https://github.com/iheb24/vllm-gke)
  (Envoy Gateway restricted to this cluster's static Cloud NAT IP, with KEDA
  scale-to-zero GPU wake/sleep around the demo window)
- Built-in MCP tools from the bundled `kagent-tool-server`, narrowed to read-only
- A custom MCP server (Deployment + Service) registered via `RemoteMCPServer`
  (`STREAMABLE_HTTP`), gated by human-in-the-loop approval
- OCI-packaged, digest-pinned agent skills
- Long-term agent memory backed by PostgreSQL + pgvector
- Agent Substrate suspend/resume, with the `vllm-gke` API key injected at the
  egress gateway — never inside the agent sandbox

## Prerequisites (macOS)

```bash
brew install terraform-linters/tap/tflint aquasecurity/trivy/trivy \
  shellcheck shfmt hadolint kubeconform gitleaks
uv pip install pre-commit
```

Node.js (any recent LTS, via nvm or `brew install node`) is also required — the
markdownlint pre-commit hook runs through `npx`.

## Development setup

```bash
pre-commit install
pre-commit install --hook-type commit-msg
pre-commit run --all-files
```

## Repository layout

```text
├── agent.md                   # guidelines for agentic contributors
├── infra/
│   └── environments/dev/      # Terraform: VPC/NAT, minimal GKE cluster (zero GPU), snapshot bucket, IAM
├── k8s/
│   ├── kagent/                # Helm values (substrate, kagent, memory)
│   ├── substrate/             # exchange port NetworkPolicy workaround
│   ├── postgres/              # pgvector database manifests
│   ├── embeddings/            # in-cluster TEI embedding service
│   ├── agent/                 # Harness, AgentTemplate, Agent, ModelConfigs, RemoteMCPServer
│   └── mcp-server/            # Deployment + Service for the custom MCP server
├── mcp-server/                # custom MCP server source + Dockerfile
├── skills/                    # skill sources (published as OCI artifacts)
├── scripts/
│   ├── install.sh             # ordered install: identity pools → db → substrate → kagent
│   ├── publish-images.sh      # build + push, prints digests
│   ├── vllm-gpu.sh            # companion vllm-gke helper: expose, lock, wake, sleep, status
│   ├── apply-agent.sh         # wire vllm-upstream + deploy TEI, custom MCP, and agent resources
│   ├── demo.sh                # executable acceptance walkthrough (--manage-gpu optional)
│   └── teardown.sh            # re-lock vllm-gke, destroy infra, Artifact Registry, billing audit
└── docs/
    ├── setup.md               # deployment guide
    └── usage.md               # demo walkthrough + day-2 ops
```

## Documentation

- [docs/setup.md](docs/setup.md) — deployment guide: prerequisites, pinned
  versions, infrastructure, platform install, demo workloads, teardown.
- [docs/usage.md](docs/usage.md) — the guided demo: what `scripts/demo.sh`
  does step by step, what you should see, and day-2 operations.

Documentation in this repo is intentionally limited to setup/deployment and
usage.
