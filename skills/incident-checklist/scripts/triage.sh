#!/usr/bin/env bash
set -euo pipefail

namespace="${1:?usage: triage.sh <namespace>}"

echo "== pods in ${namespace} =="
kubectl get pods -n "${namespace}" -o wide
echo
echo "== recent warning events =="
kubectl get events -n "${namespace}" --field-selector type=Warning \
  --sort-by=.lastTimestamp | tail -n 10
echo
echo "== containers with restarts =="
kubectl get pods -n "${namespace}" \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.containerStatuses[*].restartCount}{"\n"}{end}'
