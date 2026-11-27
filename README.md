# kagent-substrate

> Self-contained proof of concept: a self-hosted agentic runtime on GKE using
> **kagent 1.0 + Agent Substrate**. Everything needed deploys from this repo —
> a minimal GKE cluster (zero GPU, Kubernetes ≥ 1.37), the platform, and the
> demo workloads. No pre-existing infrastructure required.

**Status: validated end-to-end (2026-11-27).** Deploy with
[docs/setup.md](docs/setup.md), then run the acceptance walkthrough in
[docs/usage.md](docs/usage.md) (`./scripts/demo.sh`).

Engineering conventions adapted from [vllm-gke](https://github.com/iheb24/vllm-gke) —
this repo does not depend on it.

## What this PoC demonstrates

- Built-in MCP tools from the bundled `kagent-tool-server`, narrowed to read-only
- A custom MCP server (Deployment + Service) registered via `RemoteMCPServer`
  (`STREAMABLE_HTTP`), gated by human-in-the-loop approval
- OCI-packaged, digest-pinned agent skills
- Long-term agent memory backed by PostgreSQL + pgvector
- Agent Substrate suspend/resume, with model credentials injected at the egress
  gateway — never inside the agent sandbox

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
│   ├── apply-agent.sh         # deploy TEI, custom MCP server, and agent resources
│   ├── demo.sh                # executable acceptance walkthrough
│   └── teardown.sh            # destroy infra, Artifact Registry repo, and billing audit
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
