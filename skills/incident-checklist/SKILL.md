---
name: incident-checklist
description: Use when the user asks how to respond to, triage, or mitigate an active incident (outage, degraded service, page-worthy alert). Gives a structured first-response checklist and a triage helper script.
---

# Incident response checklist

Use this skill when the user describes an active incident or asks how to
triage one. Work the checklist in order and keep each step short.

1. Declare the incident and assign roles (incident commander, communications
   lead). One person coordinates; everyone else investigates.
2. Stabilize first: stop the bleeding (rollback, fail over, rate-limit) before
   root-causing anything.
3. Assess impact: which users and services are affected, since when, and how
   badly. Write it down in the incident channel.
4. Communicate: internal update every 30 minutes even if there is no news;
   external status page update if the impact is user-facing.
5. Investigate with live data, not guesses. Prefer the Kubernetes MCP tools
   (`k8s_get_resources`, `k8s_get_pod_logs`) for current cluster state.
6. Mitigate, verify recovery on the signals from step 3, then schedule the
   post-incident review within 48 hours.

## Helper script

`scripts/triage.sh` collects the basic signals for a namespace (pod states,
recent warning events, restart counts). Run it first and include its output
in your assessment:

```bash
scripts/triage.sh <namespace>
```
