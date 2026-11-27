## What / Why

<!-- What does this PR change and why? Link issues/planning references. -->

## Verification evidence

<!-- Paste the command output proving the change works (e.g. pre-commit run
     --all-files, terraform plan, kubectl get …, demo step output). -->

## Public-repo checklist

- [ ] No secrets, credentials, or tokens added (gitleaks clean)
- [ ] No project IDs, IPs, or internal hostnames/DNS hard-coded
- [ ] Image references digest-pinned (`@sha256:`), no `:tag` under `k8s/`
- [ ] Docs scope respected (setup/deployment + usage only; anything else stays
      out of the repo)
- [ ] `pre-commit run --all-files` passes locally
