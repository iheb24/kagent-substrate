#!/usr/bin/env bash
set -euo pipefail

KAGENT_VERSION="1.0.0"
SUBSTRATE_VERSION="1.0.0"
KAGENT_NS="kagent"
ATE_NS="ate-system"
PODCERT_NS="podcertificate-controller-system"
DB_NAME="kagent"
DB_HOST="postgres.${KAGENT_NS}.svc.cluster.local"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK_DIR="$(mktemp -d)"
pf_pid=""
trap '[ -n "${pf_pid}" ] && kill "${pf_pid}" 2>/dev/null || true; rm -rf "${WORK_DIR}"' EXIT

log() { printf '\n== %s ==\n' "$*"; }
die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

for cmd in helm kubectl jq openssl psql; do
  command -v "${cmd}" >/dev/null 2>&1 || die "required tool '${cmd}' not found in PATH"
done
command -v kubectl-ate >/dev/null 2>&1 || die "kubectl-ate plugin not found (install the v${SUBSTRATE_VERSION} release)"
kubectl cluster-info >/dev/null 2>&1 || die "no reachable cluster in the current kubeconfig context"

docker_config="${DOCKER_CONFIG:-${HOME}/.docker}"
if [ -f "${docker_config}/config.json" ]; then
  helper="$(jq -r '.credsStore // empty' "${docker_config}/config.json")"
  if [ -n "${helper}" ] && ! command -v "docker-credential-${helper}" >/dev/null 2>&1; then
    export DOCKER_CONFIG="${WORK_DIR}/docker-config"
    mkdir -p "${DOCKER_CONFIG}"
    printf '{}\n' >"${DOCKER_CONFIG}/config.json"
    log "docker credential helper '${helper}' is missing; using anonymous pulls for public charts"
  fi
fi

log "namespaces"
for ns in "${KAGENT_NS}" "${ATE_NS}" "${PODCERT_NS}"; do
  kubectl create namespace "${ns}" --dry-run=client -o yaml | kubectl apply -f -
done
kubectl label namespace "${KAGENT_NS}" ate.dev/api-access=true --overwrite

log "CRDs (kagent ${KAGENT_VERSION}, substrate ${SUBSTRATE_VERSION})"
helm upgrade --install kagent-crds \
  oci://ghcr.io/kagent-dev/kagent/helm/kagent-crds \
  --version "${KAGENT_VERSION}" --namespace "${KAGENT_NS}" --wait
helm upgrade --install substrate-crds \
  oci://ghcr.io/kagent-dev/substrate/helm/substrate-crds \
  --version "${SUBSTRATE_VERSION}" --namespace "${ATE_NS}" --wait

log "postgres (pgvector) database"
if ! kubectl get secret postgres-admin -n "${KAGENT_NS}" >/dev/null 2>&1; then
  kubectl create secret generic postgres-admin -n "${KAGENT_NS}" \
    --from-literal=password="$(openssl rand -hex 24)"
fi
kubectl apply -f "${REPO_ROOT}/k8s/postgres/"
kubectl rollout status deployment/postgres -n "${KAGENT_NS}" --timeout=300s

log "identity pools"
make_ca_pool() {
  local name="$1" ns="$2" key_type="$3"
  if kubectl get secret "${name}" -n "${ns}" >/dev/null 2>&1; then
    echo "pool ${name} already exists, skipping"
  else
    kubectl ate admin make-ca-pool --ca-id=1 --key-type="${key_type}" --name="${name}" --secret-namespace="${ns}"
  fi
}
if kubectl get secret actor-id-jwt-pool -n "${ATE_NS}" >/dev/null 2>&1; then
  echo "pool actor-id-jwt-pool already exists, skipping"
else
  kubectl ate admin make-jwt-pool --key-id=1 --name=actor-id-jwt-pool --secret-namespace="${ATE_NS}"
fi
make_ca_pool service-dns-ca-pool "${PODCERT_NS}" ED25519
make_ca_pool postgres-ca-pool "${PODCERT_NS}" ED25519
make_ca_pool pod-identity-ca-pool "${PODCERT_NS}" ED25519
make_ca_pool actor-id-ca-pool "${ATE_NS}" ED25519
make_ca_pool egress-mitm-ca-pool "${ATE_NS}" ECDSAP256

log "actor identity root certificate"
actor_id_ca_root="$(kubectl get secret actor-id-ca-pool -n "${ATE_NS}" -o jsonpath='{.data.pool}' \
  | base64 --decode | jq -r '.CAs[0].RootCertificateDER' | base64 --decode | openssl x509 -inform der -outform pem)"
kubectl create secret generic actor-id-ca-certs -n "${ATE_NS}" \
  --from-literal=ca.crt="${actor_id_ca_root}" --dry-run=client -o yaml | kubectl apply -f -

log "ate api authentication configmap"
k8s_issuer="$(kubectl get --raw /.well-known/openid-configuration | jq -r .issuer)"
echo "cluster issuer: ${k8s_issuer}"
if [[ "${k8s_issuer}" == https://container.googleapis.com/* ]]; then
  auth_yaml="jwtProviders:
- name: kubernetes
  issuer: ${k8s_issuer}
  audiences: [api.ate-system.svc]
"
else
  auth_yaml="jwtProviders:
- name: kubernetes
  issuer: ${k8s_issuer}
  audiences: [api.ate-system.svc]
  certificateAuthorityFile: /var/run/secrets/kubernetes.io/serviceaccount/ca.crt
  discoveryTokenFile: /var/run/secrets/kubernetes.io/serviceaccount/token
"
fi
kubectl create configmap ate-api-authentication -n "${ATE_NS}" \
  --from-literal=authentication.yaml="${auth_yaml}" --dry-run=client -o yaml | kubectl apply -f -

log "substrate podcertificate controller"
helm upgrade --install substrate-podcert \
  oci://ghcr.io/kagent-dev/substrate/helm/substrate-podcert \
  --version "${SUBSTRATE_VERSION}" --namespace "${PODCERT_NS}" --wait --timeout 5m

log "database setup (roles, schemas, pgvector)"
postgres_admin_password="$(kubectl get secret postgres-admin -n "${KAGENT_NS}" -o jsonpath='{.data.password}' | base64 --decode)"
kubectl port-forward -n "${KAGENT_NS}" svc/postgres 15432:5432 >/dev/null 2>&1 &
pf_pid=$!
for _ in $(seq 1 30); do
  pg_isready -h localhost -p 15432 -U postgres >/dev/null 2>&1 && break
  sleep 1
done
admin_conn="postgresql://postgres:${postgres_admin_password}@localhost:15432/${DB_NAME}?sslmode=disable"

KAGENT_OWNER_PASSWORD="$(openssl rand -hex 24)"
KAGENT_READWRITE_PASSWORD="$(openssl rand -hex 24)"
SUBSTRATE_OWNER_PASSWORD="$(openssl rand -hex 24)"
SUBSTRATE_READWRITE_PASSWORD="$(openssl rand -hex 24)"
export KAGENT_OWNER_PASSWORD KAGENT_READWRITE_PASSWORD SUBSTRATE_OWNER_PASSWORD SUBSTRATE_READWRITE_PASSWORD

curl -sSLo "${WORK_DIR}/kagent-setup.sql" \
  "https://raw.githubusercontent.com/kagent-dev/kagent/refs/tags/v${KAGENT_VERSION}/go/core/pkg/postgressetup/setup.sql"
curl -sSLo "${WORK_DIR}/substrate-setup.sql" \
  "https://raw.githubusercontent.com/kagent-dev/substrate/refs/tags/v${SUBSTRATE_VERSION}/pkg/postgressetup/setup.sql"

psql "${admin_conn}" --no-psqlrc --set=ON_ERROR_STOP=1 --single-transaction \
  --set=kagent_schema=kagent \
  --set=kagent_owner_role=kagent_owner \
  --set=kagent_owner_user=kagent_owner_user \
  --set=kagent_readwrite_role=kagent_readwrite \
  --set=kagent_readwrite_user=kagent_readwrite_user \
  --command='\getenv kagent_owner_password KAGENT_OWNER_PASSWORD' \
  --command='\getenv kagent_readwrite_password KAGENT_READWRITE_PASSWORD' \
  --file="${WORK_DIR}/kagent-setup.sql"
psql "${admin_conn}" --no-psqlrc --set=ON_ERROR_STOP=1 --single-transaction \
  --set=substrate_schema=substrate \
  --set=substrate_owner_role=substrate_owner \
  --set=substrate_owner_user=substrate_owner_user \
  --set=substrate_readwrite_role=substrate_readwrite \
  --set=substrate_readwrite_user=substrate_readwrite_user \
  --command='\getenv substrate_owner_password SUBSTRATE_OWNER_PASSWORD' \
  --command='\getenv substrate_readwrite_password SUBSTRATE_READWRITE_PASSWORD' \
  --file="${WORK_DIR}/substrate-setup.sql"

log "pgvector extension in schema 'extensions'"
psql "${admin_conn}" --no-psqlrc --set=ON_ERROR_STOP=1 \
  --command='CREATE SCHEMA IF NOT EXISTS extensions;' \
  --command='CREATE EXTENSION IF NOT EXISTS vector WITH SCHEMA extensions;' \
  --command='GRANT USAGE ON SCHEMA extensions TO kagent_owner, kagent_readwrite;'

kill "${pf_pid}" 2>/dev/null || true
pf_pid=""

log "connection string secrets"
conn() { printf 'postgresql://%s:%s@%s:5432/%s?sslmode=disable' "$1" "$2" "${DB_HOST}" "${DB_NAME}"; }
kubectl create secret generic kagent-postgres-owner -n "${KAGENT_NS}" \
  --from-literal=ownerConnectionString="$(conn kagent_owner_user "${KAGENT_OWNER_PASSWORD}")" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl create secret generic kagent-postgres-readwrite -n "${KAGENT_NS}" \
  --from-literal=readWriteConnectionString="$(conn kagent_readwrite_user "${KAGENT_READWRITE_PASSWORD}")" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl create secret generic substrate-postgres-owner -n "${ATE_NS}" \
  --from-literal=ownerConnectionString="$(conn substrate_owner_user "${SUBSTRATE_OWNER_PASSWORD}")" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl create secret generic substrate-postgres-readwrite -n "${ATE_NS}" \
  --from-literal=readWriteConnectionString="$(conn substrate_readwrite_user "${SUBSTRATE_READWRITE_PASSWORD}")" \
  --dry-run=client -o yaml | kubectl apply -f -

log "substrate-atelet"
helm upgrade --install substrate-atelet \
  oci://ghcr.io/kagent-dev/substrate/helm/substrate-atelet \
  --version "${SUBSTRATE_VERSION}" --namespace "${ATE_NS}" \
  --wait --timeout 10m \
  -f "${REPO_ROOT}/k8s/kagent/substrate-atelet-values.yaml"
kubectl rollout status daemonset/atelet -n "${ATE_NS}" --timeout=5m

log "substrate control plane"
if [ -z "${SUBSTRATE_STORAGE_GSA:-}" ]; then
  SUBSTRATE_STORAGE_GSA="$(terraform -chdir="${REPO_ROOT}/infra/environments/dev" output -raw substrate_storage_service_account_email 2>/dev/null)" \
    || die "SUBSTRATE_STORAGE_GSA unset and terraform output failed; export SUBSTRATE_STORAGE_GSA=<gsa-email> or apply infra first"
fi
sed "s|SUBSTRATE_STORAGE_GSA_EMAIL|${SUBSTRATE_STORAGE_GSA}|" \
  "${REPO_ROOT}/k8s/kagent/substrate-values.yaml" >"${WORK_DIR}/substrate-values.yaml"
helm upgrade --install substrate \
  oci://ghcr.io/kagent-dev/substrate/helm/substrate \
  --version "${SUBSTRATE_VERSION}" --namespace "${ATE_NS}" \
  --wait --timeout 10m \
  -f "${WORK_DIR}/substrate-values.yaml"

log "workload identity annotations on substrate service accounts"
kubectl annotate sa atelet ate-api-server -n "${ATE_NS}" \
  "iam.gke.io/gcp-service-account=${SUBSTRATE_STORAGE_GSA}" --overwrite

log "exchange network policy (chart named-port gap workaround)"
kubectl apply -f "${REPO_ROOT}/k8s/substrate/networkpolicy-exchange.yaml"

log "model provider secret (vllm-gke API key)"
if ! kubectl get secret vllm-api-key -n "${KAGENT_NS}" >/dev/null 2>&1; then
  if [ -z "${VLLM_API_KEY:-}" ] && [ -f "${REPO_ROOT}/.env" ]; then
    VLLM_API_KEY="$(tr -d '[:space:]' <"${REPO_ROOT}/.env")"
    echo "vllm API key read from the gitignored .env file"
  fi
  [ -n "${VLLM_API_KEY:-}" ] \
    || die "secret vllm-api-key not found in ${KAGENT_NS} and VLLM_API_KEY is unset;
    export VLLM_API_KEY, add a .env file, or create the secret first"
  kubectl create secret generic vllm-api-key -n "${KAGENT_NS}" \
    --from-literal=VLLM_API_KEY="${VLLM_API_KEY}"
fi

log "kagent ${KAGENT_VERSION}"
helm upgrade --install kagent \
  oci://ghcr.io/kagent-dev/kagent/helm/kagent \
  --version "${KAGENT_VERSION}" --namespace "${KAGENT_NS}" \
  --wait --timeout 12m \
  -f "${REPO_ROOT}/k8s/kagent/kagent-values.yaml"
kubectl rollout status deployment/kagent-controller -n "${KAGENT_NS}" --timeout=300s

log "verification"
kubectl get pods -n "${ATE_NS}"
kubectl get pods -n "${KAGENT_NS}"
kubectl get workerpools -n "${KAGENT_NS}"

log "done"
echo "port-forward the controller with: kubectl port-forward -n ${KAGENT_NS} svc/kagent-controller 8083:8083"
