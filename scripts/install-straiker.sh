#!/usr/bin/env bash
set -euo pipefail
# Tools installed by scripts/straiker-release.sh tools live in ~/.straiker/bin; a shell that started before that has no PATH entry for it.
export PATH="${HOME}/.straiker/bin:${HOME}/.local/bin:${PATH}"
# AWS CLI v2 pages long output through less, which hangs a tmux session.
export AWS_PAGER=""

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-.}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# Where the Helm charts are read from: this repo's charts/, or (--charts-from-ecr) a copy pulled back from the install's ECR.
CHARTS_ROOT="${REPO_ROOT}/charts"

# OpenTofu's default registry client timeout (10s) is too short for large
# providers (hashicorp/aws in particular) on slow connections — small providers
# finish in time, aws doesn't. Bump both unless the caller already set these.
export TF_REGISTRY_CLIENT_TIMEOUT="${TF_REGISTRY_CLIENT_TIMEOUT:-30}"
export TF_PROVIDER_DOWNLOAD_RETRY="${TF_PROVIDER_DOWNLOAD_RETRY:-5}"

# OpenTofu version installed by --install-tofu. Matches 1-bootstrap.sh.
TOFU_VERSION="1.11.6"
# Installation target — same as 1-bootstrap.sh, works on both CloudShell and
# regular Linux environments without needing sudo.
TOFU_INSTALL_DIR="${HOME}/.local/bin"
TOFU_BIN="${TOFU_INSTALL_DIR}/tofu"

# One state file per install. Default ~/.straiker/install.json; STRAIKER_STATE_FILE points another cluster's install at its
# own file (install-data-layer.sh reads the same variable). A second cluster must not share the first one's file: the
# remembered answers (region, domain, certificates, customer key) would carry over, see check_state_matches_cluster.
STATE_FILE="${STRAIKER_STATE_FILE:-${HOME}/.straiker/install.json}"
STATE_DIR="$(dirname "${STATE_FILE}")"
STATE_SECTION="install"
STATE_SCHEMA_VERSION=1
INSTALLER_BUNDLE_VERSION="${STRAIKER_INSTALLER_BUNDLE_VERSION:-workspace}"
INSTALLER_BUNDLE_HOME="${STRAIKER_INSTALLER_BUNDLE_HOME:-${REPO_ROOT}}"
INSTALLER_BUNDLE_URL="${STRAIKER_INSTALLER_BUNDLE_URL:-}"

TFBE_SRC="${REPO_ROOT}/terraform/aws/tfbe"
EKS_SRC="${REPO_ROOT}/terraform/aws/eks"
ARTIFACTS_SRC="${REPO_ROOT}/terraform/aws/artifacts"
DATA_SRC="${REPO_ROOT}/terraform/aws/data"
# Named EDGE_INFRA_* (not EDGE_*) to avoid colliding with the unrelated
# charts/straiker-edge Helm-chart identifiers (EDGE_RELEASE/EDGE_TYPE/
# EDGE_CHART_NAME) already used throughout this script.
EDGE_INFRA_SRC="${REPO_ROOT}/terraform/aws/edge"
DNS_INFRA_SRC="${REPO_ROOT}/terraform/aws/dns"
OBSERVABILITY_SRC="${REPO_ROOT}/terraform/aws/observability"

# GCP equivalents — only used when CLOUD_PROVIDER=gke.
GCP_TFBE_SRC="${REPO_ROOT}/terraform/gcp/tfbe"
GKE_SRC="${REPO_ROOT}/terraform/gcp/gke"
GCP_ARTIFACTS_SRC="${REPO_ROOT}/terraform/gcp/artifacts"

# Actual tofu runs happen under /tmp, not the bundle dir under $HOME — provider
# plugin downloads are hundreds of MB and $HOME may be tiny (e.g. AWS CloudShell's
# 1 GB home volume). A fixed path (not mktemp) lets .terraform/ provider caches
# and generated backend/tfvars survive across separate phase invocations.
TF_BASE_ROOT="${STRAIKER_TF_WORK_ROOT:-/tmp/straiker-tf}"
TF_WORK_ROOT="${TF_BASE_ROOT}"
set_tf_work_dirs() {
  TFBE_DIR="${TF_WORK_ROOT}/aws/tfbe"
  EKS_DIR="${TF_WORK_ROOT}/aws/eks"
  ARTIFACTS_DIR="${TF_WORK_ROOT}/aws/artifacts"
  DATA_DIR="${TF_WORK_ROOT}/aws/data"
  EDGE_INFRA_DIR="${TF_WORK_ROOT}/aws/edge"
  DNS_INFRA_DIR="${TF_WORK_ROOT}/aws/dns"
  OBSERVABILITY_DIR="${TF_WORK_ROOT}/aws/observability"
  GCP_TFBE_DIR="${TF_WORK_ROOT}/gcp/tfbe"
  GKE_DIR="${TF_WORK_ROOT}/gcp/gke"
  GCP_ARTIFACTS_DIR="${TF_WORK_ROOT}/gcp/artifacts"
}
set_tf_work_dirs
# One working directory per cluster: tfbe's state is a LOCAL file (it bootstraps the state bucket), so a directory shared by
# two clusters made the second install plan to rename the first one's state bucket. An explicit STRAIKER_TF_WORK_ROOT is
# used as given. The provider cache stays shared (TF_PLUGIN_CACHE_DIR keeps pointing at the base).
scope_tf_work_dirs() {
  [[ -z "${STRAIKER_TF_WORK_ROOT:-}" && -n "${CLUSTER_NAME}" ]] || return 0
  TF_WORK_ROOT="${TF_BASE_ROOT}/${CLUSTER_NAME}"
  set_tf_work_dirs
}

# terraform/aws/eks's karpenter.tf provisions the AWS-side IAM/SQS/pod-identity
# resources; this installs the controller itself via its OCI chart.
KARPENTER_VERSION="1.14.0"
KARPENTER_NAMESPACE="karpenter"
# GKE equivalent: the community project's Helm chart (traditional repo, not
# OCI; CRDs and controller are separate charts).
# https://github.com/cloudpilot-ai/karpenter-provider-gcp/blob/main/docs/getting-started/installation.md
KARPENTER_GCP_HELM_REPO_NAME="karpenter-provider-gcp"
KARPENTER_GCP_HELM_REPO_URL="https://cloudpilot-ai.github.io/karpenter-provider-gcp"
KARPENTER_GCP_NAMESPACE="karpenter-system"
KARPENTER_GCP_VERSION="0.6.0"

# terraform/aws/edge's alb_controller.tf provisions the IAM role/Pod Identity
# association unconditionally, as part of phase_edge_infra (which only ever
# runs for EDGE_TYPE=alb — see that function's own comment); this installs
# the controller itself via its Helm chart. Lives in terraform/aws/edge
# rather than terraform/aws/eks so it's created regardless of --install-eks
# (bring-your-own-cluster customers choosing edgeType: alb need this too,
# unlike Karpenter above which only manages nodes for clusters this
# installer itself provisioned).
ALB_CONTROLLER_HELM_REPO_NAME="eks"
ALB_CONTROLLER_HELM_REPO_URL="https://aws.github.io/eks-charts"
ALB_CONTROLLER_RELEASE="aws-load-balancer-controller"
ALB_CONTROLLER_NAMESPACE="kube-system"
ALB_CONTROLLER_SERVICE_ACCOUNT="aws-load-balancer-controller"
ALB_CONTROLLER_VERSION="3.5.0"

# terraform/aws/edge's external_dns.tf provisions the IAM role/Pod Identity
# association for edgeType=xalb when Route53 automation is opted into
# (see XALB_ROUTE53_AUTOMATION's declaration); this installs the controller
# itself via its Helm chart, same split as the ALB controller above.
EXTERNAL_DNS_HELM_REPO_NAME="external-dns"
EXTERNAL_DNS_HELM_REPO_URL="https://kubernetes-sigs.github.io/external-dns/"
EXTERNAL_DNS_RELEASE="external-dns"
EXTERNAL_DNS_NAMESPACE="kube-system"
EXTERNAL_DNS_SERVICE_ACCOUNT="external-dns"

# terraform/aws/edge's cert_manager.tf provisions the IAM role/Pod Identity
# association for edgeType=tailscale (see phase_edge_infra); this installs
# cert-manager itself via its Helm chart, same split as the ALB
# controller/ExternalDNS above. Namespace/ServiceAccount defaults match
# jetstack/cert-manager's own chart defaults.
CERT_MANAGER_HELM_REPO_NAME="jetstack"
CERT_MANAGER_HELM_REPO_URL="https://charts.jetstack.io"
CERT_MANAGER_RELEASE="cert-manager"
CERT_MANAGER_NAMESPACE="cert-manager"
CERT_MANAGER_SERVICE_ACCOUNT="cert-manager"
EXTERNAL_DNS_VERSION="1.21.1"

# External Secrets Operator (third-party chart, same as SaaS: ESO syncs Secrets Manager -> K8s Secrets via
# the ClusterSecretStore "aws-sm"). Its AWS access is Pod Identity (role "<cluster>-eso", created by aws-data).
ESO_HELM_REPO_NAME="external-secrets"
ESO_HELM_REPO_URL="https://charts.external-secrets.io"
ESO_RELEASE="external-secrets"
ESO_NAMESPACE="external-secrets"
ESO_SERVICE_ACCOUNT="external-secrets"
ESO_VERSION="0.14.4"
# Images of the third-party charts above (each chart's default for its pinned version). The release carries them
# (charts/straiker-artifact/values.yaml imageMirror), so once they are in this install's ECR the charts are pointed
# there (third_party_image_args) and need no public registry. Change them together with the chart versions.
KARPENTER_IMAGE_TAG="1.14.0"
ALB_CONTROLLER_IMAGE_TAG="v3.5.0"
EXTERNAL_DNS_IMAGE_TAG="v0.21.0"
ESO_IMAGE_TAG="v0.14.4"
# --identity keycloak (charts/straiker-identity): server and its config Job use the same image.
KEYCLOAK_IMAGE_TAG="26.8.3"
ESO_STORE_NAME="aws-sm"

# --data-layer: Cognito is the frontend's only login. First admin = --admin-email (remembered in install state);
# --reset-admin-password sets that user's Cognito password again from Secrets Manager (recovery).
ADMIN_EMAIL="${ADMIN_EMAIL:-}"

# Phase observability (terraform/aws/observability, EKS only): CloudWatch Observability add-on (Container Insights
# metrics + container logs), alarms and their SNS topic. --alarm-email (repeatable, or comma-separated) subscribes
# addresses to the topic; each must confirm AWS's subscription mail. Remembered (later values are added).
ALARM_EMAILS="${ALARM_EMAILS:-}"
# Opt-in audit trail (phase observability): VPC Flow Logs -> CloudWatch Logs, and a CloudTrail trail -> a private S3 bucket. Remembered.
ENABLE_VPC_FLOW_LOGS="${ENABLE_VPC_FLOW_LOGS:-}"
FLOW_LOGS_TRAFFIC="${FLOW_LOGS_TRAFFIC:-}"
ENABLE_CLOUDTRAIL="${ENABLE_CLOUDTRAIL:-}"
CLOUDTRAIL_MULTI_REGION="${CLOUDTRAIL_MULTI_REGION:-}"
# Encryption-key layout: "single" (one data key, every existing install) or "split" (own keys for EFS/secrets/EBS, fresh installs).
KMS_LAYOUT="${KMS_LAYOUT:-}"
# Deploy the Straiker charts from the customer ECR (OCI) instead of straight from charts/. Remembered once set.
CHARTS_FROM_ECR="${CHARTS_FROM_ECR:-}"
CHARTS_ROOT_READY=false
# --release-dir: a release downloaded from Distr (scripts/straiker-release.sh pull). Images and models are loaded from it
# into this install's ECR and S3 bucket instead of being copied in-cluster from Straiker's registry and bucket.
RELEASE_DIR="${RELEASE_DIR:-}"
# Opt-in OpenTelemetry: a collector (traces -> X-Ray, metrics -> CloudWatch) and an otel-secret the services read. Remembered.
ENABLE_OTEL="${ENABLE_OTEL:-}"
# Aurora layout: "single" (one shared cluster, every existing install) or "split" (a second cluster, "<cluster>-aurora-ascend", for the
# iris and bifrost databases). Decided once and remembered. --bifrost-postgres: Bifrost keeps its config and logs in Postgres.
AURORA_LAYOUT="${AURORA_LAYOUT:-}"
BIFROST_POSTGRES="${BIFROST_POSTGRES:-}"
# Ascend's FP adjustment worker (applies finding disputes to reports). Needs an iris image that contains run_adjustment_worker.py
# (onprem-v2026.11.18 or newer). Remembered.
ASCEND_ADJUSTMENT_WORKER="${ASCEND_ADJUSTMENT_WORKER:-}"
# Node root volumes (system node group and every Karpenter node) on the customer-managed EBS key. Decided once, FRESH installs only:
# changing it on a running cluster replaces every node. ENCRYPT_NODE_VOLUMES_FORCE=true overrides that guard.
ENCRYPT_NODE_VOLUMES="${ENCRYPT_NODE_VOLUMES:-}"
# SaaS-style sign-in (--saas-auth, remembered): Cognito Lambda triggers as in SaaS, the api-gateway on Cognito (PAT exchange through
# CUSTOM_AUTH, tokens carry straikerId/role/scopes). COGNITO_LAMBDA_ZIP = foundation's environment-api lambda.zip.
SAAS_AUTH="${SAAS_AUTH:-}"
COGNITO_LAMBDA_ZIP="${COGNITO_LAMBDA_ZIP:-}"
NO_SAAS_AUTH="${NO_SAAS_AUTH:-}"
# Enable the triggers even when the preflight cannot find the first admin in foundation (they would lock that account out).
SAAS_AUTH_SKIP_ADMIN_CHECK="${SAAS_AUTH_SKIP_ADMIN_CHECK:-}"
# Skip the automatic iris-grader agent/key (Ascend's Argus-based grading then stays off until a key is supplied with ARGUS_V3_GRADER_KEY).
NO_IRIS_GRADER_MINT="${NO_IRIS_GRADER_MINT:-}"
RESET_ADMIN_PASSWORD="${RESET_ADMIN_PASSWORD:-false}"

# --data-layer: also create the AWS backends of the pathfinder suite (SQS queues, Kinesis streams, S3 buckets, Pod Identity
# roles). Remembered in install state; once on it stays on (--pathfinder is a one-way switch).
PATHFINDER="${PATHFINDER:-false}"
# --pathfinder: the Skywalker bridge's receiver (an NLB customers' gateways send OTLP to). Exposure private (internal NLB, VPC only; the
# default) or public (internet-facing). The NLB terminates TLS (the bridge's envoy listens plain on 443), so both need an ACM certificate
# in the cluster's region: the customer's own (--bridge-cert-arn) or one the installer issues for --bridge-domain (DNS validation, as for
# the gateway). The host name defaults to sink.<custom domain> (SaaS: sink[-region].<env>.straiker.ai). Remembered in install state.
BRIDGE_EXPOSURE="${BRIDGE_EXPOSURE:-}"
BRIDGE_CERT_ARN="${BRIDGE_CERT_ARN:-}"
BRIDGE_DOMAIN="${BRIDGE_DOMAIN:-}"
BRIDGE_ALLOWED_CIDRS="${BRIDGE_ALLOWED_CIDRS:-}"
# --data-layer: also create surveyor's AWS backend (blob bucket, Pod Identity roles) and its "prism" Aurora database, and install
# surveyor (prism, job-watcher, scanners) with platform-services. Remembered in install state; once on it stays on.
SURVEYOR="${SURVEYOR:-false}"

# Platform api-gateway exposure: public (default; internet-facing NLB with TLS), internal (internal NLB, VPC only: ask for it with
# --gateway-exposure internal), none (ClusterIP). Remembered in install state. public needs --gateway-cert-arn (ACM certificate in the
# cluster's region): the gateway is never internet-facing without TLS.
GATEWAY_EXPOSURE="${GATEWAY_EXPOSURE:-}"
GATEWAY_CERT_ARN="${GATEWAY_CERT_ARN:-}"
# The gateway's hostname (e.g. api.customer.com). With it the installer requests the ACM certificate itself (DNS validation, fully
# automatic when a public Route53 zone for the domain is in the same account) and points the name at the load balancer.
GATEWAY_DOMAIN="${GATEWAY_DOMAIN:-}"
GATEWAY_ZONE_ID="${GATEWAY_ZONE_ID:-}"
GATEWAY_ALLOWED_CIDRS="${GATEWAY_ALLOWED_CIDRS:-}"

# --data-layer: the customer's identity provider, federated into the Cognito pool ("Sign in with SSO"). One per install.
#   --sso-type google|facebook|amazon|apple|saml|oidc, plus the values that type needs (see --help).
# Secrets (client secret, Apple private key) come from the environment or a hidden prompt, never argv, and are kept in
# Secrets Manager (<cluster>/cognito/sso-credentials). Everything else is remembered in install state.
SSO_TYPE="${SSO_TYPE:-}"
SSO_NAME="${SSO_NAME:-}"
SSO_SAML_METADATA_URL="${SSO_SAML_METADATA_URL:-}"
SSO_SAML_METADATA_FILE="${SSO_SAML_METADATA_FILE:-}"
SSO_OIDC_ISSUER="${SSO_OIDC_ISSUER:-}"
SSO_CLIENT_ID="${SSO_CLIENT_ID:-${SSO_OIDC_CLIENT_ID:-}}"
SSO_EMAIL_CLAIM="${SSO_EMAIL_CLAIM:-}"
SSO_DOMAINS="${SSO_DOMAINS:-}"
SSO_APPLE_TEAM_ID="${SSO_APPLE_TEAM_ID:-}"
SSO_APPLE_KEY_ID="${SSO_APPLE_KEY_ID:-}"
SSO_APPLE_PRIVATE_KEY_FILE="${SSO_APPLE_PRIVATE_KEY_FILE:-}"
ALLOW_SSO_CHANGE="${ALLOW_SSO_CHANGE:-false}"
SKIP_SSO_PREFLIGHT="${SKIP_SSO_PREFLIGHT:-false}"
ROTATE_ADMIN_PASSWORD="${ROTATE_ADMIN_PASSWORD:-false}"
# --sso-type microsoft (--identity keycloak): the Entra ID tenant (directory) ID; empty = any Microsoft account.
SSO_TENANT_ID="${SSO_TENANT_ID:-}"

# The console's sign-in (ENG-563). cognito: Amazon Cognito (AWS only; its sign-in pages and SSO need the internet).
# keycloak: Keycloak inside the install (charts/straiker-identity, phase identity), served at <console>/auth, database in the
# install's Postgres: runs offline and on any cloud, brokers SAML / OIDC / Google / Microsoft / GitHub / LDAP. Decided on the
# first run and remembered (switching later would orphan every user). Default cognito until keycloak has been rehearsed.
IDENTITY="${IDENTITY:-}"
# --identity keycloak: mail relay for invitations, password resets and the first admin's link (any SMTP server; on AWS also
# SES SMTP). SMTP_USERNAME / SMTP_PASSWORD come from the environment, never argv. Remembered (password in Secrets Manager).
SMTP_HOST="${SMTP_HOST:-}"
SMTP_PORT="${SMTP_PORT:-}"
SMTP_FROM="${SMTP_FROM:-}"
SMTP_TLS="${SMTP_TLS:-}"
# --identity keycloak: TOTP for local users (off|optional|required) and Keycloak's password policy string.
MFA_MODE="${MFA_MODE:-}"
PASSWORD_POLICY="${PASSWORD_POLICY:-}"
# --identity keycloak: LDAP / Active Directory user federation (users sign in with their directory password). The bind
# password comes from env LDAP_BIND_PASSWORD. Remembered (password in Secrets Manager).
LDAP_URL="${LDAP_URL:-}"
LDAP_BIND_DN="${LDAP_BIND_DN:-}"
LDAP_USERS_DN="${LDAP_USERS_DN:-}"
LDAP_VENDOR="${LDAP_VENDOR:-}"
LDAP_USER_FILTER="${LDAP_USER_FILTER:-}"
LDAP_START_TLS="${LDAP_START_TLS:-}"

# --data-layer: Amazon SES sending domain (Cognito mail from no-reply@, connect from notifications@).
# DNS records go into a Route53 zone of this account (found automatically, or created for the domain; then its NS
# records must be delegated from the parent zone). Remembered in install state.
SES_DOMAIN="${SES_DOMAIN:-}"
SES_ROUTE53_ZONE_ID="${SES_ROUTE53_ZONE_ID:-}"
# Alternative: the customer's own SES identity (nothing is created): --ses-identity-arn + --ses-from.
SES_IDENTITY_ARN="${SES_IDENTITY_ARN:-}"
SES_FROM="${SES_FROM:-}"
SES_CONFIGURATION_SET="${SES_CONFIGURATION_SET:-}"
# Optional Slack/Teams OAuth for connect (all three are optional; OAuth is on only when the redirect URL and the state secret
# are both set). The secret is read from a file and stored in Secrets Manager "<cluster>/platform/connect-oauth", or the customer
# creates that entry themselves (--connect-oauth-use-existing-secret). The URLs default from the domain when the secret is given.
CONNECT_OAUTH_REDIRECT_URL="${CONNECT_OAUTH_REDIRECT_URL:-}"
CONNECT_OAUTH_RETURN_URL="${CONNECT_OAUTH_RETURN_URL:-}"
CONNECT_OAUTH_STATE_SECRET_FILE="${CONNECT_OAUTH_STATE_SECRET_FILE:-}"
# Alternative to the file: the customer already created the Secrets Manager entry (<cluster>/platform/connect-oauth) themselves.
CONNECT_OAUTH_USE_EXISTING_SECRET="${CONNECT_OAUTH_USE_EXISTING_SECRET:-false}"
# Set by remember_connect_oauth_settings when this run changed connect's OAuth settings (its pods must restart to read them).
CONNECT_OAUTH_CHANGED=false
# Aurora roles whose passwords live in Secrets Manager "<cluster>/db/passwords" (charts/straiker-data databases + readers).
DB_PASSWORD_ROLES="foundation registry databridge connect notify frontend iris bifrost grid_cdc policy_consumer"
# The roles to create: surveyor adds its "prism" database (see surveyor_on, defined with the other state helpers).
db_password_roles() {
  local roles="${DB_PASSWORD_ROLES}"
  if [[ "${SURVEYOR:-false}" == "true" || "$(get_metadata "surveyor" 2>/dev/null || true)" == "true" ]]; then roles+=" prism"; fi
  # --pathfinder: ingest-api and agent-scanner share one "agent_scanner" database.
  if [[ "${PATHFINDER:-false}" == "true" || "$(get_metadata "pathfinder" 2>/dev/null || true)" == "true" ]]; then roles+=" agent_scanner"; fi
  # --identity keycloak: Keycloak's own database.
  if identity_keycloak; then roles+=" keycloak"; fi
  printf '%s' "${roles}"
}
# ClickHouse users (chart straiker-clickhouse `users`) whose passwords live in "<cluster>/clickhouse/credentials".
CLICKHOUSE_PASSWORD_USERS="admin grid_query_ro grid_ingest grid_purge grid_sync"
# Keys of Secret straiker-secrets (SHARED_SECRETS_NAME) kept in Secrets Manager "<cluster>/platform/shared".
SHARED_SECRET_PROPS="INTERNAL_API_KEY SYS__FOUNDATION_API_KEY VLLM_API_KEY SYS__INFERENCE_API_KEY IRIS_ADMIN_API_KEY BOOTSTRAP_ADMIN_PASSWORD BOOTSTRAP_ADMIN_PASSWORD_HASH"

# Shared provider plugin cache across tfbe and eks (both need hashicorp/aws)
# and across invocations — avoids re-downloading the same large provider.
export TF_PLUGIN_CACHE_DIR="${TF_PLUGIN_CACHE_DIR:-${TF_BASE_ROOT}/plugin-cache}"
mkdir -p "${TF_PLUGIN_CACHE_DIR}"

# tofu init with one automatic repair: macOS clears old files from /tmp, which can leave the provider cache half-deleted, and init then
# stops with "existing cached package ... does not match". Rebuild the installer's own cache (never one you pointed it at) and retry once.
# The working directory (TF_WORK_ROOT, /tmp/straiker-tf by default) outlives an install, and tofu caches the backend it last
# initialised in <dir>/.terraform. `init -migrate-state -force-copy` would then COPY that other install's state into the new
# backend (a different cluster, prefix, region or account), and the next apply would modify or destroy its resources. So when
# the cached backend differs from the backend.tf about to be used, drop the cache: the state itself lives remotely, nothing is lost.
reset_stale_backend_cache() {
  local dir=$1 cache="${1}/.terraform/terraform.tfstate"
  [[ -f "${cache}" && -f "${dir}/backend.tf" ]] || return 0
  local verdict
  verdict="$(python3 - "${cache}" "${dir}/backend.tf" <<'PY' 2>/dev/null || true
import json, re, sys
try:
    have = json.load(open(sys.argv[1]))["backend"]["config"]
except Exception:
    sys.exit(0)  # no readable cache: nothing to compare
text = open(sys.argv[2]).read()
want = {k: m.group(1) for k in ("bucket", "key", "region") if (m := re.search(r'^\s*%s\s*=\s*"([^"]*)"' % k, text, re.M))}
pick = lambda d: " ".join(f"{k}={d[k]}" for k in sorted(want) if k in d)
if want and pick(have) != pick(want):
    print(f"STALE|{pick(have)}|{pick(want)}")
PY
)"
  if [[ "${verdict}" == STALE\|* ]]; then
    IFS='|' read -r _ have_cfg want_cfg <<<"${verdict}"
    echo "[*] ${dir} was initialised for a different backend (${have_cfg}); clearing its cache so that state is not migrated into this install's backend (${want_cfg})." >&2
    rm -rf "${dir:?}/.terraform"
  fi
}

tofu_init() {
  local dir=$1 out rc=0
  shift
  reset_stale_backend_cache "${dir}"
  if airgap_on; then
    # Offline: no -upgrade (it re-resolves every module and provider from the registry), and the module cache and lock come from the
    # release.
    local a init_args=()
    for a in "$@"; do [[ "${a}" == -upgrade ]] || init_args+=("${a}"); done
    set -- ${init_args[@]+"${init_args[@]}"}
    airgap_seed_tofu_dir "${dir}"
  fi
  out="$(tofu -chdir="${dir}" init "$@" 2>&1)" || rc=$?
  printf '%s\n' "${out}"
  if [[ ${rc} -ne 0 && "${out}" == *"existing cached package"* ]]; then
    if [[ "${TF_PLUGIN_CACHE_DIR}" == "${TF_BASE_ROOT}"/* ]]; then
      echo "[*] The OpenTofu provider cache is inconsistent (${TF_PLUGIN_CACHE_DIR}); rebuilding it and retrying once." >&2
      rm -rf "${TF_PLUGIN_CACHE_DIR:?}"/*
      mkdir -p "${TF_PLUGIN_CACHE_DIR}"
      rc=0
      tofu -chdir="${dir}" init "$@" || rc=$?
    else
      echo "[*] The OpenTofu provider cache ${TF_PLUGIN_CACHE_DIR} is inconsistent: empty it and re-run." >&2
    fi
  fi
  if [[ ${rc} -ne 0 ]] && airgap_on; then
    echo "[*] OpenTofu init failed in air-gapped mode. If it names a provider or module it could not find or download, the release's tofu bundle (${RELEASE_DIR}/tofu) does not match this installer's terraform/ folder: use the installer inside the release (${RELEASE_DIR}/installer) and re-pull the release." >&2
  fi
  return ${rc}
}

HELM_REPO_NAME="straiker"
HELM_REPO_URL="https://raw.githubusercontent.com/straiker-ai/onprem-installer/dist"
INFRA_RELEASE="straiker-system"
# Namespace shared by every Straiker chart this installer manages. Resolved
# (flag/persisted/prompt, defaulting to "straiker") by capture_install_config.
INFRA_NAMESPACE=""
INFRA_CHART_NAME="straiker-system"
# Installed before straiker-system, since that chart's workloads pull images
# through the ECR mirror this chart populates.
ARTIFACT_RELEASE="straiker-artifact"
ARTIFACT_CHART_NAME="straiker-artifact"
# Must match charts/straiker-artifact's default straikerCredentialSecretName.
STRAIKER_CREDENTIAL_SECRET_NAME="straiker-credential"

# Shared service-to-service credentials Secret read by straiker-core,
# straiker-inference and straiker-ascend; created by phase_shared_secrets.
SHARED_SECRETS_NAME="straiker-secrets"

# Application layer (frontend/bifrost/dex/caddy), installed into the same
# INFRA_NAMESPACE, after straiker-system.
APP_RELEASE="straiker-core"
APP_CHART_NAME="straiker-core"

# Product-gated GPU model servers (charts/straiker-inference) — one Helm
# release per model, installed independently so each can apply/fail/be
# checked on its own. Which models run is derived from PRODUCTS_OPT each
# time, not persisted separately.
INFERENCE_CHART_NAME="straiker-inference"
INFERENCE_SERVICE_ACCOUNT="straiker-inference"
# How many model releases phase_straiker_inference installs at once. Bounded
# so simultaneous GPU node provisioning doesn't risk the account's GPU quota,
# but high enough that one slow cold-start doesn't serialize every model.
INFERENCE_CONCURRENCY=4

# Argus v1 (charts/straiker-defend, release "straiker-defend") was removed from on-prem: Argus v3 (charts/straiker-argus-v3, phase
# straiker-argus-v3, needs --data-layer) is the only detection engine. The old release name is kept only so installs that still have it can
# be cleaned up (retire_defend_v1).
DEFEND_V1_RELEASE="straiker-defend"

# How the local model servers (GPU) are provided. Profile: production (default; one server per GPU, never shared or
# quantized: what customers get) or test (opt-in; may time-slice GPUs and quantize so a small cluster runs the whole fleet).
# Mode: vllm (default; the model fleet runs on GPU nodes here) or bedrock (no GPU fleet). Bedrock is also used by Argus v3's
# context reviewer in every mode, so it is checked with the data layer.
INFERENCE_PROFILE="${INFERENCE_PROFILE:-}"
INFERENCE_MODE="${INFERENCE_MODE:-}"
# TESTING ONLY (not remembered): deploy just these models of the selected products, e.g. when GPU quota covers part of the fleet.
INFERENCE_MODELS="${INFERENCE_MODELS:-}"
# Which models a Defend install runs (remembered). Default fleet: vision, wanda, kev-agentic, kev-non-agentic. The
# optional models (antman, hawkeye, hulk, quicksilver, thor) are off until --enable-models adds them; --disable-models removes any
# default one (for example the Kev models). "none" clears a remembered list. Models are always in the release, so they can
# be switched later by re-running with new values.
ENABLE_MODELS="${ENABLE_MODELS:-}"
DISABLE_MODELS="${DISABLE_MODELS:-}"
OPTIONAL_DEFEND_MODELS="antman hawkeye hulk quicksilver thor"
DEFAULT_DEFEND_MODELS="vision wanda kev-agentic kev-non-agentic"
GPU_PLANNER="${REPO_ROOT}/scripts/gpu_planner.py"
GPU_MODELS_FILE="${REPO_ROOT}/scripts/gpu-models.json"
# EC2 service quota "Running On-Demand G and VT instances" (vCPUs); one server needs about 4.2 vCPUs, so Karpenter picks a .2xlarge node (8 vCPUs).
GPU_VCPU_QUOTA_CODE="L-DB2E81BA"
GPU_NODE_VCPUS=8
# GPU fleet shape (remembered): p4d (default; customer installs, the reference architecture) packs every model server onto
# p4d.24xlarge nodes, 8x A100 40 GB each, one server per GPU: the full fleet (10 servers) is 2 nodes and the pool may grow
# to GPU_MAX_NODES. per-model: one small node per server on the tier each model is validated for (g4dn/g5/g6/g6e), for
# Straiker's own test installs. An install whose models already run without a remembered choice keeps per-model.
GPU_FLEET="${GPU_FLEET:-}"
# Which EC2 type the "p4d" (packed) fleet uses — defaults to p4d.24xlarge (the reference architecture). Override with
# --gpu-instance-type for a stand-in that is faster to get capacity for (e.g. g6e.12xlarge, 4x L40S) while A100/p4d
# capacity is being arranged; same "one pinned type, pack servers onto its GPUs" shape either way. Must be a type
# gpu_instance_spec() below (and scripts/gpu_planner.py's INSTANCE_GPUS) knows the GPU count of.
GPU_INSTANCE_TYPE="${GPU_INSTANCE_TYPE:-}"
GPU_MAX_NODES="${GPU_MAX_NODES:-}"
# Optional EC2 Capacity Reservation(s) / Capacity Block(s) for the GPU nodes (comma-separated cr-... ids). Remembered.
GPU_CAPACITY_RESERVATION="${GPU_CAPACITY_RESERVATION:-}"
# Which Availability Zones the cluster uses, in order (comma-separated, e.g. us-west-2c,us-west-2a): 2 or 3 of them. The FIRST is
# the primary: --provision-strategy min runs every node there. Empty = the region's first 2 AZs (3 with --provision-strategy max).
# Fixed once the cluster exists. Not with --vpc-id (the AZs then come from the subnets you supply).
AVAILABILITY_ZONES_OPT="${AVAILABILITY_ZONES_OPT:-}"
# Skips the GPU capacity probe (a brief real launch of the fleet's GPU instances right after the cluster is built).
SKIP_CAPACITY_PROBE="${SKIP_CAPACITY_PROBE:-false}"
PRODUCTION_SIZING="${PRODUCTION_SIZING:-false}"
P4D_INSTANCE_TYPE="p4d.24xlarge"
P4D_GPUS_PER_NODE=8
P4D_NODE_VCPUS=96
# EC2 service quota "Running On-Demand P instances" (vCPUs): p4d/p4de/p5 count here, not in the G/VT quota.
P_VCPU_QUOTA_CODE="L-417A185B"

# Bedrock inference profiles Argus v3 may invoke (space-separated), as SaaS grants its argus pods: sol is the engine's context
# reviewer default (infra PR #198), terra sits alongside it. Each is an inference profile, so the grant covers the profile
# and the foundation model behind it (any region).
ARGUS_V3_BEDROCK_PROFILES="${ARGUS_V3_BEDROCK_PROFILES:-global.openai.gpt-5.6-sol global.openai.gpt-5.6-terra}"
ARGUS_V3_RELEASE="argus-v3"
ARGUS_V3_SECRET="argus/v3"

# Iris automated red-teaming engine (charts/straiker-ascend) — Straiker's
# "Ascend" product. Installed only when "ascend" is in PRODUCTS_OPT, after
# straiker-inference, straiker-system, and straiker-core.
ASCEND_RELEASE="straiker-ascend"
ASCEND_CHART_NAME="straiker-ascend"
ASCEND_SERVICE_ACCOUNT="straiker-ascend"

# Artifact broker Lambda Function URL — AWS counterpart to the former GCP Cloud
# Function. Returns KEY=VALUE lines (eval-consumable AWS STS creds) from /token,
# JSON from /bifrost-trial and /whoami. Fixed, same for every install.
ARTIFACT_BROKER_BASE_URL="https://2a7owzgkie5zw6dfl4qqg6tfhe0pqkvb.lambda-url.us-east-1.on.aws"
ARTIFACT_BROKER_BIFROST_TRIAL_URL="${ARTIFACT_BROKER_BASE_URL}/bifrost-trial"
ARTIFACT_BROKER_WHOAMI_URL="${ARTIFACT_BROKER_BASE_URL}/whoami"
# Default Bifrost base URL used when the broker's /bifrost-trial response does
# not include a base_url (customer secret not yet seeded with one).
DEFAULT_BIFROST_BASE_URL="https://bifrost.stage.straiker.ai/v1"

# Thin TLS edge (charts/straiker-edge) — routes app.<appDomain> to
# straiker-core's frontend and ascend.<appDomain> to straiker-ascend's control plane.
EDGE_RELEASE="straiker-edge"
EDGE_CHART_NAME="straiker-edge"

# Which cloud this install targets — aws (EKS) or gke. Determines which
# terraform/<provider>/ modules and cloud CLI every phase below calls.
#
# First-run-only: this is a foundational choice everything else depends on,
# so capture_install_config only reads it before it's persisted; once set,
# later invocations always use the stored value. To switch providers,
# delete ~/.straiker/install.json and start over.
CLOUD_PROVIDER="${CLOUD_PROVIDER:-aws}"

AWS_REGION="${AWS_REGION:-}"
# Only exported (see main()) if --aws-profile is passed, so a non-default
# SSO profile session actually reaches the bare aws/tofu calls below.
AWS_PROFILE_OPT="${AWS_PROFILE:-}"

# GCP equivalents of AWS_REGION/AWS_PROFILE_OPT — only used when
# CLOUD_PROVIDER=gke. gcloud credentials come from the caller's own
# environment (gcloud auth login); GCP_PROJECT_OPT just tells Terraform
# which project to target.
GCP_REGION="${GCP_REGION:-}"
GCP_PROJECT_OPT="${GOOGLE_CLOUD_PROJECT:-}"

# How much infrastructure phase_eks_cluster(_gke) provisions — min
# (single-AZ/zone, cheapest, PoC only, default), ha (multi-AZ/zone), or max
# (extra headroom). Same first-run-only treatment as CLOUD_PROVIDER, and for
# the same reason: changing a running cluster's AZ/NAT/node-pool topology in
# place isn't supported by either cloud's Terraform provider. Only
# meaningful when this installer provisions the cluster (--install-eks).
PROVISION_STRATEGY="${PROVISION_STRATEGY:-min}"

# The AWS-managed data tier (Aurora PostgreSQL, ElastiCache Serverless Redis, MSK Serverless, EFS model cache, KMS, Secrets Manager; terraform/aws/data,
# phase 'aws-data') is the only supported AWS install: Argus v3, the platform services and ClickHouse all run on it, as in the SaaS regions. DATA_LAYER
# is therefore true on AWS whatever is passed (--data-layer is still accepted and does nothing) and false only on GKE, which has no data tier.
DATA_LAYER="${DATA_LAYER:-false}"
# Platform services installed by phase platform-services (also drives platform-sa's IAM grants).
PLATFORM_SERVICES_EXPLICIT=false
[[ -n "${PLATFORM_SERVICES:-}" ]] && PLATFORM_SERVICES_EXPLICIT=true
PLATFORM_SERVICES="${PLATFORM_SERVICES:-foundation databridge portico api-gateway}"

# Kubernetes API server exposure, and the NAT gateway count that
# provision_strategy would otherwise dictate on its own. All three get the
# same first-run-only treatment as PROVISION_STRATEGY, for a reason specific
# to each:
#   - CLUSTER_PUBLIC_ACCESS: a customer who has deliberately taken their
#     control plane off the internet must never have it silently put back by
#     a later `tofu apply` (which runs -auto-approve, so nobody sees the
#     plan). phase_eks_cluster additionally refuses to re-enable public
#     access it finds disabled on the live cluster, covering the case where
#     the change was made by hand outside this installer.
#   - CLUSTER_API_ALLOWED_CIDRS: pairs with the above -- disabling public
#     access without this locks every operator out.
#   - SINGLE_NAT_GATEWAY: changing NAT topology replaces the gateway and
#     therefore its Elastic IP, which breaks any downstream allowlist pinned
#     to that egress address.
# Empty CLUSTER_PUBLIC_ACCESS_CIDRS defers to terraform's own 0.0.0.0/0
# default rather than encoding it twice.
CLUSTER_PUBLIC_ACCESS="${CLUSTER_PUBLIC_ACCESS:-true}"
CLUSTER_PUBLIC_ACCESS_CIDRS="${CLUSTER_PUBLIC_ACCESS_CIDRS:-}"
CLUSTER_API_ALLOWED_CIDRS="${CLUSTER_API_ALLOWED_CIDRS:-}"
SINGLE_NAT_GATEWAY="${SINGLE_NAT_GATEWAY:-}"

# How Ascend's recon-agent reaches an AI provider: own-keys (bring-your-own
# OpenAI/Anthropic/xAI key(s)), bedrock (AWS Bedrock via Pod Identity — no
# static keys), or trial-key (a Straiker-hosted temporary virtual key,
# fetched automatically from the artifact broker). Only asked when 'ascend'
# is selected. Unlike CLOUD_PROVIDER/PROVISION_STRATEGY, safe to change on a
# later run via --ai-provider-mode — Terraform will create/destroy the Bedrock
# IAM role accordingly on the next aws-artifacts run.
AI_PROVIDER_MODE="${AI_PROVIDER_MODE:-}"

# Cross-region inference profile prefix baked into Bedrock's Claude model ids
# (e.g. "global.anthropic.claude-sonnet-4-6" vs "us.anthropic.claude-sonnet-4-6")
# - "global" dynamically routes to whichever region has capacity, no pricing
# premium; "regional" pins to the customer's own region's profile instead, at
# the cost of that model needing a real endpoint in that specific profile
# family (not every model has one in every region - see
# iris/common/settings/settings.py's bedrock_inference_profile field, which
# defaults to "global"). This installer's own interactive prompt defaults to
# "regional" instead: onprem customers are more likely to need data
# residency than to need global's cost savings. AWS groups regions into
# profile families broader than a literal region name (us-east-1 and
# us-west-2 are both "us"); this maps BEDROCK_REGION to its containing
# family. Unrecognized regions fall back to "global" rather than guessing a
# family with no real coverage.
bedrock_profile_for_region() {
  case "$1" in
    us-*) echo "us" ;;
    eu-*) echo "eu" ;;
    ap-*) echo "apac" ;;
    *) echo "global" ;;
  esac
}

# Provider credential values, captured interactively right after
# AI_PROVIDER_MODE is chosen. Held in memory only, never persisted to
# ~/.straiker/install.json; phase_ai_provider_secrets writes whichever of
# these are non-empty once the cluster/Secret exist.
AI_OPENAI_KEY=""
AI_ANTHROPIC_KEY=""
AI_XAI_KEY=""
AI_TRIAL_VIRTUAL_KEY=""
# Fetched alongside AI_TRIAL_VIRTUAL_KEY from the same artifact-broker
# response.
AI_TRIAL_BIFROST_BASE_URL=""

# How straiker-edge exposes app/defend/ascend externally: internal (Caddy
# reverse proxy, self-signed certs — current behavior, default), none (no
# edge/ingress installed — bring your own), tailscale (same Caddy, but a
# real cert-manager/Let's Encrypt certificate for the customer's own domain,
# Service exposed onto their own Tailscale tailnet at L3 via the Tailscale
# Kubernetes operator — see TAILSCALE_OAUTH_CLIENT_ID/CUSTOM_ORIGIN_DOMAIN/
# TAILSCALE_CLUSTER_ISSUER_EMAIL below), or alb (one Ingress covering all
# routes via host-based rules, backed by a single internal AWS Application
# Load Balancer through the AWS Load Balancer Controller — for
# no-public-internet customers, e.g. accessed via WorkSpaces Secure
# Browser. Safe to change on a later run, same as AI_PROVIDER_MODE — just
# re-run with --edge-type and re-run the affected phases.
EDGE_TYPE="${EDGE_TYPE:-}"

# Tailscale OAuth client credentials for 'tailscale' edge type — always
# bring-your-own: created by hand in the Tailscale admin console (see
# examples/edge/tailscale.md), scoped to tag:k8s-operator. Held in memory
# only, never persisted to ~/.straiker/install.json (same treatment as the
# AI_* keys above) — this installer never creates or mints Tailscale
# credentials itself.
TAILSCALE_OAUTH_CLIENT_ID=""
TAILSCALE_OAUTH_CLIENT_SECRET=""

# Contact email for the Let's Encrypt ACME account charts/straiker-edge's
# ClusterIssuer registers (see templates/cert-manager.yaml). Not a secret —
# persisted as plain metadata. Only asked/used when EDGE_TYPE=tailscale.
TAILSCALE_CLUSTER_ISSUER_EMAIL="${TAILSCALE_CLUSTER_ISSUER_EMAIL:-}"

# Tailscale's own Helm chart repo — distinct from HELM_REPO_NAME/HELM_REPO_URL
# (Straiker's own chart repo, added fresh in every phase_* function below).
TAILSCALE_HELM_REPO_NAME="tailscale"
TAILSCALE_HELM_REPO_URL="https://pkgs.tailscale.com/helmcharts"
TAILSCALE_OPERATOR_RELEASE="tailscale-operator"
TAILSCALE_OPERATOR_NAMESPACE="tailscale"

# Used when EDGE_TYPE=none, alb, xalb, or tailscale. Not a secret —
# persisted as plain metadata. Keeps straiker-core's/straiker-ascend's
# OIDC-origin/CORS overrides in sync with wherever app/defend/ascend
# actually routes. With EDGE_TYPE=none, blank (default) means "unchanged" —
# the customer sets frontend.origin/etc. overrides manually themselves.
# With alb/xalb/tailscale it's required (also becomes charts/straiker-edge's
# alb.domain/xalb.domain/tailscale.domain) — those modes have no meaning
# without a domain.
CUSTOM_ORIGIN_DOMAIN="${CUSTOM_ORIGIN_DOMAIN:-}"

# Required for EDGE_TYPE=alb/xalb unless the respective Route53 automation
# is enabled (--alb-route53/--xalb-route53) — charts/straiker-edge's
# alb.certificateArn/xalb.certificateArn (see phase_straiker_edge). Not a
# secret — persisted as plain metadata. ACM certificate ARN for the ALB's
# HTTPS listener; the AWS Load Balancer Controller creates no HTTPS
# listener without one. No self-signed fallback for either edge type —
# request a real one via DNS validation, which works even with zero public
# reachability (only a Route53 CNAME is needed to prove domain control).
# The default for both edge types: bring your own ARN, works regardless of
# which AWS account (or DNS provider) actually hosts the domain's zone —
# --alb-route53/--xalb-route53 (below) are opt-in conveniences only for the
# common case where that zone happens to live in this same AWS account.
ALB_CERTIFICATE_ARN="${ALB_CERTIFICATE_ARN:-}"
# Only used when EDGE_TYPE=alb. Provisions a tiny EC2 bastion
# (terraform/aws/edge) reachable via 'aws ssm start-session' port
# forwarding, no public IP/SSH key, so whoever is installing can verify the
# ALB is reachable before DNS/handoff is fully sorted out. Not a
# customer-facing access path. (xalb has no equivalent — it's genuinely
# public, so there's no reachability gap to bridge.)
ALB_PROVISION_BASTION="${ALB_PROVISION_BASTION:-}"
# Only used when EDGE_TYPE=alb. Opt-in, off by default — pass --alb-route53
# to enable. When enabled: auto-issues+validates a real ACM certificate via
# Route53 DNS validation (no --alb-certificate-arn needed), same mechanism
# as XALB_ROUTE53_AUTOMATION below (terraform/aws/edge's route53.tf is
# already generic, gated only on enable_route53_automation — this just
# wires alb into it too). Only works when the domain's Route53 zone is in
# this same AWS account — the default (disabled) is the one that works
# regardless of DNS/account topology, since it just requires an ARN you
# already have. Unlike xalb, doesn't also install ExternalDNS — alb is
# internal-only, so there's no public-facing DNS record for it to manage;
# just point your own internal DNS at the ALB (see show_access_info).
ALB_ROUTE53_AUTOMATION="${ALB_ROUTE53_AUTOMATION:-}"
# Only used when EDGE_TYPE=xalb. Opt-in, off by default — pass --xalb-route53
# to enable. When enabled: auto-issues+validates a real ACM certificate via
# Route53 DNS validation (no --alb-certificate-arn needed) and installs
# ExternalDNS to keep the app hostnames pointed at the ALB automatically.
# Only works when the domain's Route53 zone is in this same AWS account —
# the default (disabled) is the one that works regardless of DNS/account
# topology, since it just requires an ARN you already have.
XALB_ROUTE53_AUTOMATION="${XALB_ROUTE53_AUTOMATION:-}"
# Opt-in via --create-zone (needs --custom-domain and the --xalb-route53/--alb-route53 flag): Terraform (terraform/aws/dns, phase
# dns-zone) creates the public Route53 zone of --custom-domain and the API gateway's ACM certificate with its validation record. The NS
# record in the parent zone stays manual: the phase prints it and waits until DNS shows it. Remembered; never destroyed by teardown.
CREATE_ZONE="${CREATE_ZONE:-}"
# --dns-mode public|private. public (default, and what every existing install is): the console is reached through the public DNS
# of --custom-domain, as before. private: Route 53 PRIVATE hosted zone + internal load balancer, no public endpoint. It implies
# --edge-type alb, a customer-supplied --alb-certificate-arn (a public CA cannot validate a private name), and an internal
# gateway. The zone is one of: created here (--create-zone, attached to the cluster's VPC), an existing one in this account
# (--private-zone-id, associated with the cluster's VPC), or neither (the zone is in another account: the installer prints the
# records and the association commands for its owner). Remembered; first-run-only like the edge type.
DNS_MODE="${DNS_MODE:-}"
PRIVATE_ZONE_ID="${PRIVATE_ZONE_ID:-}"
# --bedrock-vpc-endpoint: for a network with no outbound internet. Creates the bedrock-runtime interface endpoint (private DNS on) in the
# cluster's VPC (terraform/aws/edge/bedrock_endpoint.tf), so Bedrock calls stay inside it. Skipped, with a note, when the VPC already has
# one (the customer's). Off by default. Remembered in the install state. Applies in the edge-infra phase.
BEDROCK_VPC_ENDPOINT="${BEDROCK_VPC_ENDPOINT:-false}"
# --ca-bundle-file FILE: the customer's own CA certificate(s), PEM. With --dns-mode private and the customer's own certificate on the load
# balancer, no pod trusts the certificate's CA by default; a pod that calls the console's own https name would fail with "certificate verify
# failed". The frontend pod is given this CA (charts/straiker-frontend customCa) in addition to the public CAs. Remembered in the install state.
CA_BUNDLE_FILE="${CA_BUNDLE_FILE:-}"
# Optional, only used when EDGE_TYPE=alb — charts/straiker-edge's
# alb.subnets. Comma-separated subnet IDs; blank means rely on the AWS Load
# Balancer Controller's subnet auto-discovery
# (kubernetes.io/role/internal-elb=1 tag on private subnets).
ALB_SUBNETS="${ALB_SUBNETS:-}"
# AWS WAF on the edge ALB (edge types alb/xalb; terraform/aws/edge's waf.tf): always created for those edge types.
# Requests per 5 minutes allowed from one source IP (rate-based rule); 0 turns the rate rule off (the managed rules
# stay). Remembered in install state. Default: terraform/aws/edge's own (10000).
WAF_RATE_LIMIT="${WAF_RATE_LIMIT:-}"
# CIDR allowed to reach the ALB (e.g. the customer's corporate range, or a
# narrower one like the subnets a WorkSpaces Secure Browser portal uses) —
# required whenever EDGE_TYPE=alb, since the AWS Load Balancer Controller
# has no restriction by default (0.0.0.0/0), which "internal" scheme alone
# does not prevent.
INTERNAL_LB_SOURCE_RANGES="${INTERNAL_LB_SOURCE_RANGES:-}"

# ServiceAccount name this installer creates for bifrost — must match the
# bifrost chart's own serviceAccountName value.
BIFROST_SERVICE_ACCOUNT="straiker-bifrost"

TF_PREFIX="s6r-onprem"
TF_PREFIX_EXPLICIT=false
CLUSTER_NAME=""
INSTALL_EKS=false
INSTALL_EKS_EXPLICIT=false
PROVISION_STRATEGY_EXPLICIT=false
# Set by --private-api-endpoint/--api-public-cidrs/--api-allowed-cidrs/
# --single-nat-gateway. Distinguishes "operator asked for the default" from
# "operator said nothing", so the first-run prompt is skipped only when an
# explicit choice was made (same contract as PROVISION_STRATEGY_EXPLICIT).
CLUSTER_ENDPOINT_EXPLICIT=false
SINGLE_NAT_GATEWAY_EXPLICIT=false
# Bring-your-own-VPC (terraform/aws/eks's vpc_id variable) — for customers
# whose IAM/SCP denies ec2:CreateVpc. All three empty (the default) means
# "let this installer create its own VPC," unchanged from today. Foundational
# like CLOUD_PROVIDER/PROVISION_STRATEGY above: first-run-only, see the
# vpc_id_set metadata handling below.
VPC_ID=""
PRIVATE_SUBNET_IDS=""
PUBLIC_SUBNET_IDS=""
# Address range of the NEW VPC the installer creates (terraform/aws/eks vpc_cidr, default 10.0.0.0/16). Remembered; not with
# --vpc-id (your own VPC keeps its range); fixed once the cluster exists.
VPC_CIDR=""
INSTALL_TOFU=false
# --airgapped (ENG-563): install with NO internet egress, from the release in --release-dir alone. Remembered, fixed for the life of
# the install. See the "Air-gapped mode" section (airgap_*) for everything it changes.
AIRGAPPED=false # only --airgapped (or the remembered install) turns it on, never an exported variable
# --vpc-endpoints create|existing: who provides the AWS service endpoints of a private-only VPC. Air-gapped installs default to
# create (a new VPC) or existing (--vpc-id: the customer's VPC already has them; the installer checks).
VPC_ENDPOINTS=""
VPC_ENDPOINTS_EXPLICIT=false
VPC_ENDPOINT_EXTRA="" # --vpc-endpoint-extra: more services to give an endpoint (comma list, e.g. email-smtp for Keycloak mail through SES)
AUTO_YES=false
PLAN_ONLY=false
STATUS_ONLY=false
FORCE_RERUN=false
# One-off action, not part of the normal phase pipeline — see
# update_alb_certificate()'s own comment.
UPDATE_ALB_CERTIFICATE=false
# --check-dns: print the DNS records still to add and test, from a pod, that the console names resolve (--dns-mode private installs).
CHECK_DNS=false
ALB_CERT_FILE="${ALB_CERT_FILE:-}"
ALB_KEY_FILE="${ALB_KEY_FILE:-}"
ALB_CHAIN_FILE="${ALB_CHAIN_FILE:-}"

SELECT_PHASE=""
START_PHASE=""
CHART_VERSION=""
HELM_TIMEOUT="20m"
# Straiker-issued per-customer identity for the artifact broker: name
# becomes the X-Customer-Email header (<name>@straiker.ai), key is the
# bearer token. Unlike every other credential in this script, these ARE
# persisted to ~/.straiker/install.json, since there's no way to re-derive
# them locally on a later run.
STRAIKER_CUSTOMER_NAME=""
STRAIKER_CUSTOMER_KEY=""
# Comma-separated canonical product names (ascend, defend), resolved/
# persisted by capture_install_config.
PRODUCTS_OPT=""

declare -a VALUES_FILES=()
# edge-infra and alb-controller run before the application charts: foundation's internal NLB (--saas-auth) and the bridge receiver's load
# balancer are made by the AWS Load Balancer Controller, and the release's --wait would time out (or the phase block) without it.
declare -a ALL_PHASES=("eks-tfbe" "dns-zone" "eks-cluster" "aws-artifacts" "karpenter" "k8s-preflight" "gateway-cert" "aws-data" "external-secrets" "artifacts-sync" "edge-infra" "alb-controller" "straiker-system" "shared-secrets" "clickhouse" "data-bootstrap" "ch-sync" "platform-services" "ingest" "verify-data-layer" "ai-provider-secrets" "identity" "straiker-core" "straiker-inference" "straiker-argus-v3" "straiker-ascend" "tailscale-operator" "cert-manager" "external-dns" "cognito-triggers" "straiker-edge" "observability")
declare -a RUN_PHASES=()

CURRENT_PHASE=""
INSTALL_BLOCKED=false
BLOCK_MESSAGE=""

usage() {
  cat <<'EOF'
Usage:
  install-straiker.sh [options]

Options:
  --plan                          Show installer phases and exit.
  --status                        Show a per-phase summary (which is done/next/blocked) and exit.
                                   For the full raw state, read ~/.straiker/install.json directly.
  --update-alb-certificate         One-off action, not part of the normal install: re-imports
                                   a certificate into the ACM ARN edge type 'alb'/'xalb' is
                                   already using (same ARN — no Helm upgrade or re-install
                                   needed, the ALB picks it up automatically) and exits.
                                   Requires --alb-cert-file/--alb-key-file (and optionally
                                   --alb-chain-file). Useful for rotating an imported
                                   certificate that doesn't auto-renew (ACM-issued
                                   DNS-validated certificates, e.g. xalb's default, renew
                                   themselves and don't need this).
  --alb-cert-file <path>          Required with --update-alb-certificate. PEM certificate file.
  --alb-key-file <path>           Required with --update-alb-certificate. PEM private key file.
  --alb-chain-file <path>         Optional with --update-alb-certificate. PEM certificate chain file.
  --phase <name>[,<name>...]       Run only the given phase(s), in the listed order.
  --from-phase <name>             Run from phase through the end.
  --rerun-phase                   Re-run selected phases even if already marked done.
  --data-layer                    Accepted and does nothing: on AWS the data tier (Aurora PostgreSQL, ElastiCache
                                   Serverless Redis, MSK Serverless, EFS, KMS, Secrets Manager) is always provisioned, in phase
                                   'aws-data', sized by --provision-strategy; GKE has none. Needs an existing EKS cluster
                                   (ours or --cluster-name).
  --install-eks                   Also provision an EKS cluster via Terraform (the AWS
                                   bootstrap phase runs regardless of this flag).
  --install-tofu                  Download and install OpenTofu ${TOFU_VERSION} to
                                   ~/.local/bin/tofu before running any phase that needs
                                   it. No sudo required. Idempotent — skipped if the
                                   correct version is already installed.
  --yes                           Skip the interactive resource-creation acknowledgement
                                   (for non-interactive/automated use).
  --cloud-provider <aws|gke>      Which cloud this install targets (default: aws). Determines
                                   which terraform/<provider>/ modules and cloud CLI (aws vs
                                   gcloud) every phase below actually calls. First-run-only:
                                   once set, this is permanent for the install recorded in
                                   ~/.straiker/install.json — later invocations ignore this flag
                                   and always use the stored value. To actually switch providers,
                                   delete that state file and start a fresh install.
  --provision-strategy <min|ha|max>
                                   How much infrastructure to provision when --install-eks is
                                   used (default: min). min = single-AZ/zone, cheapest, PoC only
                                   (an AZ/zone outage takes the whole service down). ha = multi-
                                   AZ/zone. max = extra headroom for maximum resilience. Same
                                   first-run-only treatment as --cloud-provider: permanent once
                                   set, ignored on later invocations. Irrelevant for bring-your-
                                   own-cluster installs.
  --private-api-endpoint          Disable public internet access to the Kubernetes API server
                                   (default: public access enabled, as today). AWS resolves the
                                   cluster endpoint through public DNS to its private VPC address,
                                   so kubectl keeps working from any network that ROUTES to the
                                   VPC (Transit Gateway / Direct Connect / VPN) — no bastion and
                                   no CloudShell VPC environment needed. Requires
                                   --api-allowed-cidrs, otherwise nothing can reach the API at
                                   all. First-run-only, like --provision-strategy: once set it is
                                   permanent for this install and later invocations cannot flip
                                   it back. This installer also refuses to re-enable public access
                                   on a live cluster where it was disabled by hand.
  --api-public-cidrs <cidrs>      Comma-separated CIDRs allowed to reach the PUBLIC API endpoint
                                   (default: 0.0.0.0/0). Narrowing this to your corporate egress
                                   range is the lighter-touch alternative to
                                   --private-api-endpoint — it needs no VPC routing. Ignored when
                                   --private-api-endpoint is set. First-run-only.
  --api-allowed-cidrs <cidrs>     Comma-separated CIDRs allowed to reach the PRIVATE API endpoint
                                   on 443, added to the EKS-managed cluster security group. Set
                                   this to the on-prem/corporate ranges that reach the VPC over
                                   Transit Gateway/Direct Connect/VPN. Required in practice
                                   whenever --private-api-endpoint is used. First-run-only.
  --single-nat-gateway            Create ONE NAT gateway even under --provision-strategy ha/max
                                   (which otherwise create one per AZ, i.e. 3 Elastic IPs). Use
                                   when a downstream firewall or vendor allowlist needs a single
                                   stable egress IP to pin. Trade-off: that NAT becomes an
                                   AZ-level single point of failure for outbound traffic, and
                                   egress from the other AZs crosses AZ boundaries (inter-AZ data
                                   transfer charges). No effect with --vpc-id (this installer
                                   creates no NAT gateway in bring-your-own-VPC mode).
                                   First-run-only: changing NAT topology later replaces the
                                   gateway and its Elastic IP, breaking any pinned allowlist.
  --vpc-id <vpc-id>               Attach EKS to an existing VPC instead of creating one (e.g.
                                   when an AWS Organizations SCP denies ec2:CreateVpc). Requires
                                   --private-subnet-ids and --public-subnet-ids together. Needs
                                   ec2:DescribeVpcs/DescribeSubnets/CreateTags/DeleteTags on the
                                   supplied VPC (not ec2:CreateVpc) — this installer tags your
                                   subnets kubernetes.io/role/*-elb and karpenter.sh/discovery,
                                   which Karpenter/the AWS Load Balancer Controller need, but
                                   does NOT create a NAT gateway: your private subnets must
                                   already have outbound internet routing. Only used with
                                   --install-eks; irrelevant for bring-your-own-cluster installs.
                                   Same first-run-only treatment as --cloud-provider.
  --private-subnet-ids <ids>      Comma-separated private subnet IDs (>=2, spanning >=2 AZs).
                                   Required with --vpc-id. Order matters under
                                   --provision-strategy min: only the first subnet's AZ is used
                                   for the system node group and Karpenter-launched nodes.
  --public-subnet-ids <ids>       Comma-separated public subnet IDs, tagged for the AWS Load
                                   Balancer Controller. Required with --vpc-id.
  --vpc-cidr <cidr>               Address range of the NEW VPC this installer creates, when the default
                                   10.0.0.0/16 overlaps your network (VPN, peering, Direct Connect). A private IPv4 /16
                                   (recommended) or /17, e.g. 10.50.0.0/16. Remembered; first-run-only: it cannot change
                                   once the cluster exists. Not with --vpc-id (your own VPC keeps its range).
  --aws-region <region>           AWS region (falls back to AWS_REGION/AWS_DEFAULT_REGION env,
                                   then the AWS CLI's configured region). Only used when
                                   --cloud-provider aws (the default).
  --aws-profile <name>            AWS CLI/SSO profile for every aws/tofu command this installer
                                   runs (falls back to the AWS_PROFILE env var). Needed whenever
                                   your credentials live under a non-default profile — otherwise
                                   `aws sso login --profile X` alone won't reach these commands.
  --gcp-region <region>           GCP region. Only used when --cloud-provider gke.
  --gcp-project <project-id>      GCP project ID (falls back to the GOOGLE_CLOUD_PROJECT env var).
                                   Only used when --cloud-provider gke. gcloud credentials
                                   themselves come from your existing `gcloud auth login` session
                                   — there's no gcloud equivalent of --aws-profile to pass here.
  --tf-prefix <prefix>            Prefix for the Terraform state bucket and for the account-wide IAM roles the install creates
                                   (alb-controller, external-dns, hauler, models-reader, ...), default: s6r-onprem. A second
                                   install in the SAME AWS account needs its own prefix, or those role names collide.
  --cluster-name <name>           EKS cluster name (default: s6r-onprem with --install-eks;
                                   otherwise auto-detected from the current kubectl context).
  --namespace <name>              Kubernetes namespace for every Straiker chart (straiker-system,
                                   straiker-artifact, straiker-core, ...). Default: straiker.
                                   If omitted, you'll be prompted interactively.
  --repo-name <name>              Helm repo name (default: straiker).
  --repo-url <url>                Helm repo URL (default: public dist repo).
  --chart-version <version>       Optional straiker-system chart version.
  --values <file>                 Values file for the straiker-system release (repeatable).
  --straiker-customer-name <name>  Your Straiker-assigned customer name (contact your rep if
                                   you don't have one). Required — if omitted, you'll be
                                   prompted interactively.
  --straiker-customer-key <key>   Your Straiker-assigned customer API key. Required — if
                                   omitted, you'll be prompted interactively.
  --products <list>               Comma-separated products to provision infra for: ascend,
                                   defend. Required — at least one. Determines which Karpenter
                                   NodePools straiker-system enables. Shared system services
                                   (OpenSearch/Postgres/Redis) install either way. If omitted,
                                   you'll be prompted interactively.
  --ai-provider-mode <own-keys|bedrock|trial-key>
                                   Only asked/used when 'ascend' is in --products. How Ascend's
                                   recon-agent reaches an AI provider: own-keys (bring your own
                                   OpenAI/Anthropic/xAI key(s)), bedrock (AWS Bedrock via EKS Pod
                                   Identity — installer creates the IAM role; AWS still requires
                                   model entitlement for the selected Bedrock models), or trial-key
                                   (a Straiker-hosted temporary virtual key, up to 30 days,
                                   PoC/trial use only, fetched automatically — no separate key to
                                   hold). Unlike --cloud-provider/--provision-strategy, safe to
                                   change on a later run — just pass this flag again and re-run
                                   --phase aws-artifacts,ai-provider-secrets,straiker-core
                                   --rerun-phase. If omitted, you'll be prompted interactively
                                   the first time 'ascend' is selected.
  --edge-type <internal|none|tailscale|alb|xalb>
                                   How straiker-edge exposes app/defend/ascend externally
                                   (default on EKS: xalb = an internet-facing AWS Application
                                   Load Balancer with an ACM certificate and AWS WAF, which
                                   also carries the api-gateway (--gateway-domain, default
                                   api.<--custom-domain>); default elsewhere: none). internal = Caddy reverse proxy with
                                   self-signed certs. none = install nothing; bring your own
                                   ingress/LoadBalancer (default on GKE). tailscale = same
                                   Caddy as internal, but with a real cert-manager/Let's
                                   Encrypt certificate for your own domain (see
                                   --custom-domain/--tailscale-cluster-issuer-email) and its
                                   Service exposed onto your own Tailscale tailnet at L3 via
                                   the Tailscale Kubernetes operator — bring your own OAuth
                                   client, created by hand in the Tailscale admin console
                                   first (see examples/edge/tailscale.md). alb = one Ingress
                                   covering all routes via host-based rules, backed by a
                                   single internal AWS Application Load Balancer — for
                                   customers with no public internet access (e.g. accessed via
                                   WorkSpaces Secure Browser). The AWS Load Balancer
                                   Controller itself is installed automatically (phase
                                   'alb-controller', IAM via terraform/aws/edge) unless an
                                   'alb' IngressClass already exists. See
                                   --custom-domain/--alb-certificate-arn/
                                   --internal-lb-source-ranges/--alb-subnets.
                                   Unlike --cloud-provider/--provision-strategy, safe to
                                   change on a later run — just pass this flag again and
                                   re-run --phase tailscale-operator,cert-manager,straiker-edge
                                   --rerun-phase. If omitted, you'll be prompted interactively
                                   the first time (before every other question).
  --tailscale-oauth-client-id <id>
  --tailscale-oauth-client-secret <secret>
                                   Required with --edge-type tailscale. The OAuth client you
                                   created by hand in the Tailscale admin console (Settings →
                                   OAuth clients), scoped to tag:k8s-operator — see
                                   examples/edge/tailscale.md. This installer never creates or
                                   mints Tailscale credentials itself. If omitted, you'll be
                                   prompted interactively.
  --tailscale-cluster-issuer-email <email>
                                   Required with --edge-type tailscale. Contact email for the
                                   Let's Encrypt ACME account charts/straiker-edge's
                                   ClusterIssuer registers. Not a secret.
  --admin-email <address>          With --data-layer: the first admin. Login is Amazon Cognito (user pool from
                                   phase 'aws-data'); the installer creates this user with a password kept in
                                   Secrets Manager. Remembered in install state; required by phase 'straiker-core'.
  --reset-admin-password           Set the first admin's Cognito password again from Secrets Manager (recovery).
  --rotate-admin-password          Generate a new password for the first admin (kept in Secrets Manager) and set it.
  --bridge-exposure <private|public>  With --pathfinder: who can reach the Skywalker bridge receiver. private (default): internal NLB,
                                   VPC only. public: internet-facing NLB (set --bridge-allowed-cidrs). Remembered in install state.
  --bridge-domain <name>           The bridge receiver's host name, such as sink.customer.com (default sink.<--custom-domain>). The installer
                                   points it at the load balancer (Route53 zone in this account) or prints the record to add.
  --bridge-cert-arn <arn>          Your ACM certificate (in the cluster's region) for that name. Without it the installer issues one for
                                   --bridge-domain (DNS validation; the record goes to the Route53 zone or is printed). The NLB terminates TLS.
  --bridge-allowed-cidrs <a,b>     With --bridge-exposure public: source ranges the receiver accepts (comma-separated). Empty = any
                                   address (a warning is logged).
  --pathfinder                     With --data-layer: also create the AWS backends of the pathfinder suite as SaaS runs
                                   them (SQS work and ingest queues, Kinesis turns / turns-flagged / detection-events
                                   streams, kb-artifacts / skywalker / cosmos buckets) and Pod Identity roles for pathfinder,
                                   3rd-party ingest-api and agent-scanner. Remembered in install state.
  --surveyor                       With --data-layer: also create surveyor's blob bucket, a "prism" Aurora database and Pod
                                   Identity roles (prism, job-watcher, scanner jobs), and install surveyor (MCP server, model and
                                   skill scans) with platform-services. Remembered in install state.
  --defend-engine v3               Accepted and ignored (Argus v1 was removed; Argus v3 is the only detection engine and runs on
                                   the AWS data tier). v1 is refused.
  --inference-profile <production|test>
                                   production (default): one model server per GPU, never shared or quantized, on the GPU
                                   tier each model is validated for. test: opt-in for small clusters; may time-slice GPUs
                                   that already exist and quantize thanos. NEVER use test for a customer. Remembered.
  --gpu-fleet <p4d|per-model>      p4d (default; customer installs): every model server packed onto nodes of one
                                   EC2 type (p4d.24xlarge, 8x A100 40 GB, unless --gpu-instance-type overrides it),
                                   one server per GPU; the full fleet is however many nodes that takes (2 for
                                   p4d.24xlarge) and the pool grows to --gpu-max-nodes. Needs the matching EC2 quota
                                   (P-instance for p4d/p4de/p5; G-and-VT for g5/g6/g6e). per-model: one g4dn/g5/g6/g6e
                                   node per server, each model's validated tier (Straiker test installs). An existing
                                   install keeps what it runs. Remembered.
  --gpu-instance-type <type[,type]> p4d fleet only: the EC2 type to pack the fleet onto instead of p4d.24xlarge. Several types with the
                                   same GPU count may be listed, largest first (g6e.4xlarge,g6e.2xlarge,g6e.xlarge): capacity is per
                                   type, so Karpenter uses whichever has it. (e.g.
                                   g6e.12xlarge, 4x L40S — a stand-in while A100 capacity is being arranged; same
                                   packed shape, checked against the quota that type actually falls under). Remembered.
  --gpu-max-nodes <n>              p4d fleet: most GPU nodes the pool may grow to (default 4). Remembered.
  --gpu-capacity-reservation <ids> EC2 Capacity Reservation / Capacity Block id(s) (cr-..., comma-separated) the GPU
                                   nodes launch into first. Remembered.
  --availability-zones <a,b[,c]>   The Availability Zones the cluster uses, in order (e.g. us-west-2c,us-west-2a): 2 or 3.
                                   The first is the primary (--provision-strategy min runs every node there). Default: the
                                   region's first 2 (3 with --provision-strategy max); with --gpu-capacity-reservation, the
                                   reservation's AZ is put first. Fixed once the cluster exists. Not with --vpc-id.
  --inference-mode <vllm|bedrock>  vllm (default): run the model fleet on GPU nodes in this cluster. bedrock: no GPU
                                   fleet (Argus v3's vision/wanda/Kev controls and Ascend's thanos are then unavailable;
                                   use --ai-provider-mode bedrock for Ascend). Remembered.
  --enable-models <a,b,c>          Also run these optional Defend models: antman, hawkeye, hulk, quicksilver, thor (off by default).
                                   Remembered; "none" clears it. The model files must be in the release (they are).
  --disable-models <a,b,c>         Do not run these models, for example kev-agentic,kev-non-agentic. Remembered; "none" clears.
  --inference-models <a,b,c>       TESTING ONLY. Deploy only these models (of vision, wanda, kev-agentic, kev-non-agentic, thanos
                                   that the selected products use), for a run where GPU quota covers part of the fleet. Not
                                   remembered: pass it only with --phase straiker-inference, never for a customer install.
  --gateway-exposure <mode>        Who can reach the platform api-gateway (the API behind the console and SDK calls):
                                   public (default): internet-facing load balancer, TLS required (--gateway-cert-arn),
                                   best limited with --gateway-allowed-cidrs. internal: internal load balancer, VPC /
                                   private network only (choose it explicitly). none: in-cluster only (ClusterIP).
                                   Remembered. Without --gateway-cert-arn the default stops and asks for a certificate
                                   or --gateway-exposure internal: API keys never cross the internet in clear text.
  --gateway-domain <fqdn>          The gateway's hostname, e.g. api.customer.com (the default internet-facing gateway needs this or
                                   --gateway-cert-arn). The installer requests the ACM certificate (DNS validation) and, when a public
                                   Route53 zone for the domain is in this account, adds the validation record, waits for the
                                   certificate and points the name at the load balancer: no manual step. DNS elsewhere: it prints the
                                   validation record to add (early, while the rest installs) and the final record for the name.
  --gateway-zone-id <id>           Route53 hosted zone to use for --gateway-domain (default: found by the domain's name).
  --gateway-cert-arn <arn>         Your own ACM certificate for the gateway's TLS listener (same region); used as is, no issuing.
  --gateway-allowed-cidrs <list>   Comma-separated source CIDRs allowed to reach a public gateway (default: any).
  --sso-type <type>                With --data-layer: the customer's identity provider for "Sign in with SSO",
                                   federated into the Cognito pool (one per install; all need --sso-domains):
                                     google | facebook | amazon | apple   built-in providers
                                     saml | oidc                          any other provider (needs --sso-name)
                                   Values per type (secrets from the environment, or a hidden prompt on a terminal):
                                     google/facebook/amazon  --sso-client-id <id>, env SSO_CLIENT_SECRET
                                     apple   --sso-client-id <Services ID> --sso-apple-team-id <id>
                                             --sso-apple-key-id <id> --sso-apple-private-key-file <p8 file>
                                     saml    --sso-saml-metadata-url <https url> or --sso-saml-metadata-file <xml>
                                     oidc    --sso-oidc-issuer <https url> --sso-client-id <id>, env SSO_CLIENT_SECRET
                                   Remembered in install state; re-run phases aws-data and straiker-core to apply.
                                   A hand-over sheet for the customer's IT is written to ~/.straiker/.
  --sso-name <name>                saml/oidc only: the provider's name in Cognito (3-32 letters, digits, hyphens).
  --sso-domains <a.com,b.com>      Email domains allowed to sign in through SSO (new users are created as viewers).
  --sso-email-claim <claim>        The provider's claim/attribute carrying the user's email, when not the standard one
                                   (e.g. Entra OIDC without an email claim: preferred_username).
  --allow-sso-change               Allow replacing a different SSO provider already set up (users signed in through
                                   the old one are orphaned).
  --identity cognito|keycloak      The console's sign-in. cognito (default): Amazon Cognito, AWS only, its sign-in and SSO
                                   need the internet. keycloak: Keycloak inside the install at <console>/auth (phase identity),
                                   database on the install's Postgres, no internet needed: local users (password policy,
                                   lockout, first-login password, reset by email, TOTP) plus the --sso-* provider and/or
                                   LDAP. With keycloak, --sso-type also takes microsoft (--sso-tenant-id <Entra tenant>) and
                                   github; amazon and apple are Cognito-only. Okta, Entra ID, PingOne, ADFS: saml or oidc.
                                   For no internet at all use saml (upload the metadata with --sso-saml-metadata-file; only
                                   the users' browsers talk to the provider) or LDAP. Decided on the first run; remembered.
  --smtp-host <host>               --identity keycloak: mail relay for invitations and password resets (the customer's
  --smtp-port <port>               relay, or SES SMTP on AWS). Port default 587 (465 with --smtp-tls ssl). --smtp-from is
  --smtp-from <address>            the sender address. --smtp-tls starttls (default) | ssl | none. Credentials from env
  --smtp-tls starttls|ssl|none     SMTP_USERNAME / SMTP_PASSWORD (kept in Secrets Manager). Without SMTP there are no
                                   emails: admins hand out temporary passwords and "Forgot password?" is hidden.
  --mfa off|optional|required      --identity keycloak: TOTP for local users. optional (default): users may enrol;
                                   required: every new user enrols at first sign-in, SSO and LDAP users included
                                   (use optional when the customer's identity provider already enforces MFA).
  --password-policy <policy>       --identity keycloak: Keycloak password policy (default: length(12) and upperCase(1) and
                                   lowerCase(1) and digits(1) and specialChars(1) and notUsername and notEmail and
                                   passwordHistory(5)).
  --ldap-url <ldaps://host:636>    --identity keycloak: LDAP / Active Directory users sign in with their directory password
  --ldap-bind-dn <dn>              (read-only; imported on first sign-in). Bind password from env LDAP_BIND_PASSWORD.
  --ldap-users-dn <dn>             --ldap-vendor ad (default) | other; --ldap-user-filter <(memberOf=...)> narrows who may
  --ldap-vendor ad|other           sign in; --ldap-start-tls for ldap:// with StartTLS. Trusts --ca-bundle-file.
  --ldap-user-filter <filter>
  --ldap-start-tls
  --release-dir <dir>              A release downloaded from Distr (scripts/straiker-release.sh pull). The artifacts-sync phase pushes
                                   its images to this install's ECR and its models to the models bucket from this machine, instead of
                                   the in-cluster copy from Straiker's registry. Needs oras and aws on this machine.
  --airgapped                      Install with NO internet egress, from --release-dir alone (one command, nothing else to download):
                                   OpenTofu runs from the release's provider mirror and module cache; every chart and image comes
                                   from the release/your ECR; the VPC is private-only (no NAT/IGW) with VPC endpoints for the AWS
                                   services; the EKS API endpoint is private; sign-in is Keycloak (--identity keycloak, implied);
                                   AI is Bedrock; the Straiker customer key is not needed. The machine running this installer must
                                   reach the VPC (same VPC, peering, VPN or Direct Connect) and the AWS APIs (PrivateLink or proxy).
                                   Needs --release-dir; AWS only; not with --edge-type tailscale or --ai-provider-mode trial-key/own-keys.
                                   Remembered; fixed once the install starts.
  --vpc-endpoint-extra <svc,...>   With --airgapped and endpoints created by this installer: more services to give an interface endpoint (the
                                   part after com.amazonaws.<region>., e.g. email-smtp for Keycloak mail through SES). Remembered.
  --vpc-endpoints create|existing|none
                                   With --airgapped: create = this installer creates the AWS service endpoints (default with a new VPC);
                                   existing = your VPC already has them (default with --vpc-id): the installer checks, and stops with
                                   the missing list; none = your network provides them centrally (shared endpoints and private DNS
                                   zones associated with this VPC): nothing is checked or created, you own name resolution.
  --charts-from-ecr                Package the charts in charts/, push them to the install's ECR ("<prefix>/charts/<name>", OCI) and
                                   deploy every release from there (the reference layout; Argo-compatible). Needs the aws-artifacts phase
                                   (it creates the repos). Remembered; if a chart cannot be packaged or pulled, that chart is
                                   used straight from charts/ with a warning.
  --otel                           Opt-in OpenTelemetry: installs a collector (chart straiker-otel, namespace observability) that sends traces to AWS
                                   X-Ray and metrics to CloudWatch (namespace Straiker/<cluster>), plus the otel-secret the services read.
                                   Run with the observability phase; then re-run platform-services and straiker-argus-v3 so the pods pick it up.
  --aurora-layout single|split     Aurora clusters. split = a second Serverless v2 cluster (<cluster>-aurora-ascend) holding the iris
                                   (Ascend) and bifrost databases, as in the reference (default on a FRESH install). single = one shared
                                   cluster (what an existing install keeps). Decided once and remembered. Forcing split on an existing
                                   install creates an EMPTY iris database on the new cluster: Ascend's history on the old one is not moved
                                   (dump/restore it first: runbook 6f).
  --no-iris-grader-mint            Do not create the iris-grader agent and key. By default phase straiker-ascend (on AWS) creates them
                                   through the registry's onboarding API from inside the cluster, checks Argus v3 accepts the key, and
                                   stores it as ARGUS_V3_API_KEY, so Ascend's workers grade through v3. Idempotent: a re-run reuses the agent.
  --encrypt-node-volumes           Encrypt the node root volumes (system node group and every Karpenter node) with a customer-managed KMS key
                                   (alias <cluster>-ebs) instead of the AWS-managed default. FRESH installs only: on a running cluster it would
                                   replace every node, so the flag is then ignored (ENCRYPT_NODE_VOLUMES_FORCE=true overrides). Creates the Auto
                                   Scaling service-linked role when the account has none. Decided once and remembered.
  --saas-auth                      With --data-layer: sign-in as in SaaS. Cognito Lambda triggers (pre-authentication, pre-sign-up, pre-token-generation
                                   and the three CUSTOM_AUTH triggers) on the pool, foundation behind an internal NLB for them, and the api-gateway on
                                   Cognito (user tokens from the pool, PAT exchange through CUSTOM_AUTH). Needs --cognito-lambda-zip. Remembered.
                                   Phases: aws-data (security groups, secret containers), platform-services (NLB, gateway), cognito-triggers (zip upload,
                                   secrets, triggers). The console's own session stays accepted by the gateway next to Cognito tokens.
  --no-saas-auth                   Back out of --saas-auth: the next phase aws-data removes the Cognito triggers; the next platform-services puts the
                                   gateway back on its own tokens. Keeps the security groups, secret containers and the uploaded zip.
  --saas-auth-skip-admin-check     Phase cognito-triggers: enable the triggers even if the first admin is not an active user in foundation (it then
                                   cannot sign in with email and password).
  --cognito-lambda-zip <path>      foundation's environment-api lambda.zip (scripts/build-cognito-lambda-zip.sh builds it). Uploaded to the install's
                                   state bucket; only read with --saas-auth. Optional in a release bundle: lambda/cognito-lambda.zip is used.
  --ascend-adjustment-worker       Run Ascend's adjustment worker (applies finding disputes to reports; always one replica). Needs an iris image
                                   that contains run_adjustment_worker.py (onprem-v2026.11.18 or newer). Remembered; off by default.
  --bifrost-postgres               Bifrost keeps its configuration and request logs in its Postgres database (needed to share state
                                   between its replicas). Off by default; remembered.
  --kms-layout single|split        Encryption keys. split = own customer-managed keys for EFS (models), Secrets Manager and EBS
                                   volumes, plus the transcripts/logs keys (default on a FRESH install). single = the one shared data
                                   key (what an existing install keeps: changing it would replace the EFS model cache and re-key
                                   every secret). Decided once and remembered; a later flag is ignored.
  --vpc-flow-logs                  Opt-in audit: record the cluster VPC's accepted/rejected connections in CloudWatch Logs
                                   (/aws/vpc/<cluster>/flow-logs, 90-day retention; billed per GB). Applied by phase observability.
                                   Remembered. --flow-logs-traffic ALL|ACCEPT|REJECT (default ALL; REJECT is far cheaper).
  --cloudtrail                     Opt-in audit: a CloudTrail trail (<cluster>-trail, management events, log-file validation) into its own
                                   private, encrypted S3 bucket <cluster>-<account>-cloudtrail (365-day expiry). Skip it when the account or
                                   AWS Organization already has a trail: a second trail is billed. --cloudtrail-multi-region records every
                                   region. Remembered. Empty the bucket before an --destroy-eks teardown (audit logs are kept).
  --gpu-zone-spread <strict|soft>  --provision-strategy ha|max: strict (default) puts the 2 replicas of each model in different zones, so each zone
                                   needs GPU capacity; soft lets them share a zone when one has none (test environments). Remembered.
  --no-gpu-zone-fallback           Do not let Karpenter use the cluster's other private zones when AWS has no GPU capacity in the first one
                                   (default: after 5 minutes of capacity failures their private subnets are tagged karpenter.sh/discovery).
  --skip-capacity-probe            Skip the pre-build GPU zone probe (a brief real launch of the fleet's GPU instances in a temporary
                                   VPC, one zone at a time, to start the cluster in a zone that has capacity). Needs
                                   ec2:RunInstances/TerminateInstances. It never blocks: with no capacity anywhere the install
                                   continues and waits for GPU nodes (up to 6 hours, any type listed in --gpu-instance-type).
  --skip-sso-preflight             Skip the reachability / certificate checks of the SAML metadata or OIDC issuer
                                   (use when this machine cannot reach a provider that AWS can).
  --ses-domain <domain>            With --data-layer: sending domain in Amazon SES. Cognito invitations / password
                                   resets come from no-reply@<domain>, connect from notifications@<domain> (not with
                                   --dns-mode private: connect sends no email there). DNS
                                   records are created in a Route53 zone of this account (found automatically,
                                   or created for the domain: delegate its NS records from the parent zone).
                                   New SES accounts are in the sandbox until AWS grants production access.
  --ses-route53-zone-id <id>       Use this hosted zone for the SES DNS records instead of detecting one.
  --ses-identity-arn <arn>         With --data-layer: use the customer's own, already verified SES identity instead of
                                   creating one (excludes --ses-domain; needs --ses-from). Nothing is created for it.
                                   An identity in another account needs a sending authorization policy that allows
                                   this account's Cognito and connect to use it.
  --ses-from <address>             The From address on that identity (Cognito mail; connect uses it too).
  --ses-configuration-set <name>   Optional SES configuration set (this account and region) for Cognito's mail.
  --connect-oauth-redirect-url <url>
                                   Optional. Slack/Teams OAuth for connect: the public https base URL the provider sends the
                                   browser back to (for example https://api.<domain>). Set with --connect-oauth-state-secret-file.
  --connect-oauth-return-url <url> Optional. Where connect sends the user after linking (for example
                                   https://straiker.<domain>/settings/connectors).
  --connect-oauth-state-secret-file <file>
                                   Optional. File holding the key (at least 32 characters, for example `openssl rand -hex 32`) that
                                   signs the OAuth state. Stored in Secrets Manager <cluster>/platform/connect-oauth.
  --connect-oauth-use-existing-secret
                                   Optional, instead of the file: you created that Secrets Manager entry yourself (same account and
                                   region), as JSON {"CONNECT_OAUTH_STATE_SECRET":"<32+ characters>"}. The installer checks it and
                                   writes nothing. Excludes --connect-oauth-state-secret-file.
                                   connect's OAuth is on when a state secret is given (either way). The two URLs then default to
                                   https://api.<domain> (or --gateway-domain) and https://straiker.<domain>/settings/connectors;
                                   pass them only to override. With no secret flag, it stays off. The Slack/Teams app credentials
                                   are separate; the installer prints the redirect URIs to register. On an existing install add
                                   --rerun-phase data-bootstrap --rerun-phase platform-services to apply it.
  --custom-domain <domain>         Used when --edge-type none, alb, or tailscale is selected.
                                   Sets straiker-core's/straiker-ascend's
                                   OIDC-redirect-URI/CORS overrides to
                                   straiker.<domain>/straiker-ascend.<domain> — needed
                                   whenever you already know the domain your own (or the
                                   installed alb/Caddy) ingress/LoadBalancer will route
                                   through, or Dex's login will loop. With --edge-type none,
                                   leave unset (and answer blank at the prompt) to set these
                                   overrides yourself later via --values instead. With
                                   --edge-type alb/tailscale it's required — those modes have
                                   no meaning without a domain (for tailscale, it's also the
                                   domain the Let's Encrypt certificate covers).
  --alb-certificate-arn <arn>      Required with --edge-type alb unless --alb-route53 is also
                                   passed, and with --edge-type xalb unless --xalb-route53 is
                                   also passed. No self-signed fallback for either edge type —
                                   ACM certificate ARN for the Ingress's HTTPS listener, without
                                   which the AWS Load Balancer Controller creates no HTTPS
                                   listener at all. Request it via DNS validation; that works
                                   even with zero public reachability, only a Route53 CNAME is
                                   needed to prove domain control, and works regardless of
                                   which AWS account (or DNS provider) hosts the domain's zone.
  --alb-provision-bastion         Only used with --edge-type alb. Provisions a tiny EC2
                                   bastion (no public IP, no SSH key — reachable via 'aws ssm
                                   start-session' port-forwarding) so you can verify the ALB is
                                   reachable before DNS/handoff is fully sorted out.
  --alb-route53                   Only used with --edge-type alb. Opt-in convenience for the
                                   common case where the domain's Route53 zone is in this same
                                   AWS account: auto-issues+DNS-validates a real ACM
                                   certificate (--alb-certificate-arn no longer needed). Unlike
                                   --xalb-route53 below, doesn't install ExternalDNS — alb is
                                   internal-only, so there's no public DNS record to manage;
                                   point your own internal DNS at the ALB (see the access info
                                   printed at the end of the install). Leave unset if the zone
                                   lives elsewhere — bring your own --alb-certificate-arn
                                   instead.
  --create-zone                   With --custom-domain and --xalb-route53/--alb-route53: create the domain's public Route53
                                   zone (and the API gateway's ACM certificate) with Terraform, phase dns-zone. Prints the four
                                   name servers and the NS record to add in the parent zone (a manual step: another account,
                                   Cloudflare or a registrar), then waits before any cost until `dig +short NS <domain>` returns
                                   them. Remembered. The zone is never deleted by the teardown.
                                   With --dns-mode private it creates a PRIVATE zone attached to the cluster's VPC instead.
  --dns-mode <public|private>     public (default): public DNS, as before. private: no public endpoint. Route 53 private hosted
                                   zone + internal ALB; implies --edge-type alb, needs --alb-certificate-arn (your own certificate,
                                   imported into ACM, covering the console hosts) and makes the gateway internal. Not combinable
                                   with --alb-route53/--xalb-route53. Zone: --create-zone (new private zone, this VPC) or
                                   --private-zone-id (existing, this account); with neither, the zone is elsewhere and the installer
                                   prints the records to add and, for a zone in another account, the VPC-association commands.
                                   Remembered; cannot change after the first run.
  --ca-bundle-file <file>         PEM file with the CA certificate(s) that signed your load balancer certificate (the customer's own CA).
                                   Pods trust only public CAs by default, so one that calls the console's own https name would fail with
                                   "certificate verify failed". The frontend pod is given this CA on top of the public ones. Public CA
                                   certificates only: a file holding a private key is refused. Remembered; re-pass it to replace it.
  --check-dns                     With --dns-mode private, after the install: print what is left for the owner of the DNS zone
                                   (records, VPC association) and test from a pod that the console names resolve. Changes nothing.
  --private-zone-id <id>          With --dns-mode private: an existing private hosted zone IN THIS ACCOUNT whose name is the
                                   --custom-domain; the cluster's VPC is associated with it and ExternalDNS writes the records.
                                   Never modified or deleted otherwise (teardown removes only the association).
  --bedrock-vpc-endpoint          For a network with no outbound internet: create the bedrock-runtime interface endpoint (private DNS
                                   on) in the cluster's VPC, so Bedrock calls (--inference-mode bedrock, --ai-provider-mode bedrock)
                                   never leave it. Not created when the VPC already has one. Remembered; applied in phase edge-infra.
                                   A cluster with no egress at all needs more endpoints too (doc/egress-allowlist.md).
  --xalb-route53                 Only used with --edge-type xalb. Opt-in convenience for the
                                   common case where the domain's Route53 zone is in this same
                                   AWS account: auto-issues+DNS-validates a real ACM
                                   certificate (--alb-certificate-arn no longer needed) and
                                   installs ExternalDNS to keep the app hostnames pointed at
                                   the ALB automatically. Leave unset if the zone lives
                                   elsewhere (a different AWS account, a different DNS
                                   provider) — bring your own --alb-certificate-arn and point
                                   DNS at the ALB yourself instead.
  --waf-rate-limit <n>             Edge types alb/xalb: requests per 5 minutes allowed from one
                                   source IP before AWS WAF blocks it (default 10000; 0 = no
                                   rate rule). WAF itself (AWS managed rules) is always on for
                                   these edge types. Remembered.
  --internal-lb-source-ranges <cidr>
                                   Optional with --edge-type alb. CIDR allowed to reach the
                                   ALB — the AWS Load Balancer Controller has no restriction
                                   by default otherwise (0.0.0.0/0), which "internal" scheme
                                   alone does not prevent. If omitted, phase 'straiker-edge'
                                   defaults it to this cluster's own VPC CIDR (looked up live,
                                   not 0.0.0.0/0) — meaningfully narrow, and naturally covers
                                   WorkSpaces Secure Browser's cross-account ENIs. Pass this
                                   explicitly for something narrower, e.g. a VPN's client CIDR
                                   pool.
  --alb-subnets <ids>              Optional with --edge-type alb. Comma-separated subnet IDs
                                   for the ALB. Leave unset to rely on the AWS Load Balancer
                                   Controller's subnet auto-discovery
                                   (kubernetes.io/role/internal-elb=1 tag on private subnets).
  --timeout <duration>            Helm wait timeout (default: 20m).
  -h, --help                      Show this help.
EOF
}

log() {
  # Always stderr, never stdout: several functions (check_artifact_job,
  # normalize_products) call log() while their actual return value is
  # captured via "$(...)" — if log() wrote to stdout, that capture would
  # silently include the log line too, corrupting the value.
  if [[ -t 2 ]]; then
    printf '\033[1;36m[*]\033[0m %s\n' "$*" >&2
  else
    echo "[*] $*" >&2
  fi
}

require_command() {
  local cmd=$1
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    # Auto-install tofu when --install-tofu was passed, rather than hard-exiting.
    if [[ "${cmd}" == "tofu" && "${INSTALL_TOFU}" == true ]]; then
      install_tofu
      return
    fi
    echo "ERROR: required command '${cmd}' is not installed or not on PATH." >&2
    exit 1
  fi
}

# Installs OpenTofu ${TOFU_VERSION} to ${TOFU_BIN} (no sudo required).
# Matches the logic in 1-bootstrap.sh: arch-aware, idempotent, linux only.
install_tofu() {
  local current_version
  current_version="$("${TOFU_BIN}" version -json 2>/dev/null \
    | python3 -c 'import sys,json; print(json.load(sys.stdin)["terraform_version"])' \
    2>/dev/null || echo "none")"
  if [[ "${current_version}" == "${TOFU_VERSION}" ]]; then
    log "OpenTofu ${TOFU_VERSION} already installed at '${TOFU_BIN}'."
    export PATH="${TOFU_INSTALL_DIR}:${PATH}"
    return
  fi

  # The release carries OpenTofu (tofu/bin/<os>_<arch>/tofu): no download, which an air-gapped install needs.
  local bundled_tofu
  if bundled_tofu="$(airgap_bundled_tofu)"; then
    log "Installing OpenTofu from the release (${bundled_tofu}) to '${TOFU_BIN}'."
    mkdir -p "${TOFU_INSTALL_DIR}"
    cp -f "${bundled_tofu}" "${TOFU_BIN}"
    chmod +x "${TOFU_BIN}"
    export PATH="${TOFU_INSTALL_DIR}:${PATH}"
    return
  fi
  if airgap_on; then
    echo "ERROR: OpenTofu is not installed and the release has no tofu binary for $(airgap_os_arch) (${RELEASE_DIR}/tofu/bin). Install tofu ${TOFU_VERSION} or newer on this machine." >&2
    exit 1
  fi

  require_command curl
  require_command unzip
  require_command python3

  local arch="amd64"
  [[ "$(uname -m)" == "aarch64" ]] && arch="arm64"

  log "Installing OpenTofu ${TOFU_VERSION} (${arch}) to '${TOFU_BIN}'..."
  mkdir -p "${TOFU_INSTALL_DIR}"
  curl -fsSL \
    "https://github.com/opentofu/opentofu/releases/download/v${TOFU_VERSION}/tofu_${TOFU_VERSION}_linux_${arch}.zip" \
    -o /tmp/tofu.zip
  unzip -oq /tmp/tofu.zip -d /tmp/tofu-extract
  mv /tmp/tofu-extract/tofu "${TOFU_BIN}"
  chmod +x "${TOFU_BIN}"
  rm -rf /tmp/tofu.zip /tmp/tofu-extract

  export PATH="${TOFU_INSTALL_DIR}:${PATH}"
  log "OpenTofu installed: $(tofu version -json \
    | python3 -c 'import sys,json; print(json.load(sys.stdin)["terraform_version"])')"
}

# ---- Air-gapped mode: --airgapped (ENG-563) -----------------------------------------------------------------------------------
# One command, no internet egress: the release in --release-dir is the only source of charts, images, models, OpenTofu (binary,
# providers, modules) and installer code. The AWS side is private: a private-only VPC with VPC endpoints (terraform/aws/eks
# endpoints.tf), a private EKS API endpoint, Karpenter with an instance profile made by Terraform (IAM has no endpoint), Route 53
# private zone + the customer's own certificate (--dns-mode private), Keycloak for sign-in (no Cognito hosted pages) and Bedrock
# for AI. What this machine still needs is routed access to the VPC (the private EKS API) and to the AWS APIs (PrivateLink or a
# proxy to the AWS endpoints); doc/airgap-install.md lists them.
airgap_on() { [[ "${AIRGAPPED}" == true ]]; }

# AWS services (short names after com.amazonaws.<region>.) the cluster reaches over VPC endpoints. Keep in step with
# terraform/aws/eks/endpoints.tf (scripts/tests/test_airgap.sh checks), plus bedrock-runtime from terraform/aws/edge.
AIRGAP_INTERFACE_ENDPOINTS="ecr.api ecr.dkr sts eks eks-auth ec2 ssm sqs elasticloadbalancing autoscaling logs monitoring secretsmanager kms elasticfilesystem xray kinesis-streams tagging bedrock bedrock-runtime"
AIRGAP_GATEWAY_ENDPOINTS="s3 dynamodb"

# Applies what --airgapped implies, once the flags are parsed (and again for a remembered install). Idempotent. A flag that
# contradicts air-gapped mode is an error rather than silently overridden. Errors go to stderr; returns 1.
airgap_apply_defaults() {
  airgap_on || return 0
  local bad=""
  [[ "${CLOUD_PROVIDER:-aws}" == "aws" ]] || bad="${bad}  - --airgapped is for AWS (EKS) installs.\n"
  [[ -n "${RELEASE_DIR}" ]] || bad="${bad}  - --airgapped needs --release-dir (a release pulled with scripts/straiker-release.sh pull): it is the only source of charts, images and OpenTofu.\n"
  # tofu runs with -chdir, so the provider mirror path in its CLI config must not be relative.
  if [[ -n "${RELEASE_DIR}" && -d "${RELEASE_DIR}" ]]; then RELEASE_DIR="$(cd "${RELEASE_DIR}" && pwd)"; fi
  [[ -z "${ALB_PROVISION_BASTION}" || "${ALB_PROVISION_BASTION}" != true ]] || bad="${bad}  - --alb-provision-bastion: Session Manager needs the ssm, ssmmessages and ec2messages endpoints (the last two are not created here). Reach the cluster from a host that already has network access to the VPC.\n"
  case "$(printf '%s' "${IDENTITY}" | tr '[:upper:]' '[:lower:]')" in
    "" | keycloak) IDENTITY=keycloak ;;
    *) bad="${bad}  - --identity ${IDENTITY}: Cognito's hosted sign-in pages and federation need the internet. Use --identity keycloak (the default here).\n" ;;
  esac
  case "${DNS_MODE}" in
    "") DNS_MODE=private ;;
    private) ;;
    *) bad="${bad}  - --dns-mode ${DNS_MODE}: public DNS and public certificates need the internet. Use --dns-mode private (the default here) with --custom-domain and your own --alb-certificate-arn.\n" ;;
  esac
  case "$(printf '%s' "${SSO_TYPE}" | tr '[:upper:]' '[:lower:]')" in
    google | microsoft | github | facebook) bad="${bad}  - --sso-type ${SSO_TYPE}: the sign-in goes to the provider's public servers. Use saml or oidc with an identity provider reachable from the cluster, or LDAP.\n" ;;
  esac
  [[ "${SURVEYOR:-false}" != "true" ]] || bad="${bad}  - --surveyor: its scanners use an E2B cloud sandbox and Hugging Face, which need the internet.\n"
  [[ "${EDGE_TYPE}" != "tailscale" ]] || bad="${bad}  - --edge-type tailscale needs Tailscale's control plane. Use the default internal ALB (--dns-mode private).\n"
  case "${AI_PROVIDER_MODE}" in
    "") AI_PROVIDER_MODE=bedrock ;;
    bedrock) ;;
    *) bad="${bad}  - --ai-provider-mode ${AI_PROVIDER_MODE}: it calls Straiker's broker or an AI vendor over the internet. Use bedrock (the default here, over a VPC endpoint).\n" ;;
  esac
  # With --vpc-id the default is "existing"; a new VPC always gets its endpoints created. VPC_ID can still be unknown here (restored
  # later from the install state), so nothing is defaulted when it is empty and the flag was not given.
  if [[ -n "${VPC_ID}" ]]; then
    [[ -n "${VPC_ENDPOINTS}" ]] || VPC_ENDPOINTS=existing
  elif [[ "${VPC_ENDPOINTS_EXPLICIT}" == true && "${VPC_ENDPOINTS}" != create ]]; then
    bad="${bad}  - --vpc-endpoints ${VPC_ENDPOINTS} needs --vpc-id: a VPC this installer creates has no endpoints yet.\n"
  fi
  # "none": the customer's network already provides the endpoints (shared, with private DNS zones associated to this VPC).
  if [[ -n "${bad}" ]]; then
    printf 'ERROR: --airgapped is not possible with these settings:\n%b' "${bad}" >&2
    return 1
  fi
  INSTALL_TOFU=true                # tofu comes from the release when it is not installed
  # terraform/aws/edge creates the bedrock-runtime endpoint (skipped when the VPC has one, or the network provides them: --vpc-endpoints none)
  if [[ "${VPC_ENDPOINTS}" == none ]]; then BEDROCK_VPC_ENDPOINT=false; else BEDROCK_VPC_ENDPOINT=true; fi
  # Private EKS API endpoint. Reachable from routed private networks only (peering, Transit Gateway, VPN, Direct Connect or an
  # operator host in the VPC); --api-allowed-cidrs narrows it. Nothing on the internet can reach it either way.
  CLUSTER_PUBLIC_ACCESS=false
  CLUSTER_ENDPOINT_EXPLICIT=true
  # The default networks allowed to reach the private API (RFC 1918) are applied in emit_eks_endpoint_tfvars and are deliberately NOT
  # remembered as --api-allowed-cidrs: that setting also widens the internal ALB's source ranges.
  return 0
}

# The state-file side of --airgapped, after ensure_state_file: a re-run without the flag stays air-gapped; the mode is recorded
# and the release is checked for what an offline install needs.
remember_airgap() {
  local stored
  stored="$(get_metadata "airgapped")"
  if [[ "${stored}" == true && "${AIRGAPPED}" != true ]]; then
    AIRGAPPED=true
    log "This install is air-gapped (remembered); applying --airgapped."
  fi
  airgap_on || return 0
  if [[ -z "${RELEASE_DIR}" ]]; then
    RELEASE_DIR="$(get_metadata "release_dir")"
    [[ -z "${RELEASE_DIR}" ]] || log "Using the release folder of this install: ${RELEASE_DIR}"
  fi
  airgap_apply_defaults || return 1
  if [[ "${stored}" != true ]]; then
    # An install that already has its network cannot be switched: the VPC would have to be replaced.
    if eks_cluster_exists; then
      echo "ERROR: --airgapped cannot be added to an install whose cluster already exists: its network, API endpoint and node classes would change under it. Install into a new cluster." >&2
      return 1
    fi
  fi
  if [[ "${stored}" != true && "$(get_metadata "install_eks_set")" == "true" && "$(get_metadata "install_eks")" != "true" ]]; then
    echo "ERROR: this install was made on an existing cluster (no --install-eks); --airgapped builds its own cluster and cannot be added to it. Install into a new cluster name." >&2
    return 1
  fi
  if [[ -z "${VPC_ID}" && -z "${VPC_CIDR}" && -z "$(get_metadata "vpc_cidr")" && -z "$(get_metadata "vpc_id")" ]]; then
    echo "ERROR: --airgapped with a new VPC needs --vpc-cidr <private /16 or /17>. The VPC must be routed from this machine (peering, Transit Gateway, VPN), so its range must not overlap your networks, and it cannot be changed after the cluster exists." >&2
    return 1
  fi
  [[ -s "${RELEASE_DIR}/release.json" ]] || { echo "ERROR: --release-dir '${RELEASE_DIR}' has no release.json. Run scripts/straiker-release.sh pull first." >&2; return 1; }
  if [[ ! -s "${RELEASE_DIR}/tofu/manifest.json" ]]; then
    echo "ERROR: the release in ${RELEASE_DIR} has no OpenTofu bundle (tofu/manifest.json), which an air-gapped install needs for its providers and modules. Pull a release that has one (scripts/straiker-release.sh pull --version <ver>), or ask Straiker for it." >&2
    return 1
  fi
  airgap_require_tools || return 1
  # Written only now: a first run that failed the checks above must not leave the install permanently air-gapped.
  [[ "${stored}" == true ]] || set_metadata "airgapped" "true"
  # Remembered (absolute) so teardown, which has no --release-dir, can find the OpenTofu bundle again.
  [[ "$(get_metadata "release_dir")" == "${RELEASE_DIR}" ]] || set_metadata "release_dir" "${RELEASE_DIR}"
  airgap_tofu_setup || return 1
}

# Every command-line tool the install uses must be on this machine already: nothing can be downloaded. tofu is exempt (the release
# carries it).
airgap_require_tools() {
  local missing="" c
  for c in aws kubectl helm oras python3 curl openssl htpasswd; do
    command -v "${c}" >/dev/null 2>&1 || missing="${missing} ${c}"
  done
  if [[ -n "${missing}" ]]; then
    echo "ERROR: --airgapped needs these tools already installed on this machine (nothing is downloaded):${missing}." >&2
    echo "       scripts/straiker-release.sh tools installs them on a machine that has internet; carry them across, or use a prepared image." >&2
    return 1
  fi
}

# Bundle layout (written by scripts/release/publish-to-distr.sh, pulled into ${RELEASE_DIR}/tofu by straiker-release.sh pull):
#   manifest.json                     what is inside (tofu version, providers, units)
#   bin/<os>_<arch>/tofu              the OpenTofu binary
#   providers/                        a filesystem mirror (tofu providers mirror)
#   modules/<unit>/                   each unit's .terraform/modules (modules.json + the module sources), <unit> = aws-eks, aws-data...
#   locks/<unit>.terraform.lock.hcl   provider hashes per unit
airgap_tofu_dir() { printf '%s/tofu' "${RELEASE_DIR}"; }

airgap_os_arch() {
  local os arch
  os="$(uname -s | tr '[:upper:]' '[:lower:]')"
  arch="$(uname -m)"
  case "${arch}" in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; esac
  printf '%s_%s' "${os}" "${arch}"
}

# Points OpenTofu at the release: providers only from the mirror (never the registry), and no update checks.
airgap_tofu_setup() {
  local bundle rc
  bundle="$(airgap_tofu_dir)"
  # The Terraform working directories hold code that runs with this machine's AWS credentials: not a directory another user owns
  # (/tmp is shared).
  mkdir -p "${TF_BASE_ROOT}"
  if [[ ! -O "${TF_BASE_ROOT}" ]]; then
    echo "ERROR: ${TF_BASE_ROOT} is not owned by you: another user could plant Terraform code in it that runs with your AWS credentials. Set STRAIKER_TF_WORK_ROOT to a directory of your own (for example ~/.straiker/tf)." >&2
    return 1
  fi
  chmod 700 "${TF_BASE_ROOT}" 2>/dev/null || true
  mkdir -p "${HOME}/.straiker"
  chmod 700 "${HOME}/.straiker" 2>/dev/null || true
  rc="${HOME}/.straiker/airgap.tofurc"
  (umask 077; cat > "${rc}" <<RC
provider_installation {
  filesystem_mirror {
    path = "${bundle}/providers"
  }
  direct {
    exclude = ["*/*"]
  }
}
RC
  )
  if [[ -n "${TF_CLI_CONFIG_FILE:-}" && "${TF_CLI_CONFIG_FILE}" != "${rc}" ]] || [[ -f "${HOME}/.tofurc" || -f "${HOME}/.terraformrc" ]]; then
    log "Note: this run uses its own OpenTofu CLI config (${rc}); your ~/.tofurc, ~/.terraformrc or TF_CLI_CONFIG_FILE is ignored."
  fi
  export TF_CLI_CONFIG_FILE="${rc}"
  export CHECKPOINT_DISABLE=1
  export TF_IN_AUTOMATION=1
  # No shared plugin cache: the providers come from the local mirror, and a cache in a world-writable /tmp would let another user
  # plant a provider that runs with this machine's AWS credentials.
  unset TF_PLUGIN_CACHE_DIR TF_PLUGIN_CACHE_MAY_BREAK_DEPENDENCY_LOCK_FILE
  # The tofu the bundle carries wrote the locks and module caches: use it ahead of any other on the PATH.
  local bundled_bin bundled_dir
  if bundled_bin="$(airgap_bundled_tofu)"; then
    bundled_dir="$(dirname "${bundled_bin}")"
    export PATH="${bundled_dir}:${PATH}"
  fi
  log "OpenTofu runs offline: providers from ${bundle}/providers, modules from ${bundle}/modules."
}

# The tofu binary shipped in the release for this machine, if any (echoes its path).
airgap_bundled_tofu() {
  [[ -n "${RELEASE_DIR}" ]] || return 1
  local f
  f="$(airgap_tofu_dir)/bin/$(airgap_os_arch)/tofu"
  [[ -x "${f}" ]] || return 1
  printf '%s' "${f}"
}

# Before an offline `tofu init` of <dir>: seed its module cache and provider lock from the bundle (init then finds every module it
# needs already installed and does not reach the registry or GitHub).
airgap_seed_tofu_dir() {
  local dir=$1 unit bundle sig marker
  bundle="$(airgap_tofu_dir)"
  unit="${dir#"${TF_WORK_ROOT}"/}"
  unit="${unit//\//-}"
  # The work dir outlives an install. When the release changes (an upgrade), the module cache and lock of the old one would no longer
  # match the new sources: re-seed from the new bundle. The bundle is identified by its manifest.
  sig="$(cksum < "${bundle}/manifest.json" 2>/dev/null | awk '{print $1 "-" $2}')"
  marker="${dir}/.terraform/straiker-airgap-bundle"
  if [[ "$(cat "${marker}" 2>/dev/null || true)" != "${sig}" ]]; then
    if [[ -f "${bundle}/modules/${unit}/modules.json" ]]; then
      mkdir -p "${dir}/.terraform"
      rm -rf "${dir}/.terraform/modules"
      cp -R "${bundle}/modules/${unit}" "${dir}/.terraform/modules"
    fi
    if [[ -f "${bundle}/locks/${unit}.terraform.lock.hcl" ]]; then
      cp "${bundle}/locks/${unit}.terraform.lock.hcl" "${dir}/.terraform.lock.hcl"
    fi
    if [[ -d "${dir}/.terraform" ]]; then printf '%s' "${sig}" > "${marker}"; fi
  fi
}

# Air-gapped private DNS: Route 53 has no VPC endpoint, so the ExternalDNS pod cannot write records. From this machine (which reaches
# Route 53 for Terraform anyway), UPSERT one CNAME per console host to the internal ALB in the private zone; a host that has its own
# load balancer (the bridge receiver, a LoadBalancer Service annotated external-dns.alpha.kubernetes.io/hostname) points there.
# The edge Web ACL is normally attached by the ALB controller (its wafv2-acl-arn annotation), which needs the WAFv2 API: not reachable
# from the cluster here. The installer attaches it from this machine instead (idempotent). $1: the ALB's DNS name.
airgap_associate_waf() {
  local alb=$1 acl lb_arn
  acl="$(get_metadata "waf_web_acl_arn")"
  [[ -n "${acl}" && -n "${alb}" ]] || return 0
  lb_arn="$(aws elbv2 describe-load-balancers --region "${AWS_REGION}" \
    --query "LoadBalancers[?DNSName=='${alb}'].LoadBalancerArn | [0]" --output text 2>/dev/null || true)"
  if [[ -z "${lb_arn}" || "${lb_arn}" == None ]]; then
    log "WARNING: could not find the load balancer ${alb}, so the AWS WAF Web ACL is NOT attached to it. Re-run --check-dns."
    return 1
  fi
  if aws wafv2 associate-web-acl --region "${AWS_REGION}" --web-acl-arn "${acl}" --resource-arn "${lb_arn}" >/dev/null 2>&1; then
    log "AWS WAF Web ACL attached to the edge load balancer."
  else
    log "WARNING: could not attach the AWS WAF Web ACL ${acl} to ${lb_arn} (wafv2:AssociateWebACL; this machine needs the WAFv2 API). The per-host source allowlists are NOT enforced until it is attached: aws wafv2 associate-web-acl --web-acl-arn ${acl} --resource-arn ${lb_arn} --region ${AWS_REGION}"
    return 1
  fi
}

# $1 zone id, $2 ALB hostname, $3 hosts (newline separated). Never fails the install: the DNS check after it reports what is left.
airgap_write_private_dns_records() {
  local zone=$1 alb=$2 hosts=$3 host target svc_map changes="" n=0
  if [[ -z "${zone}" || -z "${alb}" ]]; then
    log "Cannot write the DNS records yet (zone '${zone:-none}', load balancer '${alb:-not ready}'): re-run --check-dns once the ALB has an address."
    return 0
  fi
  svc_map="$(kubectl get svc -A -o json 2>/dev/null | python3 -c '
import json, sys
try:
    items = json.load(sys.stdin)["items"]
except Exception:
    sys.exit(0)
for i in items:
    ann = (i["metadata"].get("annotations") or {}).get("external-dns.alpha.kubernetes.io/hostname", "")
    lb = ((i.get("status") or {}).get("loadBalancer") or {}).get("ingress") or [{}]
    h = lb[0].get("hostname", "") or "PENDING"
    for name in ann.split(","):
        if name.strip():
            print(name.strip() + " " + h)
' 2>/dev/null || true)"
  for host in ${hosts}; do
    target="$(awk -v h="${host}" '$1 == h {print $2; exit}' <<<"${svc_map}")"
    if [[ "${target}" == PENDING ]]; then
      log "  ${host}: its own load balancer has no address yet: skipped (re-run --check-dns)."
      continue
    fi
    target="${target:-${alb}}"
    changes="${changes}${changes:+,}{\"Action\":\"UPSERT\",\"ResourceRecordSet\":{\"Name\":\"${host}.\",\"Type\":\"CNAME\",\"TTL\":60,\"ResourceRecords\":[{\"Value\":\"${target}\"}]}}"
    n=$((n + 1))
  done
  [[ "${n}" -gt 0 ]] || return 0
  if aws route53 change-resource-record-sets --hosted-zone-id "${zone}" \
      --change-batch "{\"Comment\":\"straiker ${CLUSTER_NAME} (air-gapped installer)\",\"Changes\":[${changes}]}" >/dev/null 2>&1; then
    log "Wrote ${n} DNS record(s) into private zone ${zone} (CNAME to the internal load balancer)."
  else
    log "WARNING: could not write the DNS records into private zone ${zone} (route53:ChangeResourceRecordSets, and the zone must be in this account). Add these CNAMEs yourself:"
    for host in ${hosts}; do log "  ${host}  CNAME  ${alb}"; done
  fi
}

# True once this install's cluster has been created. The eks-cluster phase is "in_progress" while it runs (also on a re-run), so the
# phase status alone cannot tell: eks_applied is set right after the apply succeeds.
eks_cluster_exists() {
  [[ "$(get_metadata "eks_applied")" == "true" || "$(get_phase_status eks-cluster 2>/dev/null || echo not_started)" == "done" ]]
}

# Who provides the endpoints of a bring-your-own VPC: create | existing | none. Decided on the first run and remembered (a re-run without
# the flag, or before --vpc-id is restored, must not flip it: that would destroy or duplicate the endpoints).
# Until the cluster exists an explicit --vpc-endpoints replaces what was stored (the preflight's own advice is "re-run with --vpc-endpoints
# create"); afterwards the stored value wins, because switching would destroy or duplicate the endpoints.
airgap_endpoints_mode() {
  local m stored cluster_done=false
  stored="$(get_metadata "vpc_endpoints_mode")"
  eks_cluster_exists && cluster_done=true
  m="${stored}"
  if [[ "${cluster_done}" == true ]]; then
    if [[ "${VPC_ENDPOINTS_EXPLICIT}" == true && -n "${stored}" && "${VPC_ENDPOINTS}" != "${stored}" ]]; then
      echo "NOTE: --vpc-endpoints ${VPC_ENDPOINTS} is ignored: this install's cluster was made with '${stored}' and the endpoints cannot change mode." >&2
    fi
  elif [[ -n "${VPC_ID}" && "${VPC_ENDPOINTS_EXPLICIT}" == true ]]; then
    m="${VPC_ENDPOINTS}"
  fi
  if [[ -z "${m}" ]]; then
    if [[ -z "${VPC_ID}" ]]; then m=create; elif [[ "${VPC_ENDPOINTS_EXPLICIT}" == true ]]; then m="${VPC_ENDPOINTS}"; else m=existing; fi
  fi
  [[ "${m}" == "${stored}" ]] || set_metadata "vpc_endpoints_mode" "${m}"
  printf '%s' "${m}"
}

# Short service names of the interface/gateway endpoints this VPC has that this install did not create, as a Terraform list.
airgap_existing_endpoint_services() {
  # Fails (prints nothing) when the list cannot be read: guessing "none" would make the apply create endpoints that already exist.
  # Only endpoints that work count as present: available, and for an interface endpoint with private DNS on.
  aws ec2 describe-vpc-endpoints --region "${AWS_REGION}" --filters "Name=vpc-id,Values=$1" --output json \
    | python3 -c '
import json, sys
cluster, prefix = sys.argv[1], "com.amazonaws." + sys.argv[2] + "."
try:
    eps = json.load(sys.stdin)["VpcEndpoints"]
except Exception as ex:
    sys.exit("could not read the endpoint list: %s" % ex)
def works(e):
    if e.get("State") not in ("available", "pending"):
        return False
    return e.get("VpcEndpointType") != "Interface" or bool(e.get("PrivateDnsEnabled"))
names = sorted({e["ServiceName"][len(prefix):] for e in eps
                if e["ServiceName"].startswith(prefix) and works(e)
                and not any(t["Key"] == "project" and t["Value"] == cluster for t in e.get("Tags", []))})
print("[" + ", ".join(json.dumps(n) for n in names) + "]")
' "${CLUSTER_NAME}" "${AWS_REGION}"
}

# --vpc-endpoints none: a best-effort look at the private hosted zones associated with the VPC, to warn early when the central
# endpoints' names are not among them. Never blocks (the zones can be in another account).
airgap_warn_shared_dns() {
  local zones svc missing=""
  zones="$(aws route53 list-hosted-zones-by-vpc --vpc-id "$1" --vpc-region "${AWS_REGION}" --query 'HostedZoneSummaries[].Name' --output text 2>/dev/null)" || {
    log "  (could not list the private hosted zones of $1: route53:ListHostedZonesByVPC; the check is skipped.)"
    return 0
  }
  for svc in api.ecr dkr.ecr sts; do
    grep -q "${svc}.${AWS_REGION}.amazonaws.com" <<<"${zones}" || missing="${missing} ${svc}.${AWS_REGION}.amazonaws.com"
  done
  [[ -z "${missing}" ]] || log "  WARNING: no private hosted zone associated with $1 is named:${missing}. If the shared endpoints use another zone layout, ignore this; otherwise those names resolve to the internet and the install fails."
}

# --vpc-id with --airgapped: the VPC must already have an endpoint (private DNS on) for every service in AIRGAP_*_ENDPOINTS, or
# --vpc-endpoints create has this installer add them. Lists what is missing. bedrock-runtime is left to terraform/aws/edge.
airgap_check_vpc_endpoints() {
  local vpc=$1 have missing="" svc
  have="$(aws ec2 describe-vpc-endpoints --region "${AWS_REGION}" \
    --filters "Name=vpc-id,Values=${vpc}" "Name=vpc-endpoint-state,Values=available,pending" \
    --query 'VpcEndpoints[].[ServiceName,VpcEndpointType,PrivateDnsEnabled]' --output text 2>/dev/null)" || {
    echo "could not list the VPC's endpoints (needs ec2:DescribeVpcEndpoints)"
    return 1
  }
  for svc in ${AIRGAP_INTERFACE_ENDPOINTS}; do
    [[ "${svc}" == bedrock-runtime ]] && continue
    awk -v s="com.amazonaws.${AWS_REGION}.${svc}" '$1 == s && $2 == "Interface" && tolower($3) == "true" {f=1} END {exit f ? 0 : 1}' <<<"${have}" || missing="${missing} ${svc}"
  done
  for svc in ${AIRGAP_GATEWAY_ENDPOINTS}; do
    awk -v s="com.amazonaws.${AWS_REGION}.${svc}" '$1 == s && $2 == "Gateway" {f=1} END {exit f ? 0 : 1}' <<<"${have}" || missing="${missing} ${svc}"
  done
  if [[ -n "${missing}" ]]; then
    echo "the VPC ${vpc} has no endpoint (interface endpoints need private DNS enabled) for:${missing}"
    return 1
  fi
  return 0
}

# The broker identifies customers by a fixed <name>@straiker.ai header.
straiker_customer_email() {
  case "${STRAIKER_CUSTOMER_NAME}" in
    *@*) printf '%s' "${STRAIKER_CUSTOMER_NAME}" ;;
    *) printf '%s@straiker.ai' "${STRAIKER_CUSTOMER_NAME}" ;;
  esac
}

resolve_aws_region() {
  if [[ -n "${AWS_REGION}" ]]; then
    return
  fi
  # AWS CloudShell (and some CLI setups) only export the legacy AWS_DEFAULT_REGION.
  if [[ -n "${AWS_DEFAULT_REGION:-}" ]]; then
    AWS_REGION="${AWS_DEFAULT_REGION}"
    return
  fi
  if command -v aws >/dev/null 2>&1; then
    AWS_REGION="$(aws configure get region 2>/dev/null || true)"
  fi
}

resolve_gcp_region() {
  if [[ -n "${GCP_REGION}" ]]; then
    return
  fi
  if command -v gcloud >/dev/null 2>&1; then
    GCP_REGION="$(gcloud config get-value compute/region 2>/dev/null || true)"
  fi
}

resolve_gcp_project() {
  if [[ -n "${GCP_PROJECT_OPT}" ]]; then
    return
  fi
  if command -v gcloud >/dev/null 2>&1; then
    GCP_PROJECT_OPT="$(gcloud config get-value project 2>/dev/null || true)"
  fi
}

resolve_cluster_name() {
  if [[ -n "${CLUSTER_NAME}" ]]; then
    return
  fi
  # Bring-your-own-cluster: auto-detect from the current kubeconfig context
  # rather than defaulting straight to "s6r-onprem", which is almost certainly
  # not this cluster's real name. EKS contexts are ARNs ending in
  # "cluster/<name>"; --install-eks always provisions "s6r-onprem" itself, so
  # skip detection there and use that default directly.
  if [[ "${INSTALL_EKS}" != true ]] && command -v kubectl >/dev/null 2>&1; then
    local context
    context="$(kubectl config current-context 2>/dev/null || true)"
    if [[ -n "${context}" && "${context}" == */* ]]; then
      CLUSTER_NAME="${context##*/}"
      log "Auto-detected cluster name '${CLUSTER_NAME}' from current kubectl context."
      return
    fi
  fi
  CLUSTER_NAME="s6r-onprem"
}

# The data tier builds AWS resource names from the cluster name: S3 buckets (<cluster>-<account>-grid-artifacts), the Cognito
# domain, the OpenSearch domain (<cluster>-oss, at most 28 characters), Aurora and ElastiCache identifiers. Those only accept
# lowercase letters, digits and hyphens, and OpenSearch's limit caps the name at 24. Fail here, with the reason, not in the
# aws-data phase after the cluster is already built.
validate_cluster_name() {
  [[ "${DATA_LAYER}" == "true" && -n "${CLUSTER_NAME}" ]] || return 0
  if [[ ! "${CLUSTER_NAME}" =~ ^[a-z]([a-z0-9-]{0,22}[a-z0-9])?$ ]]; then
    echo "ERROR: --cluster-name '${CLUSTER_NAME}' cannot be used with --data-layer: the data tier names S3 buckets, the Cognito domain, OpenSearch, Aurora and ElastiCache after it, which allow only lowercase letters, digits and hyphens (start with a letter, no trailing hyphen, at most 24 characters). Example: '$(printf '%s' "${CLUSTER_NAME}" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9\n-' '-' | cut -c1-24)'." >&2
    exit 1
  fi
  # It also names the Cognito sign-in domain (straiker-<cluster>), where AWS refuses these words.
  if [[ "${CLUSTER_NAME}" =~ (aws|amazon|cognito) ]]; then
    echo "ERROR: --cluster-name '${CLUSTER_NAME}' cannot be used with --data-layer: it names the Cognito sign-in domain, which may not contain 'aws', 'amazon' or 'cognito'." >&2
    exit 1
  fi
}

# Argus v3 is the only Defend detection engine on-prem (Argus v1 was removed) and it runs on the AWS data tier (MSK, ElastiCache, Secrets Manager).
# GKE has no data tier, so the Defend product is refused there instead of installing with no detection engine.
require_defend_prereqs() {
  if [[ "${DATA_LAYER}" != "true" && ",${PRODUCTS_OPT}," == *",defend,"* ]]; then
    echo "ERROR: the Defend product needs Argus v3, which runs on the AWS data tier (MSK, ElastiCache, Secrets Manager) that ${CLOUD_PROVIDER} does not have. Install Ascend only (--products ascend) or use AWS." >&2
    exit 1
  fi
  return 0
}

# Refuse to run --cluster-name X against a state file that belongs to cluster Y: it would silently overwrite Y's remembered
# answers (cluster, domain, region, customer key) and reuse its certificates and "done" phases for X.
check_state_matches_cluster() {
  local persisted
  persisted="$(get_metadata "cluster_name" 2>/dev/null || true)"
  if [[ -n "${persisted}" && -n "${CLUSTER_NAME}" && "${persisted}" != "${CLUSTER_NAME}" ]]; then
    echo "ERROR: ${STATE_FILE} belongs to cluster '${persisted}', not '${CLUSTER_NAME}'. Each cluster needs its own state file:" >&2
    echo "  STRAIKER_STATE_FILE=~/.straiker/install-${CLUSTER_NAME}.json scripts/install-straiker.sh ... (same prefix on every command for that cluster)" >&2
    exit 1
  fi
}

ensure_state_file() {
  mkdir -p "${STATE_DIR}"
  if [[ ! -f "${STATE_FILE}" ]]; then
    python3 - "${STATE_FILE}" "${STATE_SCHEMA_VERSION}" <<'PY'
import json, sys
from datetime import datetime, timezone

path = sys.argv[1]
schema_version = int(sys.argv[2])
now = datetime.now(timezone.utc).isoformat()
data = {
    "schema_version": schema_version,
    "updated_at": now,
    "install": {"status": "not_started", "updated_at": now, "phases": {}, "metadata": {}},
    "uninstall": {"status": "not_started", "updated_at": now, "phases": {}},
}
with open(path, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2, sort_keys=True)
    f.write("\n")
PY
  fi
}

update_state() {
  local section=$1
  local phase=$2
  local status=$3
  local message=${4:-}

  python3 - "${STATE_FILE}" "${section}" "${phase}" "${status}" "${message}" <<'PY'
import json, sys
from datetime import datetime, timezone

path, section, phase, status, message = sys.argv[1:]
now = datetime.now(timezone.utc).isoformat()

with open(path, encoding="utf-8") as f:
    data = json.load(f)

if section not in data:
    data[section] = {"status": "not_started", "updated_at": now, "phases": {}, "metadata": {}}
section_obj = data[section]
section_obj.setdefault("phases", {})
section_obj.setdefault("metadata", {})

if phase:
    phase_obj = section_obj["phases"].get(phase, {})
    phase_obj["status"] = status
    phase_obj["updated_at"] = now
    if message:
        phase_obj["message"] = message
    section_obj["phases"][phase] = phase_obj
else:
    section_obj["status"] = status
    if message:
        section_obj["message"] = message

section_obj["updated_at"] = now
data["updated_at"] = now

with open(path, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2, sort_keys=True)
    f.write("\n")
PY
}

set_install_status() {
  local status=$1
  local message=${2:-}
  update_state "${STATE_SECTION}" "" "${status}" "${message}"
}

set_phase_status() {
  local phase=$1
  local status=$2
  local message=${3:-}
  update_state "${STATE_SECTION}" "${phase}" "${status}" "${message}"
}

get_phase_status() {
  local phase=$1
  python3 - "${STATE_FILE}" "${STATE_SECTION}" "${phase}" <<'PY'
import json, sys

path, section, phase = sys.argv[1:]
with open(path, encoding="utf-8") as f:
    data = json.load(f)
print(data.get(section, {}).get("phases", {}).get(phase, {}).get("status", "not_started"))
PY
}

# probe_run <pod> [kubectl run flags] [-- cmd args]: run a short-lived pod and print its output. Takes the arguments of `kubectl run`.
# `kubectl run --rm -i` loses the output of a container that exits quickly (the pod is gone before kubectl attaches), which made
# every probe come back empty. So: create the pod, wait until it has finished, read its log, delete it. When it never finishes
# (image pull, no node), the pod's events are printed instead of an empty string.
probe_run() {
  local name=$1 ns="" timeout="${PROBE_POD_TIMEOUT:-300}" phase="" waited=0 out
  shift
  local pass=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --rm | -i | --quiet | --stdin) shift ;;
      --pod-running-timeout=*) shift ;;
      -n) ns=$2; pass+=(-n "$2"); shift 2 ;;
      --) pass+=("$@"); break ;;
      *) pass+=("$1"); shift ;;
    esac
  done
  ns="${ns:-${INFRA_NAMESPACE}}"
  kubectl delete pod "${name}" -n "${ns}" --ignore-not-found >/dev/null 2>&1 || true
  if ! out="$(kubectl run "${name}" "${pass[@]}" </dev/null 2>&1)"; then
    printf '%s\n' "${out}"
    return 1
  fi
  while (( waited < timeout )); do
    phase="$(kubectl get pod "${name}" -n "${ns}" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    [[ "${phase}" == Succeeded || "${phase}" == Failed ]] && break
    sleep 2; waited=$((waited + 2))
  done
  out="$(kubectl logs "${name}" -n "${ns}" 2>&1 || true)"
  if [[ "${phase}" != Succeeded && "${phase}" != Failed ]]; then
    out="${out}
[probe pod ${name} was still '${phase:-unknown}' after ${timeout}s] $(kubectl get events -n "${ns}" --field-selector "involvedObject.name=${name}" -o jsonpath='{range .items[*]}{.reason}: {.message}; {end}' 2>/dev/null | cut -c1-400)"
  fi
  kubectl delete pod "${name}" -n "${ns}" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  printf '%s\n' "${out}"
}

# A chart's dependencies are already in charts/<name>/charts/ (the release bundles them): then "helm dependency build" is not
# needed, and it would fail without internet or the repository registered. Builds only when one is missing.
helm_dependency_build_if_needed() {
  local chart=$1
  if helm dependency list "${chart}" 2>/dev/null | awk 'NR > 1 && NF > 0 && $NF != "ok" && $NF != "unpacked" { bad = 1 } END { exit bad }'; then
    return 0
  fi
  helm dependency build "${chart}" >/dev/null
}

set_metadata() {
  local key=$1
  local value=$2
  python3 - "${STATE_FILE}" "${STATE_SECTION}" "${key}" "${value}" <<'PY'
import json, sys
from datetime import datetime, timezone

path, section, key, value = sys.argv[1:]
now = datetime.now(timezone.utc).isoformat()

with open(path, encoding="utf-8") as f:
    data = json.load(f)

if section not in data:
    data[section] = {"status": "not_started", "updated_at": now, "phases": {}, "metadata": {}}
section_obj = data[section]
section_obj.setdefault("metadata", {})
section_obj["metadata"][key] = value
section_obj["updated_at"] = now
data["updated_at"] = now

with open(path, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2, sort_keys=True)
    f.write("\n")
PY
}

get_metadata() {
  local key=$1
  python3 - "${STATE_FILE}" "${STATE_SECTION}" "${key}" <<'PY'
import json, sys

path, section, key = sys.argv[1:]
with open(path, encoding="utf-8") as f:
    data = json.load(f)
print(data.get(section, {}).get("metadata", {}).get(key, ""))
PY
}

# One line per phase (done/blocked/in-progress/not-started) in ALL_PHASES
# order, with the first non-done phase marked "<- next" and any blocked
# phase's message printed underneath — a quick answer to "what phase are we
# on". For the full raw state (all metadata, timestamps, etc.), read
# ~/.straiker/install.json directly.
show_phase_summary() {
  ensure_state_file
  python3 - "${STATE_FILE}" "${STATE_SECTION}" "${ALL_PHASES[@]}" <<'PY'
import json, sys

path, section, *phases = sys.argv[1:]
with open(path, encoding="utf-8") as f:
    data = json.load(f)

phase_data = data.get(section, {}).get("phases", {})
icons = {"done": "✓", "skipped": "✓", "blocked": "✗", "in_progress": "⋯"}
# "skipped" (e.g. eks-cluster without --install-eks) is a legitimate resting
# state, same as "done", for the purpose of "what's actionable next" — only
# blocked/in_progress/not_started phases are candidates.
handled = {"done", "skipped"}

print("Phase status:")
next_marked = False
for phase in phases:
    info = phase_data.get(phase, {})
    status = info.get("status", "not_started")
    icon = icons.get(status, "·")
    marker = ""
    if not next_marked and status not in handled:
        marker = "  <- next"
        next_marked = True
    print(f"  {icon} {phase} ({status}){marker}")
    if status == "blocked" and info.get("message"):
        print(f"      {info['message']}")

if not next_marked:
    print("\nAll phases done.")
PY
}

show_plan() {
  cat <<'EOF'
Installer phases:
  1) eks-tfbe             - create the S3 Terraform state bucket. Always runs.
  1b) dns-zone            - (optional, --create-zone) Terraform (terraform/aws/dns) creates the public Route53 zone of
                             --custom-domain and the API gateway's ACM certificate with its DNS validation record. Prints the
                             four name servers and the NS record to add in the PARENT zone (manual), then waits, before any
                             cost, until `dig +short NS <domain>` returns them. Never destroyed by the teardown.
  2) eks-cluster          - (optional, requires --install-eks) provision the EKS cluster + Karpenter IAM via Terraform.
  2b) aws-artifacts       - create the ECR image mirror + models S3 bucket + hauler IAM role
                             (EKS Pod Identity). Always runs; needs a cluster to already exist
                             (ours via eks-cluster, or the customer's own via --cluster-name).
                             Runs before karpenter so --release-dir can put Karpenter's image in ECR first.
  3) karpenter            - (optional, requires --install-eks) install the Karpenter controller itself
                             (its chart, from --release-dir when given) using the IAM/SQS/pod-identity
                             Terraform already set up. The straiker-system chart's NodePools need this CRD
                             installed first.
  4) k8s-preflight        - Always runs. Confirms the cluster is actually usable before going
                             further: kubectl reachable, a StorageClass opensearch's/postgres's PVCs can use
                             exists (prefers a real default, falls back to the lone StorageClass
                             if there's exactly one, only blocks if that's ambiguous or missing
                             entirely), and (only when --install-eks was NOT used, since our
                             own eks-cluster/karpenter phases already prove it otherwise) that the
                             customer's own Karpenter has its CRDs installed and a healthy
                             controller. Catches these here, rather than straiker-system
                             hanging for its full --wait timeout or failing late and unclearly.
  5b) aws-data            - (AWS data tier) provision Aurora PostgreSQL, ElastiCache
                             Serverless Redis, MSK Serverless, EFS, KMS and Secrets Manager via
                             terraform/aws/data, in the cluster's private subnets. Endpoints are
                             saved to install state for the later chart phases.
  6) artifacts-sync       - install/upgrade release 'straiker-artifact' (its own chart), which
                             creates the K8s Secret and runs the in-cluster image-mirror/model-sync
                             Jobs (plain resources, not Helm hooks — they can run for hours without
                             blocking this command). --straiker-customer-name/--straiker-customer-key
                             are required; you'll be prompted for them interactively if omitted.
                             Blocks the installer here until both Jobs report complete — re-run
                             --phase artifacts-sync any time to check again — since straiker-system's
                             workloads pull
                             images through the ECR mirror these Jobs populate.
  7) straiker-system      - add the public straiker Helm repo and install/upgrade release
                             'straiker-system'. Runs only after artifacts-sync completes.
  8) shared-secrets       - create the 'straiker-secrets' K8s Secret (once — leaves it alone
                             if it already exists) with freshly generated service-to-service
                             credentials: INTERNAL_API_KEY / SYS__FOUNDATION_API_KEY (same
                             value, Bearer-prefixed for argus since it sends the header
                             verbatim) for argus's settings-sync calls into straiker-core's
                             frontend, and VLLM_API_KEY / SYS__INFERENCE_API_KEY (same value)
                             for argus calling straiker-inference. All three charts read
                             this same Secret name; this phase is what creates it.
  8a) clickhouse          - (AWS data tier) install chart 'straiker-clickhouse': single-node
                             ClickHouse pod (PVC), users and Secret 'clickhouse-credentials', database grid.
                             Runs before data-bootstrap, which projects its address/credentials into
                             'platform-secret'. Ingestion into it is not included.
  8b) data-bootstrap      - (AWS data tier) create the Aurora admin Secret and install
                             chart 'straiker-data': per-service databases/roles + DSN Secret
                             'straiker-db-dsn', and the MSK topics (Jobs, SASL/IAM via Pod Identity).
  8b2) ch-sync            - (AWS data tier) install chart 'straiker-ch-sync': creates the grid.*
                             CDC replica tables in ClickHouse and syncs them every minute from the registry
                             Postgres DB (read-only role grid_cdc). Replaces the ClickPipes Postgres pipe.
  8c) platform-services   - (AWS data tier) install the vendored platform charts
                             (charts/platform-<svc>, overlay values-onprem.yaml) from the ECR mirror:
                             PLATFORM_SERVICES, default "foundation databridge portico api-gateway", plus registry and
                             grid with --data-layer (they need ClickHouse), plus connect and policy-consumer (controls enforcement;
                             creates the policy.turns topic and alerts through connect). connect's email delivery uses
                             SES: on by default, off with --dns-mode private (no SES grant, no From address).
  8d) ingest              - (AWS data tier) install chart 'straiker-ingest': Redpanda Connect
                             streams s6r.events / s6r.findings / platform.audit -> ClickHouse grid.* landing
                             tables (MSK SASL/IAM; rejects go to <topic>.dlq). Replaces the ClickPipes Kafka pipes.
                             Needs grid's migration to have created the tables (phase platform-services with grid).
  8e) verify-data-layer   - (AWS data tier) post-install checks, run before the app
                             charts: EFS CSI driver + models PVC Bound, ElastiCache PING over TLS,
                             Aurora sslmode=require (iris role), and no failed Jobs. Any FAIL blocks the run.
  9) ai-provider-secrets  - only when 'ascend' is selected. Writes whichever provider
                             credential(s) AI_PROVIDER_MODE needs into 'straiker-secrets'
                             (own-keys: OpenAI/Anthropic/xAI; bedrock: static AWS
                             credentials; trial-key: a Straiker-issued temporary virtual
                             key). The interactive prompting itself (plus, for bedrock,
                             the printed AWS CLI IAM guidance) already happened earlier,
                             in capture_install_config right after you picked the mode —
                             this phase just performs the kubectl write once the
                             cluster/Secret are guaranteed ready. These are actual
                             credential values, never written to ~/.straiker/install.json.
 9b) identity            - only with --identity keycloak: Keycloak (charts/straiker-identity) at <console>/auth,
                             database "keycloak" on Aurora, realm "straiker" (console client, password policy,
                             lockout, MFA, SMTP, the --sso-* provider, LDAP, the first admin) applied by a Job.
                             Writes the SSO hand-over sheet (~/.straiker/sso-handoff-<cluster>.md).
 10) straiker-core        - install/upgrade release 'straiker-core' (frontend, bifrost,
                             dex, caddy — its own standalone chart). Runs after
                             straiker-system since frontend connects to that chart's
                             postgres/opensearch directly.
 11) straiker-inference   - install/upgrade one release per GPU model the selected products
                             need (charts/straiker-inference — Defend's Argus v3 needs vision, wanda,
                             kev-agentic and kev-non-agentic, Ascend's iris needs thanos).
                             Each model is its own release (named 'inference-<model>'), so one
                             model's GPU-capacity problem doesn't block the others. Skipped
                             entirely if no selected product needs a model.
 12) straiker-argus-v3   - install/upgrade release 'argus-v3' (the Argus v3 engine, its
                             agent-config consumer and transcript compactor —
                             charts/straiker-argus-v3). Only with
                             --data-layer: it runs on MSK, ElastiCache, Secrets Manager and
                             the argus-sa Pod Identity role from aws-data. Fills the
                             <cluster>/argus/v3 secret from the gateway and platform keys.
 13) straiker-ascend     - install/upgrade release 'straiker-ascend' (iris automated
                             red-teaming engine — charts/straiker-ascend: control-plane,
                             probe-worker, probe-shadow, recon-worker, report-worker, adjustment-worker (single replica), and a
                             daily assessment-cleanup CronJob). Only when 'ascend' is
                             selected. Runs after straiker-core (shared Postgres via
                             straiker-system + frontend's admin-API callback), ai-provider-
                             secrets (trial-key's BIFROST_API_KEY), and straiker-inference
                             (needs inference-thanos).
 14) tailscale-operator   - only when --edge-type tailscale is selected. Installs the
                             third-party Tailscale Kubernetes operator Helm chart, using your
                             own OAuth client ID/secret (--tailscale-oauth-client-id/-secret)
                             — stored in 'straiker-secrets'. Exposes straiker-edge's Service
                             (mode 19 below) onto your tailnet at L3.
 15) edge-infra           - only when --edge-type alb, xalb, or tailscale is selected. Runs
                             terraform/aws/edge. For alb/xalb, unconditionally creates the AWS
                             Load Balancer Controller's IAM role (phase 17, alb-controller,
                             needs this either way) — no self-signed certificate for either
                             edge type, --alb-certificate-arn is required by default for both
                             (works regardless of which AWS account/DNS provider hosts the
                             domain's zone); --alb-route53/--xalb-route53 (opt-in, per edge
                             type) auto-issue a real ACM certificate via DNS validation
                             instead — xalb's additionally creates the ExternalDNS
                             controller's IAM role (phase 18) to keep its public DNS record
                             synced, which alb has no equivalent of (internal-only). For
                             tailscale, creates cert-manager's Route53 IAM role instead (phase
                             16 needs this) — no ALB controller IAM role in this mode.
                             Optionally (--alb-provision-bastion, alb only) a tiny
                             SSM-accessible EC2 bastion for pre-handoff verification.
 16) cert-manager         - only when --edge-type tailscale is selected. Installs
                             cert-manager via its Helm chart, using the IAM role phase 15
                             (edge-infra) created, through Pod Identity. straiker-edge (mode
                             19 below) supplies the ClusterIssuer/Certificate that request a
                             real Let's Encrypt certificate for --custom-domain via Route53
                             DNS-01 — this phase only installs the controller/CRDs.
 17) alb-controller       - only when --edge-type alb or xalb is selected. Installs the AWS
                             Load Balancer Controller via its Helm chart, using the IAM role
                             phase 15 (edge-infra) created, through Pod Identity. Skips if
                             an 'alb' IngressClass already exists (ours from a prior run, or
                             a pre-existing controller on this cluster). Provides the 'alb'
                             IngressClass straiker-edge's Ingress (mode 19 below) needs.
 18) external-dns         - only when --edge-type xalb is selected with --xalb-route53.
                             Installs ExternalDNS via its Helm chart, using the IAM
                             role phase 15 (edge-infra) created, through Pod Identity, so the
                             app hostnames stay pointed at the ALB automatically. Skips if an
                             'external-dns' Deployment already exists (ours from a prior run,
                             or a pre-existing one).
 19) straiker-edge        - install/upgrade release 'straiker-edge' (charts/straiker-edge).
                             Always runs, in one of five edgeType modes (chosen via
                             --edge-type, prompted first if omitted): none (default) —
                             installs nothing, bring your own ingress/LoadBalancer;
                             internal — thin TLS edge (Caddy) routing app.<appDomain> to
                             straiker-core's frontend and ascend.<appDomain> to
                             straiker-ascend's control plane; tailscale — same
                             Caddy, but with a real cert-manager certificate for
                             --custom-domain and its Service exposed onto the tailnet at L3
                             via the operator installed in phase 14; alb — one Ingress
                             covering all routes via host-based rules, backed by a single
                             internal AWS Application Load Balancer through the AWS Load
                             Balancer Controller installed in phase 17; xalb — same as alb
                             but internet-facing, sharing an ALB with other Ingresses via
                             IngressGroup, always backed by the real certificate phase 15
                             issued.
 20) observability        - EKS only. Runs terraform/aws/observability: the Amazon CloudWatch
                             Observability add-on (Container Insights metrics incl. GPUs, and
                             every container's logs in /aws/containerinsights/<cluster>/*,
                             30-day retention; Application Signals off), CloudWatch alarms
                             (failed nodes, node CPU/memory, edge ALB 5xx, Aurora CPU and
                             capacity) and the SNS topic <cluster>-alarms. --alarm-email
                             subscribes addresses to it.

Notes:
  - If a phase preflight is not met, the installer marks that phase BLOCKED and exits cleanly.
  - Re-run the same command after fixing prerequisites.
  - straiker-system always auto-fills clusterName (captured/auto-detected up
    front, regardless of --install-eks). eks.nodeRole is auto-filled from Terraform
    outputs when eks-cluster provisioned the cluster itself, or otherwise detected
    from an existing EC2NodeClass on a bring-your-own cluster; --values can still
    override it explicitly if neither applies or picks the wrong one.
EOF
}

# Rough, illustrative on-demand list-price ballpark only -- not a quote.
# Region, reserved/spot/committed-use pricing, data transfer, storage IOPS,
# and NAT data-processing charges are NOT modeled; check the AWS/GCP pricing
# calculators for authoritative numbers. Every rate below is a single
# hardcoded approximation (roughly us-east-1 / us-central1, as of this
# writing) precisely because "rough" is the point -- this exists to give a
# ballpark before an install, not to replace a real cost tool.
show_cost_estimate() {
  local hours_per_month=730

  local models=()
  local model_line
  while IFS= read -r model_line; do
    [[ -n "${model_line}" ]] && models+=("${model_line}")
  done < <(inference_models_for_products)
  # One GPU per replica, 2 replicas per model (charts/straiker-inference replicas): what the production profile needs.
  local gpu_node_count=$(( ${#models[@]} * 2 ))

  # Same 1/2/3 progression as terraform/aws/eks's system_node_sizing and
  # terraform/gcp/gke's zone_count locals -- both the AZ/zone count and the
  # system node count track provision_strategy identically in this
  # installer's actual terraform, so one variable covers both here.
  local az_or_zone_count
  case "${PROVISION_STRATEGY}" in
    min) az_or_zone_count=1 ;;
    max) az_or_zone_count=3 ;;
    *)   az_or_zone_count=2 ;;
  esac

  echo ""
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo " Rough monthly cost estimate — NOT A QUOTE"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo " cloud_provider=${CLOUD_PROVIDER} products=${PRODUCTS_OPT} provision_strategy=${PROVISION_STRATEGY}"
  echo " install_eks=${INSTALL_EKS} (bring-your-own-cluster costs aren't ours to estimate)"
  if [[ -n "${VPC_ID}" ]]; then
    echo " vpc_id=${VPC_ID} (bring-your-own-VPC — NAT gateway/data-transfer costs on your existing VPC aren't estimated here; only the EKS control plane + node group lines below apply)"
  fi
  echo ""

  local total=0
  local line_cost

  if [[ "${INSTALL_EKS}" == true ]]; then
    if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
      # GKE: flat $0.10/hr cluster management fee for both zonal and
      # regional -- except one zonal cluster per billing account is free,
      # which this doesn't try to detect (shows the paid-tier number).
      line_cost="$(awk -v h="${hours_per_month}" 'BEGIN { printf "%.2f", 0.10 * h }')"
      echo " GKE control plane (mgmt fee, zonal-free-tier not detected): \$${line_cost}/mo"
      total="$(awk -v t="${total}" -v l="${line_cost}" 'BEGIN { printf "%.2f", t + l }')"

      line_cost="$(awk -v n="${az_or_zone_count}" -v h="${hours_per_month}" 'BEGIN { printf "%.2f", n * 0.134 * h }')"
      echo " System node pool (${az_or_zone_count}x e2-standard-4): \$${line_cost}/mo"
      total="$(awk -v t="${total}" -v l="${line_cost}" 'BEGIN { printf "%.2f", t + l }')"

      echo " Cloud NAT: usage-based (per-GB processed) — not modeled here"
    else
      line_cost="$(awk -v h="${hours_per_month}" 'BEGIN { printf "%.2f", 0.10 * h }')"
      echo " EKS control plane (flat fee): \$${line_cost}/mo"
      total="$(awk -v t="${total}" -v l="${line_cost}" 'BEGIN { printf "%.2f", t + l }')"

      line_cost="$(awk -v n="${az_or_zone_count}" -v h="${hours_per_month}" 'BEGIN { printf "%.2f", n * 0.096 * h }')"
      echo " System node group (${az_or_zone_count}x m5.large): \$${line_cost}/mo"
      total="$(awk -v t="${total}" -v l="${line_cost}" 'BEGIN { printf "%.2f", t + l }')"

      # 1 NAT gateway under min (see terraform/aws/eks's single_nat_gateway),
      # one per AZ otherwise. Base hourly charge only -- excludes per-GB data
      # processing. Only applies in create-mode -- bring-your-own-VPC (see
      # vpc_id above) creates no NAT gateway at all; the customer's supplied
      # subnets are expected to already have their own outbound routing.
      if [[ -z "${VPC_ID}" ]]; then
        local nat_count=1
        [[ "${PROVISION_STRATEGY}" != "min" ]] && nat_count="${az_or_zone_count}"
        # --single-nat-gateway overrides provision_strategy's NAT count (see
        # terraform/aws/eks's single_nat_gateway variable).
        [[ "${SINGLE_NAT_GATEWAY}" == "true" ]] && nat_count=1
        line_cost="$(awk -v n="${nat_count}" -v h="${hours_per_month}" 'BEGIN { printf "%.2f", n * 0.045 * h }')"
        echo " NAT gateway (${nat_count}x, base charge only, excludes data processing): \$${line_cost}/mo"
        total="$(awk -v t="${total}" -v l="${line_cost}" 'BEGIN { printf "%.2f", t + l }')"
      fi
    fi
    echo ""
  fi

  if [[ "${gpu_node_count}" -gt 0 ]]; then
    if [[ "${CLOUD_PROVIDER}" != "gke" && "$(gpu_fleet)" == "p4d" ]]; then
      # Customer (packed) fleet, one server per GPU on the chosen instance type. Rate: us-east-1 on-demand list price,
      # only for types we actually have a figure for; otherwise the node count is shown with no $/hour guess.
      local packed_itype packed_nodes packed_max packed_rate packed_max_cost
      packed_itype="$(gpu_instance_type)"
      packed_nodes="$(p4d_nodes_for "${gpu_node_count}")"
      packed_max="$(get_metadata "gpu_max_nodes")"
      packed_max="${packed_max:-4}"
      case "${packed_itype}" in
        p4d.24xlarge) packed_rate=32.77 ;;
        g6e.12xlarge) packed_rate=10.49 ;;
        g6e.4xlarge) packed_rate=3.00 ;;
        g6e.2xlarge) packed_rate=2.24 ;;
        g6e.xlarge) packed_rate=1.86 ;;
        *) packed_rate="" ;;
      esac
      if [[ -n "${packed_rate}" ]]; then
        line_cost="$(awk -v n="${packed_nodes}" -v h="${hours_per_month}" -v r="${packed_rate}" 'BEGIN { printf "%.2f", n * r * h }')"
        packed_max_cost="$(awk -v n="${packed_max}" -v h="${hours_per_month}" -v r="${packed_rate}" 'BEGIN { printf "%.2f", n * r * h }')"
        echo " GPU inference nodes (${packed_nodes}x ${packed_itype} at ~\$${packed_rate}/h, ${gpu_node_count} model servers = 2 replicas of each of: ${models[*]}): \$${line_cost}/mo (\$${packed_max_cost}/mo at the pool's ${packed_max}-node maximum)"
      else
        echo " GPU inference nodes (${packed_nodes}x ${packed_itype}, ${gpu_node_count} model servers = 2 replicas of each of: ${models[*]}): check the AWS pricing calculator for this instance type (pool grows to ${packed_max} nodes)"
      fi
    else
      # per-model fleet: one 24 GB-class GPU node per model server (thanos on g6e costs more).
      line_cost="$(awk -v n="${gpu_node_count}" -v h="${hours_per_month}" 'BEGIN { printf "%.2f", n * 1.006 * h }')"
      echo " GPU inference nodes (${gpu_node_count}x 24 GB-class GPU at ~\$1.01/h, 2 replicas of each of: ${models[*]}): \$${line_cost}/mo"
    fi
    total="$(awk -v t="${total}" -v l="${line_cost}" 'BEGIN { printf "%.2f", t + l }')"
    echo ""
  else
    echo " No GPU inference models needed for products '${PRODUCTS_OPT}'."
    echo ""
  fi

  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo " Estimated total: ~\$${total}/mo (compute only — see caveats above)"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
}

is_valid_phase() {
  local wanted=$1
  local phase
  for phase in "${ALL_PHASES[@]}"; do
    if [[ "${phase}" == "${wanted}" ]]; then
      return 0
    fi
  done
  return 1
}

build_phase_list() {
  RUN_PHASES=()
  local phase

  if [[ -n "${SELECT_PHASE}" && -n "${START_PHASE}" ]]; then
    echo "ERROR: --phase and --from-phase cannot be used together." >&2
    exit 1
  fi

  if [[ -n "${SELECT_PHASE}" ]]; then
    # Comma-separated so tightly-coupled phases (e.g. aws-artifacts,
    # artifacts-sync — the latter needs the former's outputs) can be retried
    # in one command instead of two, without forcing every later phase to
    # also re-run the way --from-phase --rerun-phase would.
    local IFS=','
    local requested=(${SELECT_PHASE})
    unset IFS
    local p
    for p in "${requested[@]}"; do
      if ! is_valid_phase "${p}"; then
        echo "ERROR: unknown phase '${p}'." >&2
        exit 1
      fi
      RUN_PHASES+=("${p}")
    done
    return
  fi

  if [[ -n "${START_PHASE}" ]]; then
    if ! is_valid_phase "${START_PHASE}"; then
      echo "ERROR: unknown phase '${START_PHASE}'." >&2
      exit 1
    fi
    local started=false
    for phase in "${ALL_PHASES[@]}"; do
      if [[ "${phase}" == "${START_PHASE}" ]]; then
        started=true
      fi
      if [[ "${started}" == true ]]; then
        RUN_PHASES+=("${phase}")
      fi
    done
    return
  fi

  RUN_PHASES=("${ALL_PHASES[@]}")
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --plan)
        PLAN_ONLY=true
        shift
        ;;
      --status)
        STATUS_ONLY=true
        shift
        ;;
      --update-alb-certificate)
        UPDATE_ALB_CERTIFICATE=true
        shift
        ;;
      --check-dns)
        CHECK_DNS=true
        shift
        ;;
      --alb-cert-file)
        ALB_CERT_FILE=${2:-}
        shift 2
        ;;
      --alb-key-file)
        ALB_KEY_FILE=${2:-}
        shift 2
        ;;
      --alb-chain-file)
        ALB_CHAIN_FILE=${2:-}
        shift 2
        ;;
      --phase)
        SELECT_PHASE=${2:-}
        shift 2
        ;;
      --from-phase)
        START_PHASE=${2:-}
        shift 2
        ;;
      --rerun-phase)
        FORCE_RERUN=true
        shift
        ;;
      --install-eks)
        INSTALL_EKS=true
        INSTALL_EKS_EXPLICIT=true
        shift
        ;;
      --data-layer)
        DATA_LAYER=true
        shift
        ;;
      --install-tofu)
        INSTALL_TOFU=true
        shift
        ;;
      --yes)
        AUTO_YES=true
        shift
        ;;
      --cloud-provider)
        CLOUD_PROVIDER=${2:-}
        if [[ "${CLOUD_PROVIDER}" != "aws" && "${CLOUD_PROVIDER}" != "gke" ]]; then
          echo "ERROR: --cloud-provider must be 'aws' or 'gke', got '${CLOUD_PROVIDER}'." >&2
          exit 1
        fi
        shift 2
        ;;
      --provision-strategy)
        PROVISION_STRATEGY=${2:-}
        if [[ "${PROVISION_STRATEGY}" != "min" && "${PROVISION_STRATEGY}" != "ha" && "${PROVISION_STRATEGY}" != "max" ]]; then
          echo "ERROR: --provision-strategy must be 'min', 'ha', or 'max', got '${PROVISION_STRATEGY}'." >&2
          exit 1
        fi
        PROVISION_STRATEGY_EXPLICIT=true
        shift 2
        ;;
      --private-api-endpoint)
        CLUSTER_PUBLIC_ACCESS=false
        CLUSTER_ENDPOINT_EXPLICIT=true
        shift
        ;;
      --api-public-cidrs)
        CLUSTER_PUBLIC_ACCESS_CIDRS=${2:-}
        CLUSTER_ENDPOINT_EXPLICIT=true
        shift 2
        ;;
      --api-allowed-cidrs)
        CLUSTER_API_ALLOWED_CIDRS=${2:-}
        CLUSTER_ENDPOINT_EXPLICIT=true
        shift 2
        ;;
      --single-nat-gateway)
        SINGLE_NAT_GATEWAY=true
        SINGLE_NAT_GATEWAY_EXPLICIT=true
        shift
        ;;
      --vpc-id)
        VPC_ID=${2:-}
        shift 2
        ;;
      --private-subnet-ids)
        PRIVATE_SUBNET_IDS=${2:-}
        shift 2
        ;;
      --public-subnet-ids)
        PUBLIC_SUBNET_IDS=${2:-}
        shift 2
        ;;
      --vpc-cidr)
        VPC_CIDR=${2:-}
        shift 2
        ;;
      --aws-region)
        AWS_REGION=${2:-}
        shift 2
        ;;
      --aws-profile)
        AWS_PROFILE_OPT=${2:-}
        shift 2
        ;;
      --gcp-region)
        GCP_REGION=${2:-}
        shift 2
        ;;
      --gcp-project)
        GCP_PROJECT_OPT=${2:-}
        shift 2
        ;;
      --tf-prefix)
        TF_PREFIX=${2:-}
        TF_PREFIX_EXPLICIT=true
        shift 2
        ;;
      --cluster-name)
        CLUSTER_NAME=${2:-}
        shift 2
        ;;
      --namespace)
        INFRA_NAMESPACE=${2:-}
        shift 2
        ;;
      --repo-name)
        HELM_REPO_NAME=${2:-}
        shift 2
        ;;
      --repo-url)
        HELM_REPO_URL=${2:-}
        shift 2
        ;;
      --chart-version)
        CHART_VERSION=${2:-}
        shift 2
        ;;
      --values)
        VALUES_FILES+=("${2:-}")
        shift 2
        ;;
      --alarm-email)
        ALARM_EMAILS="${ALARM_EMAILS:+${ALARM_EMAILS},}${2:-}"
        shift 2
        ;;
      --vpc-flow-logs)
        ENABLE_VPC_FLOW_LOGS=true
        shift
        ;;
      --flow-logs-traffic)
        FLOW_LOGS_TRAFFIC=${2:-}
        shift 2
        ;;
      --cloudtrail)
        ENABLE_CLOUDTRAIL=true
        shift
        ;;
      --cloudtrail-multi-region)
        CLOUDTRAIL_MULTI_REGION=true
        shift
        ;;
      --kms-layout)
        KMS_LAYOUT=${2:-}
        shift 2
        ;;
      --charts-from-ecr)
        CHARTS_FROM_ECR=true
        shift
        ;;
      --release-dir)
        RELEASE_DIR=${2:-}
        shift 2
        ;;
      --airgapped)
        AIRGAPPED=true
        shift
        ;;
      --vpc-endpoint-extra)
        VPC_ENDPOINT_EXTRA=${2:-}
        if [[ ! "${VPC_ENDPOINT_EXTRA}" =~ ^[a-z0-9.,-]+$ ]]; then
          echo "ERROR: --vpc-endpoint-extra takes service names (the part after com.amazonaws.<region>.), comma separated, got '${2:-}'." >&2
          exit 2
        fi
        shift 2
        ;;
      --vpc-endpoints)
        VPC_ENDPOINTS=${2:-}
        VPC_ENDPOINTS_EXPLICIT=true
        if [[ "${VPC_ENDPOINTS}" != "create" && "${VPC_ENDPOINTS}" != "existing" && "${VPC_ENDPOINTS}" != "none" ]]; then
          echo "ERROR: --vpc-endpoints must be 'create', 'existing' or 'none', got '${VPC_ENDPOINTS}'." >&2
          exit 2
        fi
        shift 2
        ;;
      --otel)
        ENABLE_OTEL=true
        shift
        ;;
      --aurora-layout)
        AURORA_LAYOUT=${2:-}
        shift 2
        ;;
      --bifrost-postgres)
        BIFROST_POSTGRES=true
        shift
        ;;
      --ascend-adjustment-worker)
        ASCEND_ADJUSTMENT_WORKER=true
        shift
        ;;
      --encrypt-node-volumes)
        ENCRYPT_NODE_VOLUMES=true
        shift
        ;;
      --saas-auth)
        SAAS_AUTH=true
        shift
        ;;
      --cognito-lambda-zip)
        COGNITO_LAMBDA_ZIP=${2:-}
        shift 2
        ;;
      --no-saas-auth)
        NO_SAAS_AUTH=true
        shift
        ;;
      --saas-auth-skip-admin-check)
        SAAS_AUTH_SKIP_ADMIN_CHECK=true
        shift
        ;;
      --no-iris-grader-mint)
        NO_IRIS_GRADER_MINT=true
        shift
        ;;
      --admin-email)
        ADMIN_EMAIL=${2:-}
        shift 2
        ;;
      --reset-admin-password)
        RESET_ADMIN_PASSWORD=true
        shift
        ;;
      --defend-engine)
        case "${2:-}" in
          v3) ;;
          v1)
            echo "ERROR: Argus v1 was removed from on-prem: Argus v3 is the only detection engine (it runs on the AWS data tier)." >&2
            exit 2
            ;;
          *)
            echo "ERROR: --defend-engine takes v3 (and is ignored): got '${2:-}'." >&2
            exit 2
            ;;
        esac
        shift 2
        ;;
      --inference-profile)
        INFERENCE_PROFILE=${2:-}
        shift 2
        ;;
      --gpu-fleet)
        GPU_FLEET=${2:-}
        shift 2
        ;;
      --gpu-instance-type)
        GPU_INSTANCE_TYPE=${2:-}
        shift 2
        ;;
      --gpu-max-nodes)
        GPU_MAX_NODES=${2:-}
        shift 2
        ;;
      --gpu-capacity-reservation)
        GPU_CAPACITY_RESERVATION=${2:-}
        shift 2
        ;;
      --availability-zones)
        AVAILABILITY_ZONES_OPT=${2:-}
        shift 2
        ;;
      --inference-mode)
        INFERENCE_MODE=${2:-}
        shift 2
        ;;
      --inference-models)
        INFERENCE_MODELS=${2:-}
        shift 2
        ;;
      --enable-models)
        ENABLE_MODELS=${2:-}
        shift 2
        ;;
      --disable-models)
        DISABLE_MODELS=${2:-}
        shift 2
        ;;
      --pathfinder)
        PATHFINDER=true
        shift
        ;;
      --bridge-exposure)
        BRIDGE_EXPOSURE=${2:-}
        shift 2
        ;;
      --bridge-cert-arn)
        BRIDGE_CERT_ARN=${2:-}
        shift 2
        ;;
      --bridge-domain)
        BRIDGE_DOMAIN=${2:-}
        shift 2
        ;;
      --bridge-allowed-cidrs)
        BRIDGE_ALLOWED_CIDRS=${2:-}
        shift 2
        ;;
      --surveyor)
        SURVEYOR=true
        shift
        ;;
      --gateway-exposure)
        GATEWAY_EXPOSURE=${2:-}
        shift 2
        ;;
      --gateway-cert-arn)
        GATEWAY_CERT_ARN=${2:-}
        shift 2
        ;;
      --gateway-domain)
        GATEWAY_DOMAIN=${2:-}
        shift 2
        ;;
      --gateway-zone-id)
        GATEWAY_ZONE_ID=${2:-}
        shift 2
        ;;
      --gateway-allowed-cidrs)
        GATEWAY_ALLOWED_CIDRS=${2:-}
        shift 2
        ;;
      --sso-type)
        SSO_TYPE=${2:-}
        shift 2
        ;;
      --sso-name)
        SSO_NAME=${2:-}
        shift 2
        ;;
      --sso-saml-metadata-url)
        SSO_SAML_METADATA_URL=${2:-}
        shift 2
        ;;
      --sso-saml-metadata-file)
        SSO_SAML_METADATA_FILE=${2:-}
        shift 2
        ;;
      --sso-oidc-issuer)
        SSO_OIDC_ISSUER=${2:-}
        shift 2
        ;;
      --sso-client-id | --sso-oidc-client-id)
        SSO_CLIENT_ID=${2:-}
        shift 2
        ;;
      --sso-email-claim)
        SSO_EMAIL_CLAIM=${2:-}
        shift 2
        ;;
      --sso-domains)
        SSO_DOMAINS=${2:-}
        shift 2
        ;;
      --sso-tenant-id)
        SSO_TENANT_ID=${2:-}
        shift 2
        ;;
      --identity)
        IDENTITY=${2:-}
        shift 2
        ;;
      --smtp-host)
        SMTP_HOST=${2:-}
        shift 2
        ;;
      --smtp-port)
        SMTP_PORT=${2:-}
        shift 2
        ;;
      --smtp-from)
        SMTP_FROM=${2:-}
        shift 2
        ;;
      --smtp-tls)
        SMTP_TLS=${2:-}
        shift 2
        ;;
      --mfa)
        MFA_MODE=${2:-}
        shift 2
        ;;
      --password-policy)
        PASSWORD_POLICY=${2:-}
        shift 2
        ;;
      --ldap-url)
        LDAP_URL=${2:-}
        shift 2
        ;;
      --ldap-bind-dn)
        LDAP_BIND_DN=${2:-}
        shift 2
        ;;
      --ldap-users-dn)
        LDAP_USERS_DN=${2:-}
        shift 2
        ;;
      --ldap-vendor)
        LDAP_VENDOR=${2:-}
        shift 2
        ;;
      --ldap-user-filter)
        LDAP_USER_FILTER=${2:-}
        shift 2
        ;;
      --ldap-start-tls)
        LDAP_START_TLS=true
        shift
        ;;
      --sso-apple-team-id)
        SSO_APPLE_TEAM_ID=${2:-}
        shift 2
        ;;
      --sso-apple-key-id)
        SSO_APPLE_KEY_ID=${2:-}
        shift 2
        ;;
      --sso-apple-private-key-file)
        SSO_APPLE_PRIVATE_KEY_FILE=${2:-}
        shift 2
        ;;
      --allow-sso-change)
        ALLOW_SSO_CHANGE=true
        shift
        ;;
      --skip-sso-preflight)
        SKIP_SSO_PREFLIGHT=true
        shift
        ;;
      --skip-capacity-probe)
        SKIP_CAPACITY_PROBE=true
        shift
        ;;
      --gpu-zone-spread)
        GPU_ZONE_SPREAD=${2:-}
        shift 2
        ;;
      --no-gpu-zone-fallback)
        GPU_ZONE_FALLBACK=false
        shift
        ;;
      --production-sizing)
        PRODUCTION_SIZING=true
        shift
        ;;
      --rotate-admin-password)
        ROTATE_ADMIN_PASSWORD=true
        RESET_ADMIN_PASSWORD=true
        shift
        ;;
      --ses-domain)
        SES_DOMAIN=${2:-}
        shift 2
        ;;
      --ses-route53-zone-id)
        SES_ROUTE53_ZONE_ID=${2:-}
        shift 2
        ;;
      --ses-identity-arn)
        SES_IDENTITY_ARN=${2:-}
        shift 2
        ;;
      --ses-from)
        SES_FROM=${2:-}
        shift 2
        ;;
      --connect-oauth-redirect-url)
        CONNECT_OAUTH_REDIRECT_URL=${2:-}
        shift 2
        ;;
      --connect-oauth-return-url)
        CONNECT_OAUTH_RETURN_URL=${2:-}
        shift 2
        ;;
      --connect-oauth-state-secret-file)
        CONNECT_OAUTH_STATE_SECRET_FILE=${2:-}
        shift 2
        ;;
      --connect-oauth-use-existing-secret)
        CONNECT_OAUTH_USE_EXISTING_SECRET=true
        shift
        ;;
      --ses-configuration-set)
        SES_CONFIGURATION_SET=${2:-}
        shift 2
        ;;
      --straiker-customer-name)
        STRAIKER_CUSTOMER_NAME=${2:-}
        shift 2
        ;;
      --straiker-customer-key)
        STRAIKER_CUSTOMER_KEY=${2:-}
        shift 2
        ;;
      --products)
        PRODUCTS_OPT=${2:-}
        shift 2
        ;;
      --ai-provider-mode)
        AI_PROVIDER_MODE=${2:-}
        if [[ "${AI_PROVIDER_MODE}" != "own-keys" && "${AI_PROVIDER_MODE}" != "bedrock" && "${AI_PROVIDER_MODE}" != "trial-key" ]]; then
          echo "ERROR: --ai-provider-mode must be 'own-keys', 'bedrock', or 'trial-key', got '${AI_PROVIDER_MODE}'." >&2
          exit 1
        fi
        shift 2
        ;;
      --edge-type)
        EDGE_TYPE=${2:-}
        if [[ "${EDGE_TYPE}" != "internal" && "${EDGE_TYPE}" != "none" && "${EDGE_TYPE}" != "tailscale" && "${EDGE_TYPE}" != "alb" && "${EDGE_TYPE}" != "xalb" ]]; then
          echo "ERROR: --edge-type must be 'internal', 'none', 'tailscale', 'alb', or 'xalb', got '${2:-}'." >&2
          exit 1
        fi
        shift 2
        ;;
      --tailscale-oauth-client-id)
        TAILSCALE_OAUTH_CLIENT_ID=${2:-}
        shift 2
        ;;
      --tailscale-oauth-client-secret)
        TAILSCALE_OAUTH_CLIENT_SECRET=${2:-}
        shift 2
        ;;
      --tailscale-cluster-issuer-email)
        TAILSCALE_CLUSTER_ISSUER_EMAIL=${2:-}
        shift 2
        ;;
      --custom-domain)
        CUSTOM_ORIGIN_DOMAIN=${2:-}
        shift 2
        ;;
      --create-zone)
        CREATE_ZONE=true
        shift
        ;;
      --dns-mode)
        DNS_MODE=${2:-}
        if [[ "${DNS_MODE}" != "public" && "${DNS_MODE}" != "private" ]]; then
          echo "ERROR: --dns-mode must be 'public' or 'private' (got '${DNS_MODE}')." >&2
          exit 1
        fi
        shift 2
        ;;
      --private-zone-id)
        PRIVATE_ZONE_ID=${2:-}
        shift 2
        ;;
      --bedrock-vpc-endpoint)
        BEDROCK_VPC_ENDPOINT=true
        shift
        ;;
      --ca-bundle-file)
        CA_BUNDLE_FILE=${2:-}
        shift 2
        ;;
      --alb-certificate-arn)
        ALB_CERTIFICATE_ARN=${2:-}
        shift 2
        ;;
      --alb-provision-bastion)
        ALB_PROVISION_BASTION=true
        shift
        ;;
      --alb-subnets)
        ALB_SUBNETS=${2:-}
        shift 2
        ;;
      --alb-route53)
        ALB_ROUTE53_AUTOMATION=true
        shift
        ;;
      --xalb-route53)
        XALB_ROUTE53_AUTOMATION=true
        shift
        ;;
      --waf-rate-limit)
        WAF_RATE_LIMIT=${2:-}
        if [[ ! "${WAF_RATE_LIMIT}" =~ ^[0-9]+$ ]]; then
          echo "ERROR: --waf-rate-limit must be a whole number (0 = no rate rule), got '${2:-}'." >&2
          exit 1
        fi
        shift 2
        ;;
      --internal-lb-source-ranges)
        INTERNAL_LB_SOURCE_RANGES=${2:-}
        shift 2
        ;;
      --timeout)
        HELM_TIMEOUT=${2:-}
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        echo "ERROR: unknown option '$1'." >&2
        usage >&2
        exit 1
        ;;
    esac
  done

  # --airgapped: apply what it implies (identity, DNS mode, AI provider, private API endpoint ...) before the checks below see them.
  airgap_apply_defaults || exit 1

  # Bring-your-own-VPC: --vpc-id and --private-subnet-ids must be given together or not at all — a partial set almost
  # certainly means a typo'd/forgotten flag, not a deliberate half-BYO configuration. --public-subnet-ids is optional: leave
  # it out for a VPC with private subnets only (internal load balancers need no public subnet).
  if [[ -n "${VPC_ID}" || -n "${PRIVATE_SUBNET_IDS}" || -n "${PUBLIC_SUBNET_IDS}" ]]; then
    if [[ -z "${VPC_ID}" || -z "${PRIVATE_SUBNET_IDS}" ]]; then
      echo "ERROR: --vpc-id and --private-subnet-ids must be given together (--public-subnet-ids is optional), or none of them." >&2
      exit 1
    fi
  fi

  # --dns-mode private: the options that only make sense together. Checked here, before anything is built.
  if [[ "${DNS_MODE}" == "private" ]]; then
    if [[ -n "${EDGE_TYPE}" && "${EDGE_TYPE}" != "alb" ]]; then
      echo "ERROR: --dns-mode private needs --edge-type alb (an internal load balancer), not '${EDGE_TYPE}'." >&2
      exit 1
    fi
    EDGE_TYPE="alb"
    if [[ "${ALB_ROUTE53_AUTOMATION}" == "true" || "${XALB_ROUTE53_AUTOMATION}" == "true" ]]; then
      echo "ERROR: --alb-route53/--xalb-route53 cannot be used with --dns-mode private: they request a public ACM certificate, and a public CA cannot validate a private name. Import your own certificate and pass --alb-certificate-arn." >&2
      exit 1
    fi
    if [[ -n "${CREATE_ZONE}" && -n "${PRIVATE_ZONE_ID}" ]]; then
      echo "ERROR: --create-zone and --private-zone-id are alternatives (a new private zone, or an existing one): pass only one." >&2
      exit 1
    fi
    if [[ -n "${GATEWAY_EXPOSURE}" && "${GATEWAY_EXPOSURE}" == "public" ]]; then
      echo "ERROR: --dns-mode private has no public endpoint: use --gateway-exposure internal (the default in this mode) or none." >&2
      exit 1
    fi
  elif [[ -n "${PRIVATE_ZONE_ID}" ]]; then
    echo "ERROR: --private-zone-id only applies with --dns-mode private." >&2
    exit 1
  fi

  # --vpc-cidr: the range of the NEW VPC. A private IPv4 /16 (or /17): the installer cuts /24 (/25) subnets out of it.
  if [[ -n "${VPC_CIDR}" ]]; then
    if [[ -n "${VPC_ID}" ]]; then
      echo "ERROR: --vpc-cidr cannot be combined with --vpc-id: your own VPC keeps its own address range." >&2
      exit 1
    fi
    if ! python3 - "${VPC_CIDR}" <<'PYEOF'
import ipaddress, sys
try:
    n = ipaddress.ip_network(sys.argv[1], strict=True)
except ValueError as e:
    print(f"ERROR: --vpc-cidr '{sys.argv[1]}' is not a valid network address ({e}); use e.g. 10.50.0.0/16.", file=sys.stderr); sys.exit(1)
if n.version != 4 or n.prefixlen not in (16, 17):
    print(f"ERROR: --vpc-cidr must be an IPv4 /16 (recommended) or /17, got '{sys.argv[1]}'.", file=sys.stderr); sys.exit(1)
if not any(n.subnet_of(ipaddress.ip_network(r)) for r in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")):
    print(f"ERROR: --vpc-cidr '{sys.argv[1]}' is not in a private range (10.0.0.0/8, 172.16.0.0/12 or 192.168.0.0/16).", file=sys.stderr); sys.exit(1)
PYEOF
    then
      exit 1
    fi
  fi
}

on_error() {
  local code=$?
  local line=$1
  local message="Failed in phase '${CURRENT_PHASE}' near line ${line}."
  if [[ -n "${CURRENT_PHASE}" ]]; then
    set_phase_status "${CURRENT_PHASE}" "failed" "${message}"
  fi
  set_install_status "failed" "${message}"
  echo "ERROR: ${message}" >&2
  exit "${code}"
}

# ERR only fires on command failures under set -e — it does NOT fire on signals.
# If the session/connection dies mid-phase (e.g. a CloudShell session timing out
# mid `tofu apply`), this is what keeps the phase from being left at a stale
# "in_progress" that a naive re-run might treat as ambiguous.
on_interrupt() {
  local message="Interrupted in phase '${CURRENT_PHASE}' (signal received; the underlying tofu/helm command may have kept running server-side — verify directly before assuming nothing happened)."
  if [[ -n "${CURRENT_PHASE}" ]]; then
    set_phase_status "${CURRENT_PHASE}" "failed" "${message}"
  fi
  set_install_status "failed" "${message}"
  echo "ERROR: ${message}" >&2
  exit 130
}

# After a failed Helm command (typically `--wait` ending in "context deadline exceeded"): say which pods are not running and why.
# Without this the operator sees only the timeout and has to run kubectl to find, for example, "untolerated taint(s)". Best effort:
# never fails, and prints nothing when kubectl cannot reach the cluster or every pod is fine.
report_stuck_pods() {
  command -v kubectl >/dev/null 2>&1 || return 0
  local not_ready ns pod status line msg shown=0
  not_ready="$(kubectl --request-timeout=15s get pods -A --no-headers 2>/dev/null \
    | awk '$4 != "Running" && $4 != "Completed" && $4 != "Succeeded" { print $1, $2, $4 }' | head -10 || true)"
  [[ -n "${not_ready}" ]] || return 0
  echo "       Pods that are not running (the failed Helm step was most likely waiting for these):" >&2
  while read -r ns pod status; do
    [[ -n "${pod}" ]] || continue
    line="${ns}/${pod}: ${status}"
    msg="$(kubectl --request-timeout=15s get events -n "${ns}" --field-selector "involvedObject.name=${pod}" \
      -o jsonpath='{range .items[*]}{.message}{"\n"}{end}' 2>/dev/null | tail -1 || true)"
    [[ -z "${msg}" ]] || line="${line} - ${msg}"
    echo "         ${line}" >&2
    if [[ "${msg}" == *"untolerated taint"* && ${shown} -eq 0 ]]; then
      echo "         Every node has a taint this pod does not tolerate (the system nodes carry CriticalAddonsOnly): the chart needs a toleration." >&2
      shown=1
    fi
  done <<<"${not_ready}"
  return 0
}

# EXIT handler: a command that fails under `set -e` ends the installer with no message and leaves its phase "in_progress" (seen on
# the first clean install: a ConfigMap read in platform-services). Name the failing command and function, and mark the phase
# failed so state, --status and the wrapper show it. Phases that already recorded blocked/failed, interrupts and clean exits are
# left alone (the EXIT trap only runs in the main shell, not in command substitutions).
on_exit_report() {
  local rc=$? cmd="${BASH_COMMAND}" fn="${FUNCNAME[1]:-main}"
  trap - EXIT
  [[ ${rc} -ne 0 && -n "${CURRENT_PHASE:-}" ]] || return 0
  [[ "$(get_phase_status "${CURRENT_PHASE}" 2>/dev/null || true)" == "in_progress" ]] || return 0
  local message="Phase '${CURRENT_PHASE}' stopped unexpectedly (exit ${rc}) in ${fn}: ${cmd}"
  set_phase_status "${CURRENT_PHASE}" "failed" "${message}" 2>/dev/null || true
  set_install_status "failed" "${message}" 2>/dev/null || true
  echo "ERROR: ${message}" >&2
  [[ "${cmd}" == *helm* ]] && report_stuck_pods
  echo "       Re-run the same command after fixing this; the phase starts again from its beginning." >&2
  return 0
}

mark_phase_blocked() {
  local message=$1
  set_phase_status "${CURRENT_PHASE}" "blocked" "${message}"
  set_install_status "blocked" "${message}"
  INSTALL_BLOCKED=true
  BLOCK_MESSAGE="${message}"
  log "Phase '${CURRENT_PHASE}' blocked: ${message}"
}

require_terraform_dir() {
  local dir=$1
  if [[ ! -d "${dir}" ]]; then
    mark_phase_blocked "Terraform config not found at '${dir}'. This requires a full clone of straiker-ai/onprem-installer (the installer bundle includes it automatically)."
    return 1
  fi
  return 0
}

# Copies the .tf sources plus any static .json assets they reference via
# file() (e.g. terraform/aws/edge's alb_controller_iam_policy.json) into the
# /tmp work dir, leaving .terraform/, backend.tf, terraform.auto.tfvars, and
# any state already there untouched — so re-running a phase doesn't
# re-download providers or lose local state. The .json copy is best-effort
# (suppressed error) since most modules don't have any.
sync_terraform_workdir() {
  local src=$1 dest=$2
  mkdir -p "${dest}"
  cp -f "${src}"/*.tf "${dest}/"
  cp -f "${src}"/*.json "${dest}/" 2>/dev/null || true
}

# ---- One Terraform state per cluster ----
# The state bucket is named by --tf-prefix, region and account, and its keys are fixed: a second cluster with the same prefix in the
# same account and region would read the first one's state, and its apply would replace that cluster's resources. The owner is
# read from the state itself (the EKS state's cluster_name output, else the data tier's "project" tag); a state with no resources
# left (destroyed) has no owner.
tf_state_owner() {
  local bucket=$1 key owner
  for key in ${2:-s6r-onprem/terraform.tfstate s6r-onprem/data.tfstate}; do
    owner="$(aws s3 cp "s3://${bucket}/${key}" - 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
res = [r for r in d.get("resources", []) if r.get("mode") == "managed" and r.get("instances")]
if not res:
    sys.exit(0)
o = ((d.get("outputs") or {}).get("cluster_name") or {}).get("value")
if o:
    print(o); sys.exit(0)
for r in res:
    for i in r["instances"]:
        a = i.get("attributes") or {}
        t = a.get("tags_all") or a.get("tags") or {}
        if isinstance(t, dict) and t.get("project"):
            print(t["project"]); sys.exit(0)
' 2>/dev/null || true)"
    if [[ -n "${owner}" ]]; then printf '%s' "${owner}"; return 0; fi
  done
}

# Blocks the phase when the state bucket already holds another cluster.
tf_state_guard() {
  local bucket=$1 owner
  [[ -n "${bucket}" ]] || return 0
  local key
  for key in s6r-onprem/terraform.tfstate s6r-onprem/data.tfstate s6r-onprem/edge.tfstate s6r-onprem/observability.tfstate; do
    owner="$(tf_state_owner "${bucket}" "${key}")"
    [[ -z "${owner}" || "${owner}" == "${CLUSTER_NAME}" ]] || break
  done
  if [[ -n "${owner}" && "${owner}" != "${CLUSTER_NAME}" ]]; then
    mark_phase_blocked "The Terraform state bucket ${bucket} already holds cluster '${owner}' (same --tf-prefix '${TF_PREFIX}', account and region). Using it for '${CLUSTER_NAME}' would make Terraform replace that cluster's resources. Give this install its own --tf-prefix (for example --tf-prefix ${CLUSTER_NAME}) and start it with a new state file."
    return 1
  fi
}

write_eks_backend_config() {
  local bucket_name=$1
  cat > "${EKS_DIR}/backend.tf" <<EOF
# Generated by scripts/install-straiker.sh — safe to delete between runs.
terraform {
  backend "s3" {
    bucket       = "${bucket_name}"
    key          = "s6r-onprem/terraform.tfstate"
    region       = "${AWS_REGION}"
    encrypt      = true
    use_lockfile = true
  }
}
EOF
}

write_gke_backend_config() {
  local bucket_name=$1
  local dir=$2
  local key=$3
  cat > "${dir}/backend.tf" <<EOF
# Generated by scripts/install-straiker.sh — safe to delete between runs.
terraform {
  backend "gcs" {
    bucket = "${bucket_name}"
    prefix = "s6r-onprem/${key}"
  }
}
EOF
}

write_artifacts_backend_config() {
  local bucket_name=$1
  cat > "${ARTIFACTS_DIR}/backend.tf" <<EOF
# Generated by scripts/install-straiker.sh — safe to delete between runs.
terraform {
  backend "s3" {
    bucket       = "${bucket_name}"
    key          = "s6r-onprem/artifacts.tfstate"
    region       = "${AWS_REGION}"
    encrypt      = true
    use_lockfile = true
  }
}
EOF
}

write_data_backend_config() {
  local bucket_name=$1
  cat > "${DATA_DIR}/backend.tf" <<EOF
# Generated by scripts/install-straiker.sh — safe to delete between runs.
terraform {
  backend "s3" {
    bucket       = "${bucket_name}"
    key          = "s6r-onprem/data.tfstate"
    region       = "${AWS_REGION}"
    encrypt      = true
    use_lockfile = true
  }
}
EOF
}

write_edge_infra_backend_config() {
  local bucket_name=$1
  cat > "${EDGE_INFRA_DIR}/backend.tf" <<EOF
# Generated by scripts/install-straiker.sh — safe to delete between runs.
terraform {
  backend "s3" {
    bucket       = "${bucket_name}"
    key          = "s6r-onprem/edge.tfstate"
    region       = "${AWS_REGION}"
    encrypt      = true
    use_lockfile = true
  }
}
EOF
}

write_observability_backend_config() {
  local bucket_name=$1
  cat > "${OBSERVABILITY_DIR}/backend.tf" <<EOF
# Generated by scripts/install-straiker.sh — safe to delete between runs.
terraform {
  backend "s3" {
    bucket       = "${bucket_name}"
    key          = "s6r-onprem/observability.tfstate"
    region       = "${AWS_REGION}"
    encrypt      = true
    use_lockfile = true
  }
}
EOF
}

# Renders var.image_names as a tofu-var JSON array, e.g. ["a/b","c/d"].

# Splits a comma-separated subnet-ID list, trims whitespace around each
# entry, and rejects (exit 1) any entry that ends up empty (e.g. a leading
# or doubled comma — a lone trailing comma is silently absorbed instead,
# since bash's own IFS splitting already drops a trailing empty field).
# Left uncaught, an empty entry here later fails deep inside `tofu apply`
# with a cryptic AWS API error ("InvalidID: The ID '' is not valid") on
# whichever aws_ec2_tag resource happens to land on it, rather than a clear
# message here. Echoes the normalized comma-separated list on success.
normalize_subnet_ids() {
  local csv="$1" flag_name="$2" raw id
  local -a out=()
  IFS=',' read -r -a raw <<< "${csv}"
  for id in "${raw[@]}"; do
    id="${id#"${id%%[![:space:]]*}"}"
    id="${id%"${id##*[![:space:]]}"}"
    if [[ -z "${id}" ]]; then
      echo "ERROR: ${flag_name} contains an empty entry (check for a leading/trailing/doubled comma): '${csv}'" >&2
      exit 1
    fi
    out+=("${id}")
  done
  local IFS=,
  echo "${out[*]}"
}

# Renders a comma-separated CIDR list as a tofu-var JSON array, e.g.
# ["10.0.0.0/8", "192.168.1.0/24"]. Empty input echoes nothing, so callers can
# test for "" and omit the tfvars line entirely rather than writing an empty
# list -- for cluster_endpoint_public_access_cidrs the two are very different
# (omitted = terraform's 0.0.0.0/0 default; [] = nothing can reach the
# endpoint). Validates shape only (x.x.x.x/len); AWS rejects the rest.
csv_to_tf_list() {
  local csv="$1" flag_name="$2" raw entry
  local -a out=()
  [[ -z "${csv}" ]] && return 0
  IFS=',' read -r -a raw <<< "${csv}"
  for entry in "${raw[@]}"; do
    entry="${entry#"${entry%%[![:space:]]*}"}"
    entry="${entry%"${entry##*[![:space:]]}"}"
    [[ -z "${entry}" ]] && continue
    if [[ ! "${entry}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$ ]]; then
      echo "ERROR: ${flag_name} entry '${entry}' is not a CIDR block (expected e.g. 10.0.0.0/8)." >&2
      exit 1
    fi
    out+=("\"${entry}\"")
  done
  [[ ${#out[@]} -eq 0 ]] && return 0
  local IFS=,
  echo "[${out[*]}]"
}

# The API-endpoint/NAT tfvars lines shared by write_eks_tfvars' two branches
# (bring-your-own-VPC and create-VPC). Each line is omitted rather than
# written empty when the operator said nothing, so terraform's own defaults
# stay authoritative and this installer doesn't silently re-assert them.
# Node-volume encryption, decided ONCE per install and remembered. Moving the nodes' root volumes to a customer-managed key changes the
# system node group's launch template and every Karpenter node class, which replaces every node (GPU nodes included): so a cluster that
# already exists keeps what it has unless ENCRYPT_NODE_VOLUMES_FORCE=true.
resolve_node_volume_encryption() {
  local stored
  stored="$(get_metadata "encrypt_node_volumes")"
  if [[ -n "${stored}" ]]; then
    if [[ "${ENCRYPT_NODE_VOLUMES}" == true && "${stored}" != "true" ]]; then
      log "WARNING: --encrypt-node-volumes ignored: this install was created without it (turning it on would replace every node)."
    fi
    ENCRYPT_NODE_VOLUMES="${stored}"
    return
  fi
  if [[ "${ENCRYPT_NODE_VOLUMES}" == true ]] \
    && [[ "${ENCRYPT_NODE_VOLUMES_FORCE:-false}" != true ]] \
    && aws eks describe-cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" >/dev/null 2>&1; then
    log "WARNING: --encrypt-node-volumes ignored: cluster '${CLUSTER_NAME}' already exists and the change would replace every node. Do it in a maintenance window with ENCRYPT_NODE_VOLUMES_FORCE=true."
    ENCRYPT_NODE_VOLUMES=false
  fi
  [[ "${ENCRYPT_NODE_VOLUMES}" == true ]] || ENCRYPT_NODE_VOLUMES=false
  set_metadata "encrypt_node_volumes" "${ENCRYPT_NODE_VOLUMES}"
  [[ "${ENCRYPT_NODE_VOLUMES}" == true ]] && log "Node root volumes will be encrypted with the customer-managed key ${CLUSTER_NAME}-ebs."
  return 0
}

# KMS layout, decided ONCE per install and remembered: "split" gives EFS, Secrets Manager and EBS volumes their own customer-managed
# keys (the reference layout); "single" keeps the one shared data key. Changing it later would replace the EFS model cache and
# re-key every secret, so an install that already has a cluster or a data key is always "single"; only a fresh one gets "split".
resolve_kms_layout() {
  local stored
  stored="$(get_metadata "kms_layout")"
  if [[ -n "${stored}" ]]; then
    if [[ -n "${KMS_LAYOUT}" && "${KMS_LAYOUT}" != "${stored}" ]]; then
      log "WARNING: --kms-layout ${KMS_LAYOUT} ignored: this install was created with kms_layout=${stored} and cannot change it (it would replace EFS and re-key secrets)."
    fi
    KMS_LAYOUT="${stored}"
    return
  fi
  case "${KMS_LAYOUT}" in
    single | split) ;;
    "")
      if aws eks describe-cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" >/dev/null 2>&1 \
        || aws kms describe-key --key-id "alias/${CLUSTER_NAME}-data" --region "${AWS_REGION}" >/dev/null 2>&1; then
        KMS_LAYOUT=single
      else
        KMS_LAYOUT=split
      fi
      ;;
    *)
      echo "--kms-layout must be single or split." >&2
      exit 2
      ;;
  esac
  set_metadata "kms_layout" "${KMS_LAYOUT}"
  log "KMS layout for this install: ${KMS_LAYOUT}."
}

# Aurora layout, decided ONCE per install and remembered. An install that already has the shared cluster (or an "ascend" one) is never
# changed by default: moving the iris database would start Ascend with an empty one.
resolve_aurora_layout() {
  local stored
  stored="$(get_metadata "aurora_layout")"
  if [[ -n "${stored}" ]]; then
    if [[ -n "${AURORA_LAYOUT}" && "${AURORA_LAYOUT}" != "${stored}" ]]; then
      log "WARNING: --aurora-layout ${AURORA_LAYOUT} ignored: this install was created with aurora_layout=${stored}."
    fi
    AURORA_LAYOUT="${stored}"
    return
  fi
  local existing_platform=false existing_ascend=false
  aws rds describe-db-clusters --db-cluster-identifier "${CLUSTER_NAME}-aurora" --region "${AWS_REGION}" >/dev/null 2>&1 && existing_platform=true
  aws rds describe-db-clusters --db-cluster-identifier "${CLUSTER_NAME}-aurora-ascend" --region "${AWS_REGION}" >/dev/null 2>&1 && existing_ascend=true
  case "${AURORA_LAYOUT}" in
    single | split) ;;
    "")
      # An existing ascend cluster means split (omitting it would make Terraform destroy it); an existing shared cluster only, single.
      if [[ "${existing_ascend}" == true ]]; then AURORA_LAYOUT=split
      elif [[ "${existing_platform}" == true ]]; then AURORA_LAYOUT=single
      else AURORA_LAYOUT=split; fi
      ;;
    *)
      echo "--aurora-layout must be single or split." >&2
      exit 2
      ;;
  esac
  if [[ "${AURORA_LAYOUT}" == split && "${existing_platform}" == true && "${existing_ascend}" != true ]]; then
    log "WARNING: forcing aurora_layout=split on an install that already has '${CLUSTER_NAME}-aurora': the iris (Ascend) database on the new cluster starts EMPTY and Ascend's existing data stays on the old one. Dump/restore it (runbook 6f) or accept the loss."
  fi
  set_metadata "aurora_layout" "${AURORA_LAYOUT}"
  log "Aurora layout for this install: ${AURORA_LAYOUT}."
}

emit_eks_endpoint_tfvars() {
  resolve_kms_layout
  echo "kms_layout = \"${KMS_LAYOUT}\""
  resolve_node_volume_encryption
  echo "encrypt_node_volumes = ${ENCRYPT_NODE_VOLUMES}"
  echo "cluster_endpoint_public_access = ${CLUSTER_PUBLIC_ACCESS}"

  local public_cidrs allowed_cidrs
  public_cidrs="$(csv_to_tf_list "${CLUSTER_PUBLIC_ACCESS_CIDRS}" "--api-public-cidrs")"
  allowed_cidrs="$(csv_to_tf_list "${CLUSTER_API_ALLOWED_CIDRS}" "--api-allowed-cidrs")"
  # Air-gapped: the private API is reachable from routed private networks only; without --api-allowed-cidrs, all of RFC 1918.
  if airgap_on && [[ -z "${allowed_cidrs}" ]]; then
    allowed_cidrs='["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"]'
  fi
  [[ -n "${public_cidrs}" ]] && echo "cluster_endpoint_public_access_cidrs = ${public_cidrs}"
  [[ -n "${allowed_cidrs}" ]] && echo "cluster_endpoint_private_access_cidrs = ${allowed_cidrs}"

  if airgap_on; then
    # private_vpc (no IGW/NAT/public subnets) only for a VPC this installer creates, decided once: flipping it later would replace
    # the network.
    local private_vpc create_endpoints=false
    private_vpc="$(get_metadata "private_vpc")"
    if [[ -z "${private_vpc}" ]]; then
      private_vpc=false
      [[ -z "${VPC_ID}" ]] && private_vpc=true
      set_metadata "private_vpc" "${private_vpc}"
    fi
    [[ "${private_vpc}" == true || "$(airgap_endpoints_mode)" == create ]] && create_endpoints=true
    echo "private_vpc          = ${private_vpc}"
    echo "create_vpc_endpoints = ${create_endpoints}"
    # --vpc-endpoints create in a VPC that already has some of the endpoints: add only the missing ones. Endpoints this install made
    # (tagged project=<cluster>) are not "existing": leaving them out would make Terraform destroy them.
    if [[ "${create_endpoints}" == true && -n "${VPC_ID}" ]]; then
      local skip_services
      if ! skip_services="$(airgap_existing_endpoint_services "${VPC_ID}")"; then
        echo "ERROR: could not list the endpoints of ${VPC_ID} (ec2:DescribeVpcEndpoints): without it the install cannot tell which ones to create. Fix the access and re-run." >&2
        return 1
      fi
      echo "skip_endpoint_services = ${skip_services}"
    fi
    echo "isolated_vpc         = true"
    # Extra interface endpoints (--vpc-endpoint-extra), remembered so a re-run keeps them. Only where this installer creates endpoints.
    local extra
    [[ -z "${VPC_ENDPOINT_EXTRA}" ]] || set_metadata "vpc_endpoint_extra" "${VPC_ENDPOINT_EXTRA}"
    extra="$(get_metadata "vpc_endpoint_extra")"
    if [[ "${create_endpoints}" == true && -n "${extra}" ]]; then
      echo "vpc_endpoint_extra_services = [$(printf '"%s"' "${extra}" | sed 's/,/", "/g')]"
    fi
  fi

  # Only emitted when explicitly asked for -- leaving it unset keeps
  # terraform's null default, i.e. NAT count stays coupled to
  # provision_strategy exactly as before.
  [[ -n "${SINGLE_NAT_GATEWAY}" ]] && echo "single_nat_gateway = ${SINGLE_NAT_GATEWAY}"
  return 0
}

# The AZ list the cluster is built on, space-separated, in order. --availability-zones wins; otherwise the region's first
# $2 available AZs, with a --gpu-capacity-reservation's AZ moved to the front (that is where the reserved GPUs are).
# $1 = how many AZs the default list has. Prints the list; on a bad choice prints the reason to stderr and returns 1.
resolve_availability_zones() {
  local want=$1 avail az chosen="" n=0 crs res_az=""
  avail="$(aws ec2 describe-availability-zones --region "${AWS_REGION}" --filters Name=state,Values=available \
    --query 'AvailabilityZones[].ZoneName' --output text 2>/dev/null | tr '\t' ' ')"
  [[ -n "${avail// /}" ]] || { echo "Could not list the availability zones of region '${AWS_REGION}'." >&2; return 1; }
  if [[ -n "${AVAILABILITY_ZONES_OPT}" ]]; then
    local given=() seen=" "
    IFS=',' read -r -a given <<< "${AVAILABILITY_ZONES_OPT// /}"
    if (( ${#given[@]} < 2 || ${#given[@]} > 3 )); then
      echo "--availability-zones takes 2 or 3 zone names (EKS needs at least 2), got ${#given[@]}: '${AVAILABILITY_ZONES_OPT}'." >&2
      return 1
    fi
    for az in "${given[@]}"; do
      if [[ " ${avail} " != *" ${az} "* ]]; then
        echo "'${az}' is not an available Availability Zone of ${AWS_REGION}. Available: ${avail}." >&2
        return 1
      fi
      if [[ "${seen}" == *" ${az} "* ]]; then
        echo "--availability-zones lists '${az}' twice." >&2
        return 1
      fi
      seen+="${az} "
      chosen+="${az} "
    done
    echo "${chosen% }"
    return 0
  fi
  crs="${GPU_CAPACITY_RESERVATION:-$(get_metadata "gpu_capacity_reservation")}"
  if [[ -n "${crs}" ]]; then
    res_az="$(aws ec2 describe-capacity-reservations --region "${AWS_REGION}" --capacity-reservation-ids "${crs%%,*}" \
      --query 'CapacityReservations[0].AvailabilityZone' --output text 2>/dev/null || true)"
    [[ "${res_az}" == "None" || " ${avail} " != *" ${res_az} "* ]] && res_az=""
  fi
  # No reservation: the zone the pre-build capacity probe found free (select_gpu_zone) goes first.
  if [[ -z "${res_az}" ]]; then
    res_az="$(get_metadata "gpu_first_az")"
    [[ -n "${res_az}" && " ${avail} " != *" ${res_az} "* ]] && res_az=""
  fi
  [[ -n "${res_az}" ]] && { chosen="${res_az} "; n=1; }
  for az in ${avail}; do
    (( n >= want )) && break
    [[ "${az}" == "${res_az}" ]] && continue
    chosen+="${az} "
    n=$((n + 1))
  done
  echo "${chosen% }"
}

# Checks --availability-zones before anything is built: not with --vpc-id, well-formed, and not changed once the cluster exists.
validate_availability_zones_flag() {
  [[ -n "${AVAILABILITY_ZONES_OPT}" ]] || return 0
  if [[ -n "${VPC_ID}" ]]; then
    mark_phase_blocked "--availability-zones cannot be combined with --vpc-id: with your own VPC the AZs are those of the subnets you supply."
    return 1
  fi
  local azs
  if ! azs="$(resolve_availability_zones 2)"; then
    mark_phase_blocked "$(resolve_availability_zones 2 2>&1 >/dev/null)"
    return 1
  fi
  local have
  have="$(get_metadata "availability_zones" | tr ',' ' ' | xargs)"
  if [[ -n "${have}" ]] && eks_cluster_exists && [[ "${have}" != "${azs}" ]]; then
    mark_phase_blocked "The cluster already runs in ${have}; its Availability Zones cannot be changed afterwards. Re-run without --availability-zones, or pass the same list."
    return 1
  fi
  log "Availability Zones (in order): ${azs}"
}

write_eks_tfvars() {
  # Bring-your-own-VPC: AZs are derived from the supplied subnets by
  # terraform/aws/eks itself (see its locals.tf), so the live
  # describe-availability-zones resolution below is not just redundant here,
  # it would be actively wrong to still gate on var.availability_zones.
  if [[ -n "${VPC_ID}" ]]; then
    local priv_json pub_json
    priv_json="$(echo "${PRIVATE_SUBNET_IDS}" | sed 's/,/", "/g; s/^/["/; s/$/"]/')"
    pub_json="[]"
    [[ -n "${PUBLIC_SUBNET_IDS}" ]] && pub_json="$(echo "${PUBLIC_SUBNET_IDS}" | sed 's/,/", "/g; s/^/["/; s/$/"]/')"
    cat > "${EKS_DIR}/terraform.auto.tfvars" <<EOF
# Generated by scripts/install-straiker.sh — safe to delete between runs.
region             = "${AWS_REGION}"
cluster_name       = "${CLUSTER_NAME}"
provision_strategy = "${PROVISION_STRATEGY}"
vpc_id             = "${VPC_ID}"
private_subnet_ids = ${priv_json}
public_subnet_ids  = ${pub_json}
byo_vpc_confirm    = true
EOF
    emit_eks_endpoint_tfvars >> "${EKS_DIR}/terraform.auto.tfvars"
    return
  fi

  # provision_strategy=max gets a 3rd AZ registered (matching this module's
  # own availability_zones variable description: "3 for maximum
  # resilience") -- min/ha both still register 2 (EKS's hard minimum for
  # the control plane; provision_strategy=min just confines the node
  # group/NAT/Karpenter discovery to the first of the two, see
  # terraform/aws/eks/locals.tf).
  local az_count=2
  [[ "${PROVISION_STRATEGY}" == "max" ]] && az_count=3

  local azs az_json az1 saved_azs
  # The cluster already exists: keep its zones (recomputing them, e.g. after adding a GPU reservation in another zone, would
  # replace its subnets and node group).
  saved_azs="$(get_metadata "availability_zones" | tr ',' ' ' | xargs)"
  if [[ -n "${saved_azs}" ]] && aws eks describe-cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" >/dev/null 2>&1; then
    azs="${saved_azs}"
  elif ! azs="$(resolve_availability_zones "${az_count}")"; then
    mark_phase_blocked "$(resolve_availability_zones "${az_count}" 2>&1 >/dev/null)"
    return
  fi

  read -r az1 _ <<< "${azs}"
  if [[ -z "${az1:-}" || $(echo "${azs}" | wc -w) -lt "${az_count}" ]]; then
    mark_phase_blocked "Could not resolve ${az_count} availability zones for region '${AWS_REGION}'."
    return
  fi

  az_json="$(printf '"%s", ' ${azs})"
  az_json="[${az_json%, }]"

  # The VPC range is fixed once the VPC exists (changing it would replace the whole network). A re-run without --vpc-cidr
  # keeps the remembered range instead of falling back to the 10.0.0.0/16 default.
  local have_cidr cidr_line=""
  have_cidr="$(get_metadata "vpc_cidr")"
  if [[ -n "${VPC_CIDR}" && -n "${have_cidr}" && "${VPC_CIDR}" != "${have_cidr}" ]] && eks_cluster_exists; then
    mark_phase_blocked "The cluster's VPC already uses ${have_cidr}; its address range cannot be changed afterwards. Re-run without --vpc-cidr, or pass the same range."
    return
  fi
  [[ -n "${VPC_CIDR}" ]] || VPC_CIDR="${have_cidr}"
  [[ -z "${VPC_CIDR}" ]] || cidr_line="vpc_cidr           = \"${VPC_CIDR}\""

  cat > "${EKS_DIR}/terraform.auto.tfvars" <<EOF
# Generated by scripts/install-straiker.sh — safe to delete between runs.
region             = "${AWS_REGION}"
availability_zones = ${az_json}
cluster_name       = "${CLUSTER_NAME}"
provision_strategy = "${PROVISION_STRATEGY}"
${cidr_line}
EOF
  [[ -z "${VPC_CIDR}" ]] || set_metadata "vpc_cidr" "${VPC_CIDR}"
  emit_eks_endpoint_tfvars >> "${EKS_DIR}/terraform.auto.tfvars"
  # aws cli's --output text is tab-separated, not space-separated -- tr -s
  # over both collapses either into one comma, then strip stray leading/
  # trailing ones.
  local azs_csv
  azs_csv="$(echo "${azs}" | tr -s '[:space:]' ',')"
  azs_csv="${azs_csv#,}"
  azs_csv="${azs_csv%,}"
  set_metadata "availability_zones" "${azs_csv}"
}

resolve_bucket_name() {
  local account_id
  account_id="$(aws sts get-caller-identity --query Account --output text)"
  echo "${TF_PREFIX}-tfstate-${AWS_REGION}-${account_id}"
}

# On AWS, the "ecr_registry" metadata value is the bare ECR host (e.g.
# 123.dkr.ecr.us-east-1.amazonaws.com) and needs "/${TF_PREFIX}" appended to
# form the actual repo-path prefix every image reference uses. On GKE, that
# same metadata key (reused generically — see phase_aws_artifacts_gke) is
# already the full Artifact Registry host INCLUDING the repo name (which IS
# ${TF_PREFIX}), so appending it again would duplicate it.
docker_registry_with_prefix() {
  local base=$1
  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    echo "${base}"
  else
    echo "${base}/${TF_PREFIX}"
  fi
}

# global.modelBucket needs the right scheme prefix for whichever backend
# charts/straiker-inference's modelSyncCmd helper uses
# (aws s3 sync vs gsutil rsync) — the bare "models_bucket" metadata value
# never carries one itself.
model_bucket_uri() {
  local bucket=$1
  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    echo "gs://${bucket}"
  else
    echo "s3://${bucket}"
  fi
}

require_file_inputs() {
  local file
  for file in "$@"; do
    if [[ ! -f "${file}" ]]; then
      echo "ERROR: values file not found: ${file}" >&2
      exit 1
    fi
  done
}

ensure_k8s_ready_for_charts() {
  # kubectl follows whatever context is current: a new shell, or another cluster selected since the last run, would send helm and
  # kubectl to the wrong cluster. On EKS, point the context at THIS install's cluster first (the cluster is always named by --cluster-name).
  if [[ "${CLOUD_PROVIDER:-aws}" != "gke" && -n "${CLUSTER_NAME:-}" ]] && command -v aws >/dev/null 2>&1; then
    local cur_ctx; cur_ctx="$(kubectl config current-context 2>/dev/null || true)"
    if [[ "${cur_ctx}" != *":eks:${AWS_REGION}:"*":cluster/${CLUSTER_NAME}" && "${cur_ctx}" != "${CLUSTER_NAME}" ]]; then
      if aws eks describe-cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" >/dev/null 2>&1; then
        log "kubectl context is '${cur_ctx:-none}', not cluster ${CLUSTER_NAME}: switching it."
        aws eks update-kubeconfig --name "${CLUSTER_NAME}" --region "${AWS_REGION}" >/dev/null
      fi
    fi
  fi
  if kubectl cluster-info >/dev/null 2>&1; then
    return 0
  fi

  # kubectl talking to a managed cluster shells out to the matching cloud CLI
  # for auth on every call (`aws eks get-token` on EKS, a gcloud
  # auth-provider plugin on GKE). Expired credentials there make kubectl
  # report a generic "couldn't reach the cluster" error — even though the
  # cluster is fine and already recorded in state. Check the relevant cloud's
  # credentials directly first so that actual cause isn't misreported as a
  # missing or never-configured cluster context.
  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    if command -v gcloud >/dev/null 2>&1 && ! gcloud auth print-access-token >/dev/null 2>&1; then
      echo "ERROR: gcloud credentials are invalid or expired — that's why kubectl can't reach the cluster (GKE auth shells out to gcloud on every call)." >&2
      echo "       Refresh them ('gcloud auth login', and 'gcloud auth application-default login' if Terraform is also affected) and try again." >&2
      exit 1
    fi
  else
    if command -v aws >/dev/null 2>&1 && ! aws sts get-caller-identity >/dev/null 2>&1; then
      echo "ERROR: AWS credentials are invalid or expired — that's why kubectl can't reach the cluster (EKS auth shells out to AWS on every call)." >&2
      echo "       Refresh them (e.g. 'aws sso login', or re-run 'aws configure') and try again." >&2
      exit 1
    fi
  fi

  if [[ "${INSTALL_EKS}" == false ]]; then
    echo "ERROR: Kubernetes is not reachable and --install-eks was not enabled." >&2
    echo "       Either provide a working cluster context or re-run with --install-eks." >&2
    exit 1
  fi
  mark_phase_blocked "Kubernetes API is not reachable yet. Re-run after cluster is ready."
  return 1
}

phase_eks_tfbe() {
  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    phase_eks_tfbe_gke
    return
  fi

  # Mandatory, not gated on --install-eks: this phase also owns (or will own)
  # the ECR mirror and models S3 bucket, which every install needs regardless
  # of whether we provision the EKS cluster itself.
  if [[ -z "${AWS_REGION}" ]]; then
    mark_phase_blocked "AWS region is required. Use --aws-region, AWS_REGION, or configure the AWS CLI."
    return
  fi

  require_command aws
  validate_availability_zones_flag || return
  preflight_gpu_quota || return
  require_command tofu
  require_terraform_dir "${TFBE_SRC}" || return
  sync_terraform_workdir "${TFBE_SRC}" "${TFBE_DIR}"

  tofu_init "${TFBE_DIR}" -upgrade -input=false

  # tfbe's state is local-only (bootstrapping the state bucket can't itself use
  # a remote backend), so a fresh run has no memory of a bucket a prior run
  # already created. Import it instead of letting apply fail on BucketAlreadyExists.
  local bucket_name
  bucket_name="$(resolve_bucket_name)"
  if aws s3api head-bucket --bucket "${bucket_name}" >/dev/null 2>&1; then
    log "Bucket '${bucket_name}' already exists — importing into Terraform state instead of recreating it."
    tofu -chdir="${TFBE_DIR}" import -var="region=${AWS_REGION}" -var="prefix=${TF_PREFIX}" \
      aws_s3_bucket.tfstate "${bucket_name}" 2>/dev/null || true
  fi

  tofu -chdir="${TFBE_DIR}" apply -var="region=${AWS_REGION}" -var="prefix=${TF_PREFIX}" -auto-approve -input=false

  bucket_name="$(tofu -chdir="${TFBE_DIR}" output -raw bucket_name)"
  set_metadata "aws_region" "${AWS_REGION}"
  set_metadata "tf_prefix" "${TF_PREFIX}"
  set_metadata "bootstrap_bucket" "${bucket_name}"
}

# GCS equivalent of the AWS branch above — GCS bucket names are also
# globally unique, so the same "check if it already exists, import instead
# of letting apply fail" pattern applies.
phase_eks_tfbe_gke() {
  if [[ -z "${GCP_REGION}" || -z "${GCP_PROJECT_OPT}" ]]; then
    mark_phase_blocked "GCP region and project are required. Use --gcp-region/--gcp-project, or configure gcloud."
    return
  fi

  require_command gcloud
  require_command tofu
  require_terraform_dir "${GCP_TFBE_SRC}" || return
  sync_terraform_workdir "${GCP_TFBE_SRC}" "${GCP_TFBE_DIR}"

  tofu_init "${GCP_TFBE_DIR}" -upgrade -input=false

  local bucket_name="${TF_PREFIX}-tfstate-${GCP_REGION}-${GCP_PROJECT_OPT}"
  if gcloud storage buckets describe "gs://${bucket_name}" >/dev/null 2>&1; then
    log "Bucket '${bucket_name}' already exists — importing into Terraform state instead of recreating it."
    tofu -chdir="${GCP_TFBE_DIR}" import \
      -var="region=${GCP_REGION}" -var="prefix=${TF_PREFIX}" -var="project_id=${GCP_PROJECT_OPT}" \
      google_storage_bucket.tfstate "${bucket_name}" 2>/dev/null || true
  fi

  tofu -chdir="${GCP_TFBE_DIR}" apply \
    -var="region=${GCP_REGION}" -var="prefix=${TF_PREFIX}" -var="project_id=${GCP_PROJECT_OPT}" \
    -auto-approve -input=false

  bucket_name="$(tofu -chdir="${GCP_TFBE_DIR}" output -raw bucket_name)"
  set_metadata "gcp_region" "${GCP_REGION}"
  set_metadata "gcp_project" "${GCP_PROJECT_OPT}"
  set_metadata "tf_prefix" "${TF_PREFIX}"
  set_metadata "bootstrap_bucket" "${bucket_name}"
}

# Checks that one bring-your-own private subnet actually has outbound routing,
# which is the precondition terraform/aws/eks's own vpc_id variable documents
# but nothing has ever verified. Echoes the default route's target on success;
# on failure echoes a human-readable reason and returns 1.
#
# Worth checking statically rather than by probing: a deleted NAT gateway
# leaves its 0.0.0.0/0 route behind in state "blackhole" rather than removing
# it, so "a default route exists" is not sufficient on its own.
byo_private_subnet_egress() {
  local subnet_id=$1
  local rt_id routes state target

  # Explicit subnet association first; a subnet with none inherits the VPC's
  # main route table.
  rt_id="$(aws ec2 describe-route-tables --region "${AWS_REGION}" \
    --filters "Name=association.subnet-id,Values=${subnet_id}" \
    --query 'RouteTables[0].RouteTableId' --output text 2>/dev/null || true)"
  if [[ -z "${rt_id}" || "${rt_id}" == "None" ]]; then
    rt_id="$(aws ec2 describe-route-tables --region "${AWS_REGION}" \
      --filters "Name=vpc-id,Values=${VPC_ID}" "Name=association.main,Values=true" \
      --query 'RouteTables[0].RouteTableId' --output text 2>/dev/null || true)"
  fi
  if [[ -z "${rt_id}" || "${rt_id}" == "None" ]]; then
    echo "could not resolve a route table for subnet ${subnet_id} (needs ec2:DescribeRouteTables)"
    return 1
  fi

  routes="$(aws ec2 describe-route-tables --region "${AWS_REGION}" \
    --route-table-ids "${rt_id}" \
    --query 'RouteTables[0].Routes[?DestinationCidrBlock==`0.0.0.0/0`].[State,NatGatewayId,TransitGatewayId,GatewayId,NetworkInterfaceId]' \
    --output text 2>/dev/null || true)"
  if [[ -z "${routes}" || "${routes}" == "None" ]]; then
    echo "subnet ${subnet_id} (route table ${rt_id}) has no 0.0.0.0/0 route"
    return 1
  fi

  state="$(awk 'NR==1{print $1}' <<< "${routes}")"
  target="$(awk 'NR==1{for (i=2; i<=NF; i++) if ($i != "None") { print $i; exit }}' <<< "${routes}")"
  if [[ "${state}" == "blackhole" ]]; then
    echo "subnet ${subnet_id} (route table ${rt_id}) has a 0.0.0.0/0 route in state 'blackhole' — its target ${target:-(unknown)} no longer exists"
    return 1
  fi

  echo "${target:-unknown}"
  return 0
}

phase_eks_cluster() {
  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    phase_eks_cluster_gke
    return
  fi

  if [[ "${INSTALL_EKS}" == false ]]; then
    log "Skipping EKS cluster provisioning; pass --install-eks to provision one (bring-your-own-cluster expected otherwise)."
    set_phase_status "${CURRENT_PHASE}" "skipped" "--install-eks not set."
    return
  fi
  if [[ -z "${AWS_REGION}" ]]; then
    mark_phase_blocked "AWS region is required for EKS provisioning. Use --aws-region or AWS_REGION."
    return
  fi

  require_command aws
  require_command tofu
  require_command kubectl
  require_terraform_dir "${EKS_SRC}" || return
  sync_terraform_workdir "${EKS_SRC}" "${EKS_DIR}"

  # Bring-your-own-VPC preflight: fail fast with a clear message rather than
  # deep inside `tofu apply` — this is exactly the class of gap the feature
  # exists to route around (an SCP/IAM policy denying more than just
  # ec2:CreateVpc), so it deserves its own explicit check.
  if [[ -n "${VPC_ID}" ]]; then
    if ! aws ec2 describe-vpcs --vpc-ids "${VPC_ID}" --region "${AWS_REGION}" >/dev/null 2>&1; then
      mark_phase_blocked "Could not describe VPC '${VPC_ID}' in ${AWS_REGION} — either it doesn't exist, or your AWS credentials lack ec2:DescribeVpcs."
      return
    fi
    local byo_priv_ids byo_pub_ids
    IFS=',' read -r -a byo_priv_ids <<< "${PRIVATE_SUBNET_IDS}"
    IFS=',' read -r -a byo_pub_ids <<< "${PUBLIC_SUBNET_IDS}"
    if ! aws ec2 describe-subnets --subnet-ids "${byo_priv_ids[@]}" ${byo_pub_ids[@]+"${byo_pub_ids[@]}"} --region "${AWS_REGION}" >/dev/null 2>&1; then
      mark_phase_blocked "Could not describe one or more of the supplied subnet IDs in ${AWS_REGION} — either an ID is wrong, or your AWS credentials lack ec2:DescribeSubnets."
      return
    fi
    local byo_info byo_other_vpc byo_az_count
    byo_info="$(aws ec2 describe-subnets --subnet-ids "${byo_priv_ids[@]}" ${byo_pub_ids[@]+"${byo_pub_ids[@]}"} --region "${AWS_REGION}" \
      --query 'Subnets[].[SubnetId,VpcId,AvailabilityZone]' --output text 2>/dev/null || true)"
    byo_other_vpc="$(awk -v v="${VPC_ID}" '$2 != v {print $1}' <<<"${byo_info}" | xargs)"
    if [[ -n "${byo_other_vpc}" ]]; then
      mark_phase_blocked "Subnet(s) ${byo_other_vpc} are not in VPC ${VPC_ID}. Pass subnets of that VPC only."
      return
    fi
    byo_az_count="$(for id in "${byo_priv_ids[@]}"; do awk -v i="${id}" '$1 == i {print $3}' <<<"${byo_info}"; done | sort -u | sed '/^$/d' | wc -l | tr -d ' ')"
    if [[ -n "${byo_info}" && "${byo_az_count}" -lt 2 ]]; then
      mark_phase_blocked "The private subnets (${PRIVATE_SUBNET_IDS}) are all in one Availability Zone; EKS needs subnets in at least two. Add a private subnet in another zone."
      return
    fi
    if ! aws ec2 create-tags --resources "${byo_priv_ids[0]}" --tags Key=straiker-byo-vpc-preflight,Value=ok --region "${AWS_REGION}" >/dev/null 2>&1; then
      mark_phase_blocked "Your AWS credentials can describe subnet '${byo_priv_ids[0]}' but cannot tag it (ec2:CreateTags denied). Bring-your-own-VPC needs CreateTags/DeleteTags on the supplied subnets to apply required kubernetes.io/role/* and karpenter.sh/discovery tags."
      return
    fi
    aws ec2 delete-tags --resources "${byo_priv_ids[0]}" --tags Key=straiker-byo-vpc-preflight --region "${AWS_REGION}" >/dev/null 2>&1 || true

    # Outbound routing. This module creates no NAT gateway in BYO mode, so the
    # supplied subnets having their own egress is a precondition -- documented
    # on terraform/aws/eks's vpc_id variable, but until now never checked.
    # Unverified it fails silently and late: the cluster comes up, then nodes
    # degrade roughly an hour later when the VPC CNI can no longer reach STS to
    # refresh its IRSA credentials, pods get evicted as the nodes go NotReady,
    # and nothing in the install output ever points at the actual cause.
    if airgap_on; then
      # Air-gapped: there is no internet route to look for. What the cluster needs instead is an endpoint for every AWS service it
      # calls (or --vpc-endpoints create, which has this installer add them) and no route that would send traffic out.
      if [[ "$(airgap_endpoints_mode)" == existing ]]; then
        local byo_ep_missing
        if ! byo_ep_missing="$(airgap_check_vpc_endpoints "${VPC_ID}")"; then
          mark_phase_blocked "Air-gapped bring-your-own-VPC preflight: ${byo_ep_missing}.

Create the missing endpoints in ${VPC_ID} (interface endpoints in the private subnets, private DNS enabled, a security group that allows 443 from the VPC; the S3 and DynamoDB gateway endpoints on the private route tables), or re-run with --vpc-endpoints create to have this installer add them. The list is AIRGAP_INTERFACE_ENDPOINTS / AIRGAP_GATEWAY_ENDPOINTS in the installer (bedrock-runtime is created by the edge-infra phase)."
          return
        fi
        log "  ${VPC_ID}: every AWS service endpoint the install needs is present."
      elif [[ "$(airgap_endpoints_mode)" == none ]]; then
        log "  ${VPC_ID}: --vpc-endpoints none: the AWS service endpoints are your network's (shared, with private DNS zones associated to this VPC). Not checked here: if a name does not resolve to them, nodes cannot join."
        airgap_warn_shared_dns "${VPC_ID}"
      else
        log "  ${VPC_ID}: the AWS service endpoints will be created by this installer (--vpc-endpoints create)."
      fi
    else
      local byo_subnet byo_egress
      for byo_subnet in "${byo_priv_ids[@]}"; do
        if ! byo_egress="$(byo_private_subnet_egress "${byo_subnet}")"; then
          mark_phase_blocked "Bring-your-own-VPC preflight: ${byo_egress}.

This installer creates no NAT gateway when --vpc-id is set — your private subnets must provide their own outbound routing. Straiker cannot install or upgrade without it: the artifact mirror reads Straiker's source registry and bucket in us-east-1, which no VPC endpoint in ${AWS_REGION} can reach (interface and gateway endpoints are regional).

Fix the route in your VPC, then re-run. For the full set of destinations to allow if egress is filtered, see doc/egress-allowlist.md."
          return
        fi
        log "  ${byo_subnet}: outbound 0.0.0.0/0 via ${byo_egress}"
      done
    fi
  fi

  local bucket_name
  bucket_name="$(get_metadata "bootstrap_bucket")"
  if [[ -z "${bucket_name}" ]]; then
    bucket_name="$(resolve_bucket_name)"
  fi

  if ! aws s3api head-bucket --bucket "${bucket_name}" >/dev/null 2>&1; then
    mark_phase_blocked "Bootstrap bucket '${bucket_name}' not found. Run phase 'eks-tfbe' first."
    return
  fi

  tf_state_guard "${bucket_name}" || return 0
  write_eks_backend_config "${bucket_name}"
  write_eks_tfvars
  if [[ "${INSTALL_BLOCKED}" == true ]]; then
    return
  fi

  # Endpoint-exposure drift guard. `tofu apply` below runs -auto-approve, so
  # nobody ever sees the plan -- without this, a customer who took their API
  # server off the internet by hand (console/CLI, outside this installer) gets
  # it silently put back the next time this phase runs, which is a security
  # regression they would have no reason to look for. Refuse instead, and say
  # exactly how to make the change stick. Only fires in the reduce-exposure
  # direction; a live cluster that is MORE open than requested is what this
  # phase is legitimately here to fix.
  if [[ "${CLUSTER_PUBLIC_ACCESS}" == "true" ]]; then
    local live_public_access
    live_public_access="$(aws eks describe-cluster \
      --name "${CLUSTER_NAME}" --region "${AWS_REGION}" \
      --query 'cluster.resourcesVpcConfig.endpointPublicAccess' \
      --output text 2>/dev/null || true)"
    if [[ "${live_public_access}" == "False" || "${live_public_access}" == "false" ]]; then
      mark_phase_blocked "Cluster '${CLUSTER_NAME}' currently has PUBLIC API access disabled, but this install is configured for a public endpoint — applying would silently re-expose the Kubernetes API to the internet.

If the private-only endpoint is intended (it usually is, once set by hand), re-run with:
  --private-api-endpoint --api-allowed-cidrs <your-corporate-CIDRs>
That records the choice in ~/.straiker/install.json so every later run preserves it.

If public access really should come back, clear the guard explicitly:
  aws eks update-cluster-config --name ${CLUSTER_NAME} --region ${AWS_REGION} \\
    --resources-vpc-config endpointPublicAccess=true
then re-run this phase."
      return
    fi
  fi

  tofu_init "${EKS_DIR}" -upgrade -input=false -migrate-state -force-copy
  # Encrypted node volumes: the Auto Scaling service-linked role must exist before the key policy names it (a brand-new account has none
  # until its first Auto Scaling group). Created here, outside Terraform: it is account-wide and must never be destroyed with this cluster.
  if [[ "${ENCRYPT_NODE_VOLUMES}" == true ]] && ! aws iam get-role --role-name AWSServiceRoleForAutoScaling >/dev/null 2>&1; then
    log "Creating the Auto Scaling service-linked role (needed for encrypted node volumes)."
    aws iam create-service-linked-role --aws-service-name autoscaling.amazonaws.com >/dev/null
  fi
  tofu -chdir="${EKS_DIR}" apply -auto-approve -input=false
  set_metadata "eks_applied" "true" # from here the VPC range, the zones and the endpoint mode are fixed

  local cluster_name cluster_endpoint node_role_arn queue_name
  cluster_name="$(tofu -chdir="${EKS_DIR}" output -raw cluster_name)"
  cluster_endpoint="$(tofu -chdir="${EKS_DIR}" output -raw cluster_endpoint)"
  node_role_arn="$(tofu -chdir="${EKS_DIR}" output -raw karpenter_node_role_arn)"
  queue_name="$(tofu -chdir="${EKS_DIR}" output -raw karpenter_queue_name)"
  aws eks update-kubeconfig --region "${AWS_REGION}" --name "${cluster_name}" >/dev/null

  # Air-gapped: the cluster API is private. A VPC that did not exist before this run is not routed from this machine yet, so say
  # exactly what to connect, instead of failing in the first kubectl call below. The cluster is complete; a re-run continues from here.
  if airgap_on && ! kubectl --request-timeout=20s get --raw=/readyz >/dev/null 2>&1; then
    local ag_vpc
    ag_vpc="$(tofu -chdir="${EKS_DIR}" output -raw vpc_id 2>/dev/null || true)"
    local ag_cidr
    ag_cidr="$(get_metadata "vpc_cidr")"
    mark_phase_blocked "The cluster ${cluster_name} is created, but this machine cannot reach its private Kubernetes API (${cluster_endpoint}).

Connect the network of this machine to ${ag_vpc:-the VPC of the cluster}: VPC peering, Transit Gateway, VPN or Direct Connect, with routes both ways (the range is ${ag_cidr:-the --vpc-cidr you gave} and is fixed now: route to it, do not change it), or run the installer from a host inside the VPC. The API only admits private ranges: add your own with --api-allowed-cidrs <cidr> if it is not RFC 1918. DNS for that API name must also resolve to its private address from here. Then re-run the same command: the install continues from this step."
    return
  fi

  # terraform-aws-modules/eks's aws-ebs-csi-driver addon installs the CSI
  # driver but creates no StorageClass at all — charts/straiker-system's
  # opensearch.persistence.storageClass is "" (defers to a cluster default),
  # so without this, opensearch's PVC can never bind on a cluster we
  # provisioned ourselves. Only done here, not for bring-your-own clusters —
  # k8s-preflight checks for one there instead, rather than us unilaterally
  # creating/marking-default a StorageClass on infrastructure we don't own.
  # kms_layout=split (fresh installs): volumes are encrypted with the customer-managed ebs key. A StorageClass's parameters are
  # immutable, so an existing cluster (single) keeps its class as it is.
  local ebs_kms_arn sc_kms_params=""
  ebs_kms_arn="$(tofu -chdir="${EKS_DIR}" output -raw ebs_kms_key_arn 2>/dev/null || true)"
  [[ -n "${ebs_kms_arn}" ]] && sc_kms_params="  encrypted: \"true\"
  kmsKeyId: ${ebs_kms_arn}"
  log "Creating default StorageClass 'gp3' (ebs.csi.aws.com) for this cluster${ebs_kms_arn:+ (encrypted with ${ebs_kms_arn})}."
  kubectl apply -f - >/dev/null <<YAML
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: gp3
  annotations:
    storageclass.kubernetes.io/is-default-class: "true"
provisioner: ebs.csi.aws.com
volumeBindingMode: WaitForFirstConsumer
parameters:
  type: gp3
${sc_kms_params}
YAML

  set_metadata "cluster_name" "${cluster_name}"
  set_metadata "cluster_endpoint" "${cluster_endpoint}"
  set_metadata "karpenter_node_role_arn" "${node_role_arn}"
  set_metadata "karpenter_node_instance_profile" "$(tofu -chdir="${EKS_DIR}" output -raw karpenter_node_instance_profile_name 2>/dev/null || true)"
  set_metadata "karpenter_queue_name" "${queue_name}"
  set_metadata "ebs_kms_key_arn" "$(tofu -chdir="${EKS_DIR}" output -raw ebs_kms_key_arn 2>/dev/null || true)"
}

phase_eks_cluster_gke() {
  if [[ "${INSTALL_EKS}" == false ]]; then
    log "Skipping GKE cluster provisioning; pass --install-eks to provision one (bring-your-own-cluster expected otherwise)."
    set_phase_status "${CURRENT_PHASE}" "skipped" "--install-eks not set."
    return
  fi
  if [[ -z "${GCP_REGION}" || -z "${GCP_PROJECT_OPT}" ]]; then
    mark_phase_blocked "GCP region and project are required for GKE provisioning. Use --gcp-region/--gcp-project."
    return
  fi

  require_command gcloud
  require_command tofu
  require_command kubectl
  require_terraform_dir "${GKE_SRC}" || return
  sync_terraform_workdir "${GKE_SRC}" "${GKE_DIR}"

  local bucket_name
  bucket_name="$(get_metadata "bootstrap_bucket")"
  if [[ -z "${bucket_name}" ]]; then
    mark_phase_blocked "Bootstrap bucket not found in state. Run phase 'eks-tfbe' first."
    return
  fi

  write_gke_backend_config "${bucket_name}" "${GKE_DIR}" "gke"

  tofu_init "${GKE_DIR}" -upgrade -input=false -migrate-state -force-copy
  tofu -chdir="${GKE_DIR}" apply -auto-approve -input=false \
    -var="region=${GCP_REGION}" -var="project_id=${GCP_PROJECT_OPT}" -var="cluster_name=${CLUSTER_NAME}" \
    -var="provision_strategy=${PROVISION_STRATEGY}"

  local cluster_name cluster_endpoint cluster_location karpenter_sa karpenter_node_sa
  cluster_name="$(tofu -chdir="${GKE_DIR}" output -raw cluster_name)"
  cluster_endpoint="$(tofu -chdir="${GKE_DIR}" output -raw cluster_endpoint)"
  cluster_location="$(tofu -chdir="${GKE_DIR}" output -raw cluster_location)"
  karpenter_sa="$(tofu -chdir="${GKE_DIR}" output -raw karpenter_service_account_email)"
  karpenter_node_sa="$(tofu -chdir="${GKE_DIR}" output -raw karpenter_node_service_account_email)"
  # --location (zone or region), not --region -- under provision_strategy=min
  # the cluster is zonal, and --region would fail against it.
  gcloud container clusters get-credentials "${cluster_name}" --location "${cluster_location}" --project "${GCP_PROJECT_OPT}" >/dev/null

  # GKE's own CSI driver ships a StorageClass named "standard-rwo" by
  # default on modern clusters, already marked default — unlike EKS's
  # aws-ebs-csi-driver addon (which installs the driver but no
  # StorageClass), so there's no equivalent manual step needed here.

  set_metadata "cluster_name" "${cluster_name}"
  set_metadata "cluster_endpoint" "${cluster_endpoint}"
  set_metadata "cluster_location" "${cluster_location}"
  set_metadata "karpenter_service_account_email" "${karpenter_sa}"
  set_metadata "karpenter_node_service_account_email" "${karpenter_node_sa}"
}

phase_karpenter() {
  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    phase_karpenter_gke
    return
  fi

  if [[ "${INSTALL_EKS}" == false ]]; then
    log "Skipping Karpenter controller install; pass --install-eks to also install it (bring-your-own-cluster is expected to manage its own Karpenter, if any)."
    set_phase_status "${CURRENT_PHASE}" "skipped" "--install-eks not set."
    return
  fi

  require_command helm
  require_command kubectl
  ensure_k8s_ready_for_charts || return 0 # blocked: it says why

  local cluster_name queue_name
  cluster_name="$(get_metadata "cluster_name")"
  queue_name="$(get_metadata "karpenter_queue_name")"

  if [[ -z "${cluster_name}" || -z "${queue_name}" ]]; then
    # eks-cluster may have completed under an older version of this installer
    # that didn't record karpenter_queue_name. Terraform's already-applied state
    # still has it — re-read the outputs directly (no apply needed) instead of
    # forcing a wasteful full re-run of eks-cluster.
    log "cluster_name/karpenter_queue_name missing from install state (likely completed under an older installer version) — reading directly from Terraform state instead."
    if [[ -z "${AWS_REGION}" ]]; then
      mark_phase_blocked "AWS region is required. Use --aws-region or AWS_REGION."
      return
    fi
    require_command aws
    require_command tofu
    require_terraform_dir "${EKS_SRC}" || return
    sync_terraform_workdir "${EKS_SRC}" "${EKS_DIR}"

    local bucket_name
    bucket_name="$(get_metadata "bootstrap_bucket")"
    [[ -n "${bucket_name}" ]] || bucket_name="$(resolve_bucket_name)"
    if ! aws s3api head-bucket --bucket "${bucket_name}" >/dev/null 2>&1; then
      mark_phase_blocked "Bootstrap bucket '${bucket_name}' not found. Run phase 'eks-tfbe' first."
      return
    fi

    tf_state_guard "${bucket_name}" || return 0
    write_eks_backend_config "${bucket_name}"
    tofu_init "${EKS_DIR}" -upgrade -input=false -migrate-state -force-copy

    cluster_name="$(tofu -chdir="${EKS_DIR}" output -raw cluster_name 2>/dev/null || echo "")"
    queue_name="$(tofu -chdir="${EKS_DIR}" output -raw karpenter_queue_name 2>/dev/null || echo "")"
    if [[ -z "${cluster_name}" || -z "${queue_name}" ]]; then
      mark_phase_blocked "Could not read cluster_name/karpenter_queue_name from Terraform state either. Run phase 'eks-cluster' (add --rerun-phase if it's marked done) first."
      return
    fi
    set_metadata "cluster_name" "${cluster_name}"
    set_metadata "karpenter_queue_name" "${queue_name}"
  fi

  # The chart requires one replica per node (anti-affinity) and spreads them across zones.
  # --provision-strategy min has a single system node, so a second replica can never
  # schedule and the rollout deadlocks. Run one replica there.
  local karpenter_replicas=2
  [[ "${PROVISION_STRATEGY}" == "min" ]] && karpenter_replicas=1

  local karpenter_chart
  karpenter_chart="$(third_party_chart karpenter "${KARPENTER_VERSION}" karpenter "oci://public.ecr.aws/karpenter/karpenter")" || return
  release_preload_image karpenter/controller || return
  local karpenter_image_args=() arg
  while IFS= read -r arg; do karpenter_image_args+=("${arg}"); done < <(third_party_image_args karpenter)
  # Air-gapped: no route to the Pricing API or the IAM API (neither has a VPC endpoint). isolatedVPC turns the price lookups off;
  # the nodes' instance profile is made by Terraform (eks.nodeInstanceProfile in the node classes).
  local karpenter_airgap_args=()
  airgap_on && karpenter_airgap_args=(--set "settings.isolatedVPC=true")
  helm upgrade --install karpenter "${karpenter_chart}" \
    --version "${KARPENTER_VERSION}" \
    --namespace "${KARPENTER_NAMESPACE}" \
    --create-namespace \
    --set "replicas=${karpenter_replicas}" \
    --set "settings.clusterName=${cluster_name}" \
    --set "settings.interruptionQueue=${queue_name}" \
    ${karpenter_airgap_args[@]+"${karpenter_airgap_args[@]}"} \
    --set "controller.resources.requests.cpu=1" \
    --set "controller.resources.requests.memory=1Gi" \
    --set "controller.resources.limits.cpu=1" \
    --set "controller.resources.limits.memory=1Gi" \
    ${karpenter_image_args[@]+"${karpenter_image_args[@]}"} \
    --wait --timeout "${HELM_TIMEOUT}"

}

phase_karpenter_gke() {
  if [[ "${INSTALL_EKS}" == false ]]; then
    log "Skipping Karpenter controller install; pass --install-eks to also install it (bring-your-own-cluster is expected to manage its own Karpenter, if any)."
    set_phase_status "${CURRENT_PHASE}" "skipped" "--install-eks not set."
    return
  fi

  require_command helm
  require_command kubectl

  local cluster_name karpenter_sa karpenter_node_sa
  cluster_name="$(get_metadata "cluster_name")"
  karpenter_sa="$(get_metadata "karpenter_service_account_email")"
  karpenter_node_sa="$(get_metadata "karpenter_node_service_account_email")"

  if [[ -z "${cluster_name}" || -z "${karpenter_sa}" || -z "${karpenter_node_sa}" ]]; then
    # Same re-read-from-Terraform-state fallback as the AWS branch, for a
    # gke-cluster phase that completed under an older installer version.
    log "cluster_name/karpenter service account emails missing from install state (likely completed under an older installer version) — reading directly from Terraform state instead."
    if [[ -z "${GCP_REGION}" || -z "${GCP_PROJECT_OPT}" ]]; then
      mark_phase_blocked "GCP region and project are required. Use --gcp-region/--gcp-project."
      return
    fi
    require_command gcloud
    require_command tofu
    require_terraform_dir "${GKE_SRC}" || return
    sync_terraform_workdir "${GKE_SRC}" "${GKE_DIR}"

    local bucket_name
    bucket_name="$(get_metadata "bootstrap_bucket")"
    if [[ -z "${bucket_name}" ]]; then
      mark_phase_blocked "Bootstrap bucket not found. Run phase 'eks-tfbe' first."
      return
    fi

    write_gke_backend_config "${bucket_name}" "${GKE_DIR}" "gke"
    tofu_init "${GKE_DIR}" -upgrade -input=false -migrate-state -force-copy

    cluster_name="$(tofu -chdir="${GKE_DIR}" output -raw cluster_name 2>/dev/null || echo "")"
    karpenter_sa="$(tofu -chdir="${GKE_DIR}" output -raw karpenter_service_account_email 2>/dev/null || echo "")"
    karpenter_node_sa="$(tofu -chdir="${GKE_DIR}" output -raw karpenter_node_service_account_email 2>/dev/null || echo "")"
    if [[ -z "${cluster_name}" || -z "${karpenter_sa}" || -z "${karpenter_node_sa}" ]]; then
      mark_phase_blocked "Could not read cluster_name/karpenter service account emails from Terraform state either. Run phase 'eks-cluster' (add --rerun-phase if it's marked done) first."
      return
    fi
    set_metadata "cluster_name" "${cluster_name}"
    set_metadata "karpenter_service_account_email" "${karpenter_sa}"
    set_metadata "karpenter_node_service_account_email" "${karpenter_node_sa}"
  fi

  helm repo add --force-update "${KARPENTER_GCP_HELM_REPO_NAME}" "${KARPENTER_GCP_HELM_REPO_URL}" >/dev/null
  helm repo update "${KARPENTER_GCP_HELM_REPO_NAME}" >/dev/null

  # CRDs are a separate chart so `helm upgrade` on the controller chart alone
  # still upgrades them — same reasoning the project's own docs give.
  helm upgrade --install karpenter-crd "${KARPENTER_GCP_HELM_REPO_NAME}/karpenter-crd" \
    --version "${KARPENTER_GCP_VERSION}" \
    --wait --timeout "${HELM_TIMEOUT}"

  helm upgrade --install karpenter "${KARPENTER_GCP_HELM_REPO_NAME}/karpenter" \
    --version "${KARPENTER_GCP_VERSION}" \
    --namespace "${KARPENTER_GCP_NAMESPACE}" \
    --create-namespace \
    --set "controller.settings.projectID=${GCP_PROJECT_OPT}" \
    --set "controller.settings.clusterLocation=${GCP_REGION}" \
    --set "controller.settings.clusterName=${cluster_name}" \
    --set "controller.settings.defaultNodepoolServiceAccount=${karpenter_node_sa}" \
    --set "credentials.enabled=false" \
    --set "serviceAccount.annotations.iam\.gke\.io/gcp-service-account=${karpenter_sa}" \
    --set "controller.resources.requests.cpu=1" \
    --set "controller.resources.requests.memory=1Gi" \
    --set "controller.resources.limits.cpu=1" \
    --set "controller.resources.limits.memory=1Gi" \
    --wait --timeout "${HELM_TIMEOUT}"
}

# Mandatory, regardless of --install-eks: eks-cluster/karpenter installing (or
# being skipped for bring-your-own-cluster) doesn't by itself prove the cluster
# is actually usable. Without this gate, a bring-your-own-cluster install with
# no working Karpenter would sail through aws-artifacts/artifacts-sync (neither
# needs it) and only fail deep inside straiker-system's chart render, via
# its NodePool templates' own `fail "Karpenter is not installed"` check — late
# and unclear compared to catching it here.
phase_k8s_preflight() {
  require_command kubectl
  if [[ "${CLOUD_PROVIDER:-aws}" != "gke" && "${INSTALL_EKS}" == true ]]; then
    ensure_k8s_ready_for_charts || return 0 # points kubectl at this install's cluster; blocked: it says why
  fi

  if ! kubectl cluster-info >/dev/null 2>&1; then
    # See ensure_k8s_ready_for_charts's comment: EKS/GKE auth shells out to
    # the matching cloud CLI on every kubectl call, so an expired session
    # (not a cluster/context problem at all) surfaces here as the same
    # generic unreachable error.
    if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
      if command -v gcloud >/dev/null 2>&1 && ! gcloud auth print-access-token >/dev/null 2>&1; then
        mark_phase_blocked "gcloud credentials are invalid or expired — that's why kubectl can't reach the cluster (GKE auth shells out to gcloud on every call). Refresh them ('gcloud auth login') and re-run."
      elif [[ "${INSTALL_EKS}" == true ]]; then
        local hint_location
        hint_location="$(get_metadata "cluster_location")"
        [[ -z "${hint_location}" ]] && hint_location="${GCP_REGION}"
        mark_phase_blocked "Kubernetes API not reachable even after eks-cluster ran. Check: gcloud container clusters get-credentials ${CLUSTER_NAME} --location ${hint_location} --project ${GCP_PROJECT_OPT}."
      else
        mark_phase_blocked "Kubernetes API not reachable. Point kubectl at your existing cluster (gcloud container clusters get-credentials <name> --location <zone-or-region> --project <project>), or re-run with --install-eks to provision one."
      fi
    else
      if command -v aws >/dev/null 2>&1 && ! aws sts get-caller-identity >/dev/null 2>&1; then
        mark_phase_blocked "AWS credentials are invalid or expired — that's why kubectl can't reach the cluster (EKS auth shells out to AWS on every call). Refresh them (e.g. 'aws sso login') and re-run."
      elif [[ "${INSTALL_EKS}" == true ]]; then
        mark_phase_blocked "Kubernetes API not reachable even after eks-cluster ran. Check: aws eks update-kubeconfig --region ${AWS_REGION} --name ${CLUSTER_NAME}."
      else
        mark_phase_blocked "Kubernetes API not reachable. Point kubectl at your existing cluster (aws eks update-kubeconfig --region <region> --name <cluster>), or re-run with --install-eks to provision one."
      fi
    fi
    return
  fi

  # A StorageClass — required for opensearch's PVC to ever bind (its
  # persistence.storageClass value is "", i.e. "use the cluster default").
  # Checked regardless of --install-eks: our own eks-cluster phase creates a
  # default one, but this is what actually catches it here instead of
  # straiker-system silently hanging for its full --wait timeout on a pod
  # that can never schedule. Prefer a real default; if there isn't one but
  # exactly one StorageClass exists at all, use it explicitly (persisted for
  # phase_straiker_system to --set) rather than making the customer go
  # mark something default by hand. Only genuinely block when it's ambiguous
  # (multiple classes, none default) or there's nothing to fall back to.
  # resolved_storage_class always ends up with a real name (used unconditionally
  # for postgres, which has no "cluster default" fallback of its own —
  # postgres.yaml's `required` fails loudly without one). fallback_storage_class
  # is only set when there's no true cluster default, since opensearch is
  # happy to rely on that mechanism directly rather than being told explicitly.
  local default_sc
  default_sc="$(kubectl get storageclass \
    -o jsonpath='{.items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")].metadata.name}' 2>/dev/null || true)"
  if [[ -n "${default_sc}" ]]; then
    log "Default StorageClass '${default_sc}' found."
    set_metadata "fallback_storage_class" ""
    set_metadata "resolved_storage_class" "${default_sc}"
  else
    local -a all_scs=()
    local all_sc_raw
    all_sc_raw="$(kubectl get storageclass -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)"
    read -r -a all_scs <<< "${all_sc_raw}"

    if [[ "${#all_scs[@]}" -eq 0 ]]; then
      mark_phase_blocked "No StorageClass found on this cluster at all. opensearch's/postgres's PersistentVolumeClaims need one to bind. Create one (e.g. an EBS-backed gp3 StorageClass), or override opensearch.persistence.storageClass/postgres.storage.storageClassName via --values."
      return
    elif [[ "${#all_scs[@]}" -eq 1 ]]; then
      log "No default StorageClass, but exactly one exists ('${all_scs[0]}') — will use it."
      set_metadata "fallback_storage_class" "${all_scs[0]}"
      set_metadata "resolved_storage_class" "${all_scs[0]}"
    else
      mark_phase_blocked "No default StorageClass, and multiple exist (${all_scs[*]}) with no way to guess which to use. Mark one default (kubectl annotate storageclass <name> storageclass.kubernetes.io/is-default-class=true --overwrite), or override opensearch.persistence.storageClass/postgres.storage.storageClassName via --values."
      return
    fi
  fi

  if [[ "${INSTALL_EKS}" == true ]]; then
    # Our own eks-cluster + karpenter phases already proved the rest works.
    return
  fi

  if ! kubectl get crd nodepools.karpenter.sh >/dev/null 2>&1; then
    mark_phase_blocked "Karpenter is not installed on this cluster (CRD 'nodepools.karpenter.sh' not found). straiker-system's NodePool templates require it. Install Karpenter first (https://karpenter.sh/docs/getting-started/), or re-run with --install-eks to have this installer manage it."
    return
  fi

  # Namespace isn't fixed — mirrors the same lookup a customer's own Karpenter
  # install might use (dedicated "karpenter" ns is the common case, but not
  # guaranteed), falling back to the "karpenter" literal if nothing is found.
  local karpenter_ns pod_count crashing
  karpenter_ns="$(kubectl get pods -A -l app.kubernetes.io/name=karpenter \
    -o jsonpath='{.items[0].metadata.namespace}' 2>/dev/null || true)"
  [[ -n "${karpenter_ns}" ]] || karpenter_ns="karpenter"

  pod_count="$(kubectl get pods -n "${karpenter_ns}" -l app.kubernetes.io/name=karpenter --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  if [[ "${pod_count}" -eq 0 ]]; then
    mark_phase_blocked "Karpenter CRDs are present, but no karpenter controller pods were found (checked namespace '${karpenter_ns}'). Check your Karpenter install, or re-run with --install-eks to have this installer manage it."
    return
  fi

  crashing="$(kubectl get pods -n "${karpenter_ns}" -l app.kubernetes.io/name=karpenter \
    -o jsonpath='{range .items[*]}{range .status.containerStatuses[*]}{.state.waiting.reason}{"\n"}{end}{end}' 2>/dev/null \
    | grep -c CrashLoopBackOff || true)"
  if [[ "${crashing}" -gt 0 ]]; then
    mark_phase_blocked "Karpenter controller pod(s) in namespace '${karpenter_ns}' are crash-looping. Check: kubectl logs -n ${karpenter_ns} -l app.kubernetes.io/name=karpenter"
    return
  fi

  log "Karpenter looks healthy in namespace '${karpenter_ns}' (CRDs present, ${pod_count} controller pod(s) running)."
}

phase_aws_artifacts() {
  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    phase_aws_artifacts_gke
    return
  fi

  # Mandatory like eks-tfbe: the ECR mirror + models bucket are needed regardless
  # of whether we provisioned the cluster or the customer brought their own.
  if [[ -z "${AWS_REGION}" ]]; then
    mark_phase_blocked "AWS region is required. Use --aws-region, AWS_REGION, or configure the AWS CLI."
    return
  fi

  require_command aws
  require_command tofu
  require_terraform_dir "${ARTIFACTS_SRC}" || return
  sync_terraform_workdir "${ARTIFACTS_SRC}" "${ARTIFACTS_DIR}"

  local bucket_name
  bucket_name="$(get_metadata "bootstrap_bucket")"
  if [[ -z "${bucket_name}" ]]; then
    bucket_name="$(resolve_bucket_name)"
  fi
  if ! aws s3api head-bucket --bucket "${bucket_name}" >/dev/null 2>&1; then
    mark_phase_blocked "Bootstrap bucket '${bucket_name}' not found. Run phase 'eks-tfbe' first."
    return
  fi

  # The pod identity association below needs the cluster to already exist in AWS
  # (ours via eks-cluster, or the customer's own) — fail with clear guidance
  # rather than a raw AWS API error from deep inside tofu apply.
  if ! aws eks describe-cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" >/dev/null 2>&1; then
    mark_phase_blocked "EKS cluster '${CLUSTER_NAME}' not found in ${AWS_REGION}. Run with --install-eks to provision one, or pass --cluster-name matching your existing cluster."
    return
  fi

  tf_state_guard "${bucket_name}" || return 0
  write_artifacts_backend_config "${bucket_name}"

  tofu_init "${ARTIFACTS_DIR}" -upgrade -input=false -migrate-state -force-copy
  tofu -chdir="${ARTIFACTS_DIR}" apply -auto-approve -input=false \
    -var="region=${AWS_REGION}" \
    -var="prefix=${TF_PREFIX}" \
    -var="cluster_name=${CLUSTER_NAME}" \
    -var="namespace=${INFRA_NAMESPACE}" \
    -var="workload_namespace=${INFRA_NAMESPACE}" \
    -var="workload_service_account_names=[\"${INFERENCE_SERVICE_ACCOUNT}\"]" \
    -var="bedrock_mode=$([ "${AI_PROVIDER_MODE}" = "bedrock" ] && echo true || echo false)" \
    -var="bifrost_service_account_name=${BIFROST_SERVICE_ACCOUNT}"

  local models_bucket ecr_registry hauler_role_arn workload_role_arn bedrock_role_arn
  models_bucket="$(tofu -chdir="${ARTIFACTS_DIR}" output -raw models_bucket_name)"
  ecr_registry="$(tofu -chdir="${ARTIFACTS_DIR}" output -raw ecr_registry)"
  hauler_role_arn="$(tofu -chdir="${ARTIFACTS_DIR}" output -raw hauler_role_arn)"
  workload_role_arn="$(tofu -chdir="${ARTIFACTS_DIR}" output -raw workload_role_arn)"
  bedrock_role_arn="$(tofu -chdir="${ARTIFACTS_DIR}" output -raw bedrock_role_arn 2>/dev/null || true)"

  set_metadata "models_bucket" "${models_bucket}"
  set_metadata "ecr_registry" "${ecr_registry}"
  set_metadata "hauler_role_arn" "${hauler_role_arn}"
  set_metadata "workload_role_arn" "${workload_role_arn}"
  if [[ -n "${bedrock_role_arn}" ]]; then set_metadata "bedrock_role_arn" "${bedrock_role_arn}"; fi
}

# AWS-managed data tier (opt-in via --data-layer). Runs after aws-artifacts:
# needs the cluster (Pod Identity associations) and the bootstrap bucket.
# The data tier's subnets, as a JSON list. Recorded at the first aws-data run and kept. An install made before it was recorded
# keeps the subnets its Terraform state already uses. Otherwise this install's own private subnets: the cluster's subnets (an
# installed cluster only uses private ones: --private-subnet-ids, or the installer VPC's), or with your own cluster its private
# ones. Before, every subnet of the VPC tagged kubernetes.io/role/internal-elb was taken, which in a shared VPC includes other
# teams' subnets.
resolve_data_subnets() {
  local bucket=$1 ids cluster_subnets
  ids="$(get_metadata "data_subnet_ids")"
  if [[ -n "${ids}" ]]; then printf '%s' "${ids}"; return 0; fi
  # An existing data state must be read: guessing instead could move every data service (and rebuild MSK). Returns 2 when it
  # exists but cannot be read.
  local head rc=0
  head="$(aws s3api head-object --bucket "${bucket}" --key s6r-onprem/data.tfstate 2>&1)" || rc=$?
  if [[ ${rc} -eq 0 ]]; then
    ids="$(aws s3 cp "s3://${bucket}/s6r-onprem/data.tfstate" - 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
ids = sorted({i.get("index_key") for r in d.get("resources", [])
              if r.get("mode") == "data" and r.get("type") == "aws_subnet" and r.get("name") == "private"
              for i in r.get("instances", []) if i.get("index_key")})
if ids:
    print(json.dumps(ids))
elif not any(r.get("mode") == "managed" and r.get("instances") for r in d.get("resources", [])):
    print("EMPTY")
' 2>/dev/null || true)"
    [[ -n "${ids}" ]] || return 2
    if [[ "${ids}" != "EMPTY" ]]; then printf '%s' "${ids}"; return 0; fi
  elif [[ "${head}" != *"404"* && "${head}" != *"Not Found"* && "${head}" != *NoSuchKey* ]]; then
    return 2
  fi
  # Your own VPC: exactly the private subnets you gave.
  if [[ "${INSTALL_EKS}" == true && -n "$(get_metadata "private_subnet_ids")" ]]; then
    get_metadata "private_subnet_ids" | python3 -c 'import json, sys; print(json.dumps([x for x in sys.stdin.read().strip().split(",") if x]))'
    return 0
  fi
  cluster_subnets="$(aws eks describe-cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" \
    --query 'cluster.resourcesVpcConfig.subnetIds' --output text 2>/dev/null | tr -s '[:space:]' ' ' | xargs)"
  [[ -n "${cluster_subnets}" ]] || return 0
  if [[ "${INSTALL_EKS}" != true ]]; then
    # Your own cluster may also list public subnets: keep the private ones (tagged internal-elb, else no public IPs on launch).
    local priv
    priv="$(aws ec2 describe-subnets --region "${AWS_REGION}" --subnet-ids ${cluster_subnets} \
      --filters "Name=tag:kubernetes.io/role/internal-elb,Values=1" --query 'Subnets[].SubnetId' --output text 2>/dev/null | xargs)"
    [[ -n "${priv}" ]] || priv="$(aws ec2 describe-subnets --region "${AWS_REGION}" --subnet-ids ${cluster_subnets} \
      --query 'Subnets[?MapPublicIpOnLaunch==`false`].SubnetId' --output text 2>/dev/null | xargs)"
    [[ -n "${priv}" ]] && cluster_subnets="${priv}"
  fi
  printf '%s' "${cluster_subnets}" | python3 -c 'import json, sys; print(json.dumps(sys.stdin.read().split()))'
}

phase_aws_data() {
  if [[ "${DATA_LAYER}" != "true" ]]; then
    log "--data-layer not set — skipping AWS data tier."
    set_phase_status "${CURRENT_PHASE}" "skipped" "--data-layer not set."
    return
  fi
  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    mark_phase_blocked "--data-layer is AWS-only."
    return
  fi
  if [[ -z "${AWS_REGION}" ]]; then
    mark_phase_blocked "AWS region is required. Use --aws-region, AWS_REGION, or configure the AWS CLI."
    return
  fi
  preflight_argus_v3_bedrock || return

  require_command aws
  require_command tofu
  require_terraform_dir "${DATA_SRC}" || return
  sync_terraform_workdir "${DATA_SRC}" "${DATA_DIR}"

  local bucket_name
  bucket_name="$(get_metadata "bootstrap_bucket")"
  if [[ -z "${bucket_name}" ]]; then
    bucket_name="$(resolve_bucket_name)"
  fi
  if ! aws s3api head-bucket --bucket "${bucket_name}" >/dev/null 2>&1; then
    mark_phase_blocked "Bootstrap bucket '${bucket_name}' not found. Run phase 'eks-tfbe' first."
    return
  fi

  if ! aws eks describe-cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" >/dev/null 2>&1; then
    mark_phase_blocked "EKS cluster '${CLUSTER_NAME}' not found in ${AWS_REGION}. Run with --install-eks to provision one, or pass --cluster-name matching your existing cluster."
    return
  fi

  # The data tier's subnets: this install's own (see resolve_data_subnets), never other subnets of a shared VPC.
  local vpc_id subnet_ids data_bucket
  vpc_id="$(aws eks describe-cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" \
    --query 'cluster.resourcesVpcConfig.vpcId' --output text)"
  data_bucket="$(get_metadata "bootstrap_bucket")"
  [[ -n "${data_bucket}" ]] || data_bucket="$(resolve_bucket_name)"
  tf_state_guard "${data_bucket}" || return 0
  if ! subnet_ids="$(resolve_data_subnets "${data_bucket}")"; then
    mark_phase_blocked "Could not read the data tier's Terraform state (s3://${data_bucket}/s6r-onprem/data.tfstate) to keep the subnets it already uses. Check S3 access, then re-run."
    return
  fi
  if [[ -z "${subnet_ids}" || "${subnet_ids}" == "[]" ]]; then
    mark_phase_blocked "Could not work out the cluster's private subnets for the data tier (aws eks describe-cluster / ec2 describe-subnets)."
    return
  fi

  # Preflight: MSK/EFS/Aurora need >=2 AZs; Aurora engine version must exist in the region.
  local azs_distinct
  azs_distinct="$(aws ec2 describe-subnets --region "${AWS_REGION}" --subnet-ids $(echo "${subnet_ids}" | python3 -c 'import json,sys; print(" ".join(json.load(sys.stdin)))') \
    --query 'Subnets[].AvailabilityZone' --output text 2>/dev/null | tr '\t' '\n' | sort -u | wc -l | tr -d ' ')"
  if [[ "${azs_distinct}" -lt 2 ]]; then
    mark_phase_blocked "The data tier needs private subnets in at least 2 AZs (found ${azs_distinct})."
    return
  fi
  # Fixed from now on: changing the subnets later would move or rebuild Aurora, OpenSearch, ElastiCache, MSK and EFS.
  set_metadata "data_subnet_ids" "${subnet_ids}"
  # Default: the newest Aurora PostgreSQL 17.x in this region (the SaaS regions run 17.11). An existing
  # cluster ignores later version changes (minor upgrades are applied by AWS). Set AURORA_ENGINE_VERSION to pin one.
  local aurora_ver="${AURORA_ENGINE_VERSION:-}"
  if [[ -z "${aurora_ver}" ]]; then
    aurora_ver="$(aws rds describe-db-engine-versions --engine aurora-postgresql --region "${AWS_REGION}" \
      --query 'DBEngineVersions[?starts_with(EngineVersion, `17.`)].EngineVersion' --output text 2>/dev/null \
      | tr '\t' '\n' | sort -V | tail -1)"
    aurora_ver="${aurora_ver:-17.11}"
  fi
  if [[ -z "$(aws rds describe-db-engine-versions --engine aurora-postgresql --engine-version "${aurora_ver}" \
      --region "${AWS_REGION}" --query 'DBEngineVersions[0].EngineVersion' --output text 2>/dev/null | grep -v '^None$')" ]]; then
    mark_phase_blocked "Aurora PostgreSQL ${aurora_ver} is not available in ${AWS_REGION}. List: aws rds describe-db-engine-versions --engine aurora-postgresql --region ${AWS_REGION} --query 'DBEngineVersions[].EngineVersion'; then set AURORA_ENGINE_VERSION."
    return
  fi

  tf_state_guard "${bucket_name}" || return 0
  write_data_backend_config "${bucket_name}"
  resolve_kms_layout
  resolve_aurora_layout
  # split: the second Aurora cluster. Passed only then: an existing single install must keep the module's default (platform only).
  local aurora_clusters_var='{platform={min_capacity=2,max_capacity=16}}'
  [[ "${AURORA_LAYOUT}" == split ]] && aurora_clusters_var='{platform={min_capacity=2,max_capacity=16},ascend={min_capacity=1,max_capacity=8}}'

  # platform-sa grants follow the services being installed: databridge delivers into customer
  # accounts (sts:AssumeRole), connect sends email (SES) unless --dns-mode private.
  local platform_assume_roles=false platform_ses_send=false
  [[ " ${PLATFORM_SERVICES} " == *" databridge "* ]] && platform_assume_roles=true
  [[ " ${PLATFORM_SERVICES} " == *" connect "* ]] && connect_ses_enabled && platform_ses_send=true

  # Pathfinder backends: remembered, one-way (a later run without the flag must not make Terraform destroy the queues and buckets).
  [[ "${PATHFINDER}" == "true" ]] && set_metadata "pathfinder" "true"
  # Surveyor: remembered, one-way, like the others.
  [[ "${SURVEYOR}" == "true" ]] && set_metadata "surveyor" "true"
  local surveyor_on=false surveyor_identities=""
  if [[ "$(get_metadata "surveyor")" == "true" ]]; then
    surveyor_on=true
    # Service accounts as the surveyor chart names them (straiker-prism, straiker-job-watcher, straiker-scanner-worker).
    surveyor_identities='"surveyor-prism": {
      "namespace": "'"${INFRA_NAMESPACE}"'",
      "service_account": "straiker-prism",
      "surveyor_data": true
    },
    "surveyor-job-watcher": {
      "namespace": "'"${INFRA_NAMESPACE}"'",
      "service_account": "straiker-job-watcher",
      "surveyor_data": true
    },
    "surveyor-worker": {
      "namespace": "'"${INFRA_NAMESPACE}"'",
      "service_account": "straiker-scanner-worker",
      "surveyor_data": true
    },'
  fi
  local pathfinder_on=false pathfinder_identities=""
  if [[ "$(get_metadata "pathfinder")" == "true" ]]; then
    pathfinder_on=true
    # Service accounts as the SaaS pathfinder charts name them (the charts' ServiceAccounts must match).
    pathfinder_identities='"pathfinder": {
      "namespace": "'"${INFRA_NAMESPACE}"'",
      "service_account": "straiker-pathfinder-sa",
      "pathfinder_data": true
    },
    "3p-ingest-api": {
      "namespace": "'"${INFRA_NAMESPACE}"'",
      "service_account": "straiker-3p-ingest-api-sa",
      "secret_prefixes_read": ["'"${CLUSTER_NAME}"'/platform/"],
      "pathfinder_data": true
    },
    "3p-scanner": {
      "namespace": "'"${INFRA_NAMESPACE}"'",
      "service_account": "straiker-3p-scanner-sa",
      "pathfinder_data": true
    },
    "bridge": {
      "namespace": "'"${INFRA_NAMESPACE}"'",
      "service_account": "straiker-bridge-sa",
      "bridge_data": true
    },'
  fi
  # The frontend always gets a role: the console's user management calls the Cognito admin APIs (without a role the
  # pod would run as the node role and be refused). It also reads and writes the DynamoDB tables and puts the audit records.
  # --saas-auth: containers for the two plain-string secrets the Cognito triggers read by name (values: phase cognito-triggers).
  local saas_auth_secrets=""
  if saas_auth_provisioned; then
    saas_auth_secrets='"platform/cognito/pat-exchange-assertion-secret": { "description": "PAT exchange assertion secret (plain string, shared with the api-gateway); read by the Cognito triggers" },
    "platform/platform-internal-s2s-key": { "description": "Foundation internal S2S key (plain string); read by the Cognito triggers", "password_length": 48 },'
  fi
  # --identity keycloak: Keycloak's own secrets (master-realm admin, the console's client secret).
  local identity_secrets=""
  if identity_keycloak; then
    identity_secrets='"identity/keycloak": {
      "description": "Keycloak: master-realm admin password and the console client secret; synced to K8s by External Secrets",
      "generated_keys": ["ADMIN_PASSWORD", "CONSOLE_CLIENT_SECRET"],
      "password_length": 40
    },'
  fi
  # Keycloak installs create no user pool: a CognitoUserAdmin statement with no pool ARNs is a malformed policy.
  local frontend_cognito_admin=true
  identity_keycloak && frontend_cognito_admin=false
  local saas_frontend_identity='"frontend": {
      "namespace": "'"${INFRA_NAMESPACE}"'",
      "service_account": "straiker-frontend",
      "cognito_admin": '"${frontend_cognito_admin}"',
      "ses_send": true,
      "artifacts_read": true,
      "saas_frontend_data": true
    },'

  # Argus v3 engine role (chart straiker-argus-v3's ServiceAccount): Bedrock for its context reviewer. Same grant as the SaaS
  # argus pods: the inference profile, the foundation model behind it, and the account's default Bedrock project (the
  # OpenAI-compatible Responses path authorizes against the project).
  local aws_account_id argus_v3_arns="" bedrock_profile
  aws_account_id="$(aws sts get-caller-identity --query Account --output text)"
  for bedrock_profile in ${ARGUS_V3_BEDROCK_PROFILES}; do
    argus_v3_arns+="\"arn:aws:bedrock:${AWS_REGION}:${aws_account_id}:inference-profile/${bedrock_profile}\", \"arn:aws:bedrock:*::foundation-model/${bedrock_profile#*.}\", "
  done
  argus_v3_arns+="\"arn:aws:bedrock:${AWS_REGION}:${aws_account_id}:project/default\""

  # Pod Identity role for the data-bootstrap Jobs (chart straiker-data's ServiceAccount).
  cat > "${DATA_DIR}/terraform.auto.tfvars.json" <<EOF
{
  "pod_identities": {
    ${saas_frontend_identity}
    ${pathfinder_identities}
    ${surveyor_identities}
    "data-bootstrap": {
      "namespace": "${INFRA_NAMESPACE}",
      "service_account": "straiker-data",
      "msk_clusters": ["bus"]
    },
    "platform": {
      "namespace": "${INFRA_NAMESPACE}",
      "service_account": "platform-sa",
      "msk_clusters": ["bus"],
      "s3_read": ["grid-artifacts"],
      "secret_prefixes_rw": ["${CLUSTER_NAME}/platform/"],
      "assume_roles": ${platform_assume_roles},
      "ses_send": ${platform_ses_send}
    },
    "grid-ingest": {
      "namespace": "${INFRA_NAMESPACE}",
      "service_account": "grid-ingest",
      "msk_clusters": ["bus"]
    },
    "eso": {
      "namespace": "${ESO_NAMESPACE}",
      "service_account": "${ESO_SERVICE_ACCOUNT}",
      "secret_prefixes_read": ["${CLUSTER_NAME}/"],
      "aurora_master_secret": true
    },
    "api-gateway": {
      "namespace": "${INFRA_NAMESPACE}",
      "service_account": "straiker-api-gateway-sa",
      "secret_keys": ["platform/api-gateway"],
      "secret_prefixes_read": ["${CLUSTER_NAME}/platform/integration/keys/"],
      "dynamodb_query": ["environment"]
    },
    "argus-v3": {
      "namespace": "${INFRA_NAMESPACE}",
      "service_account": "argus-sa",
      "msk_clusters": ["bus"],
      "secret_keys": ["argus/v3"],
      "s3_read": ["grid-artifacts"],
      "s3_write": ["grid-artifacts"],
      "bedrock_invoke": [${argus_v3_arns}]
    }
  },
  "secrets": {
    ${saas_auth_secrets}
    ${identity_secrets}
    "platform/shared": {
      "description": "Shared service keys and bootstrap admin login (Secret straiker-secrets); synced to K8s by External Secrets",
      "generated_keys": [$(printf '"%s",' ${SHARED_SECRET_PROPS} | sed 's/,$//')]
    },
    "frontend/auth": {
      "description": "Frontend session signing key; synced to K8s by External Secrets",
      "generated_keys": ["SESSION_SIGNING_KEY"],
      "password_length": 64
    },
    "platform/keys": {
      "description": "Platform-internal service-to-service key; synced to K8s by External Secrets",
      "generated_keys": ["PLATFORM_INTERNAL_S2S_API_KEY"],
      "password_length": 48
    },
    "clickhouse/credentials": {
      "description": "ClickHouse user passwords (admin, grid_query_ro, ...); synced to K8s by External Secrets",
      "generated_keys": [$(printf '"%s",' ${CLICKHOUSE_PASSWORD_USERS} | sed 's/,$//')]
    },
    "db/passwords": {
      "description": "Aurora role passwords (foundation, registry, ...); synced to K8s by External Secrets",
      "generated_keys": [$(printf '"%s",' $(db_password_roles) | sed 's/,$//')]
    },
    "platform/api-gateway": {
      "description": "api-gateway key bundle; PLATFORM_VALIDATE_KEY and SYS__ARGUS_INTERNAL_S2S_KEY are shared with foundation/registry/argus",
      "generated_keys": ["PLATFORM_VALIDATE_KEY", "PAT_EXCHANGE_ASSERTION_SECRET", "SYS__ARGUS_INTERNAL_S2S_KEY", "FOUNDATION_API_KEY"]
    },
    "argus/v3": {
      "description": "Argus v3 engine bundle (Secrets Manager source); the two service keys are copied in by the installer so they match the gateway and platform values",
      "generated_keys": ["SYS__INFERENCE_API_KEY"]
    }
  }
}
EOF

  # OpenSearch VPC domains need the service-linked role. It exists once any domain was created in the account;
  # decided once and remembered (a later "exists" must not make Terraform destroy a role it created).
  local os_slr
  os_slr="$(get_metadata "opensearch_create_slr")"
  if [[ -z "${os_slr}" ]]; then
    if aws iam get-role --role-name AWSServiceRoleForAmazonOpenSearchService >/dev/null 2>&1; then os_slr=false; else os_slr=true; fi
    set_metadata "opensearch_create_slr" "${os_slr}"
  fi

  # Lock the sign-in choice from here on (the default, cognito, when --identity was never given).
  set_metadata "identity" "$(identity_mode)"
  remember_sso_settings || return
  TF_VAR_cognito_identity_providers="$(sso_identity_providers_json)"
  # --identity keycloak: no Cognito pool at all (the provider is configured in Keycloak by phase identity).
  if identity_keycloak; then
    TF_VAR_cognito_identity_providers='{}'
    TF_VAR_cognito_pools='{}'
    export TF_VAR_cognito_pools
  fi
  export TF_VAR_cognito_identity_providers

  remember_ses_settings || return
  TF_VAR_ses_domains="$(ses_domains_json)"
  TF_VAR_ses_existing="$(ses_existing_json)"
  export TF_VAR_ses_domains TF_VAR_ses_existing
  if [[ "${pathfinder_on}" == "true" ]]; then TF_VAR_pathfinder='{}'; else TF_VAR_pathfinder='null'; fi
  export TF_VAR_pathfinder
  if [[ "${surveyor_on}" == "true" ]]; then TF_VAR_surveyor='{}'; else TF_VAR_surveyor='null'; fi
  export TF_VAR_surveyor
  # --saas-auth: the security groups first (foundation's internal load balancer needs its own before it exists), the triggers
  # themselves once the zip is uploaded and the load balancer has an address (phase cognito-triggers re-runs this phase).
  TF_VAR_cognito_trigger_network=false
  TF_VAR_cognito_triggers=null
  # Once created, the security groups stay after --no-saas-auth (foundation's NLB may still use one; destroying it would fail).
  saas_auth_provisioned && TF_VAR_cognito_trigger_network=true
  saas_auth_on && TF_VAR_cognito_triggers="$(cognito_triggers_json)"
  # Client credentials as in SaaS (Frankfurt's resource servers and scopes): one S2S app client "api" with every scope; its id and
  # secret land in Secrets Manager <cluster>/cognito/s2s/api (scripts/api-client.sh shows them).
  TF_VAR_cognito_resource_servers='{}'
  TF_VAR_cognito_s2s_clients='{}'
  if saas_auth_on; then
    TF_VAR_cognito_resource_servers='{
      "compass":      {"name": "Compass",      "scopes": {"read": "Read Only", "admin": "admin task only", "write": "Write Only"}},
      "detection_v2": {"name": "Pathfinder",   "scopes": {"read": "Read Only", "write": "Read and Write"}},
      "findings":     {"name": "Findings API", "scopes": {"write": "Add Findings"}},
      "policy":       {"name": "Policy API",   "scopes": {"read": "Read Only", "admin": "Management CRUD"}}
    }'
    TF_VAR_cognito_s2s_clients='{"api": {"scopes": ["compass/admin", "compass/read", "compass/write", "detection_v2/read", "detection_v2/write", "findings/write", "policy/admin", "policy/read"]}}'
  fi
  export TF_VAR_cognito_trigger_network TF_VAR_cognito_triggers TF_VAR_cognito_resource_servers TF_VAR_cognito_s2s_clients
  # Cognito needs its service-linked role (email.cognito-idp.amazonaws.com) to send through SES. Create it only when the
  # account has none; when it exists, keep creating it only if THIS install's Terraform state owns it (otherwise a later
  # "exists" would make Terraform destroy a role it created, and an unowned one would fail with "has been taken").
  # Init first: the state is read below, and the backend config was just rewritten (an uninitialised read fails
  # silently, looks like "not owned", and makes Terraform try to destroy the role).
  tofu_init "${DATA_DIR}" -upgrade -input=false -migrate-state -force-copy
  local cog_slr cog_role_exists=false cog_in_state=false
  aws iam get-role --role-name AWSServiceRoleForAmazonCognitoIdpEmailService >/dev/null 2>&1 && cog_role_exists=true
  # Read the list into a variable: "tofu state list | grep -q" lets grep exit early, tofu dies of SIGPIPE, and under pipefail
  # the whole test reads as "not in state" (Terraform then plans to destroy a role it owns).
  local cog_state_list
  cog_state_list="$(tofu -chdir="${DATA_DIR}" state list 2>/dev/null || true)"
  [[ "${cog_state_list}" == *"aws_iam_service_linked_role.cognito_email"* ]] && cog_in_state=true
  if [[ "${cog_role_exists}" == true && "${cog_in_state}" != true ]]; then cog_slr=false; else cog_slr=true; fi
  set_metadata "cognito_create_email_slr" "${cog_slr}"

  # Without SES the console invites through Cognito, whose invitation text needs the console link; with SES nothing changes.
  local invite_url=""
  ses_configured || invite_url="$(app_origin)"

  # $1 = cognito_use_ses (true once the SES identity is verified).
  # STRAIKER_TF_PLAN_ONLY=true: plan with exactly the same variables, apply nothing (the phase stops after the plan).
  data_apply() {
    local -a verb=(apply -auto-approve)
    [[ "${STRAIKER_TF_PLAN_ONLY:-}" == true ]] && verb=(plan)
    tofu -chdir="${DATA_DIR}" "${verb[@]}" -input=false \
      -var="region=${AWS_REGION}" \
      -var="cluster_name=${CLUSTER_NAME}" \
      -var="vpc_id=${vpc_id}" \
      -var="private_subnet_ids=${subnet_ids}" \
      -var="provision_strategy=${PROVISION_STRATEGY}" \
      -var="create_opensearch_service_linked_role=${os_slr}" \
      -var="create_cognito_email_service_linked_role=${cog_slr}" \
      -var="kms_layout=${KMS_LAYOUT}" \
      -var="aurora_clusters=${aurora_clusters_var}" \
      -var="cognito_use_ses=$1" \
      -var="cognito_invite_url=${invite_url}" \
      -var="cognito_callback_urls=[\"$(app_origin)/login/oidc/callback\"]" \
      -var="aurora={engine_version=\"${aurora_ver}\",parameter_group_family=\"aurora-postgresql${aurora_ver%%.*}\"}"
  }

  local use_ses=false
  ses_identity_verified && use_ses=true
  data_apply "${use_ses}"
  if [[ "${STRAIKER_TF_PLAN_ONLY:-}" == true ]]; then
    mark_phase_blocked "Plan only (STRAIKER_TF_PLAN_ONLY=true): nothing was applied. Review the plan above, then run the same command without it."
    return
  fi
  if [[ -n "$(get_metadata "ses_existing_arn")" && "${use_ses}" != "true" ]]; then
    log "The customer's SES identity $(get_metadata "ses_existing_arn") is not verified for sending: Cognito keeps its default sender; fix the identity, then re-run phase aws-data."
  fi

  # First run: SES was just created. Wait for its DNS records to verify (unless the zone still needs delegating),
  # then switch Cognito's mail to it; otherwise a later run of this phase does the switch.
  if [[ -n "$(get_metadata "ses_domain")" && "${use_ses}" != "true" ]]; then
    if [[ "$(get_metadata "ses_zone_mode")" == "create" ]]; then
      log "SES domain $(get_metadata "ses_domain") is not verified yet: delegate its Route53 name servers from the parent zone, then re-run phase aws-data to switch Cognito to SES."
    else
      log "Waiting for SES to verify $(get_metadata "ses_domain") (up to 10 minutes)..."
      local ses_try
      for ses_try in $(seq 1 40); do
        ses_identity_verified && break
        sleep 15
      done
      if ses_identity_verified; then
        data_apply true
      else
        log "SES has not verified $(get_metadata "ses_domain") yet; re-run phase aws-data later to switch Cognito to SES."
      fi
    fi
  fi

  out() { tofu -chdir="${DATA_DIR}" output -raw "$1" 2>/dev/null || true; }
  set_metadata "aurora_endpoint" "$(out aurora_endpoint)"
  set_metadata "aurora_reader_endpoint" "$(out aurora_reader_endpoint)"
  set_metadata "aurora_port" "$(out aurora_port)"
  set_metadata "aurora_master_secret_arn" "$(out aurora_master_secret_arn)"
  # Every other Aurora cluster ("ascend", ...) as aurora_<key>_endpoint / _reader_endpoint /
  # _master_secret_arn; "platform" keeps the original keys above.
  local aurora_clusters_json ck cf aurora_others
  aurora_clusters_json="$(tofu -chdir="${DATA_DIR}" output -json aurora_clusters 2>/dev/null || echo '{}')"
  aurora_others="$(printf '%s' "${aurora_clusters_json}" | python3 -c 'import json,sys; print(" ".join(k for k in json.load(sys.stdin) if k != "platform"))' 2>/dev/null || true)"
  set_metadata "aurora_other_clusters" "${aurora_others}"

  # Static cluster parameters (shared_preload_libraries, rds.logical_replication) only take effect
  # after a reboot. A new cluster is created with them, so nothing is pending; an existing one that
  # just got the parameter group reports "pending-reboot", and its instances are rebooted here,
  # readers first and the writer last (about a minute of writer downtime).
  local rb_cid rb_inst rb_status rb_try
  for rb_cid in $(printf '%s' "${aurora_clusters_json}" | python3 -c 'import json,sys; print(" ".join(v.get("id","") for v in json.load(sys.stdin).values()))' 2>/dev/null || true); do
    for rb_inst in \
      $(aws rds describe-db-clusters --db-cluster-identifier "${rb_cid}" --region "${AWS_REGION}" --query 'DBClusters[0].DBClusterMembers[?IsClusterWriter==`false`].DBInstanceIdentifier' --output text 2>/dev/null || true) \
      $(aws rds describe-db-clusters --db-cluster-identifier "${rb_cid}" --region "${AWS_REGION}" --query 'DBClusters[0].DBClusterMembers[?IsClusterWriter==`true`].DBInstanceIdentifier' --output text 2>/dev/null || true); do
      rb_status=""
      for rb_try in 1 2 3 4 5 6 7 8 9 10 11 12; do
        rb_status="$(aws rds describe-db-instances --db-instance-identifier "${rb_inst}" --region "${AWS_REGION}" \
          --query 'DBInstances[0].DBParameterGroups[0].ParameterApplyStatus' --output text 2>/dev/null || true)"
        [[ "${rb_status}" == "applying" ]] || break
        sleep 10
      done
      if [[ "${rb_status}" == "pending-reboot" ]]; then
        log "Rebooting Aurora instance '${rb_inst}' to apply static cluster parameters..."
        aws rds reboot-db-instance --db-instance-identifier "${rb_inst}" --region "${AWS_REGION}" >/dev/null
        aws rds wait db-instance-available --db-instance-identifier "${rb_inst}" --region "${AWS_REGION}"
      fi
    done
  done

  for ck in ${aurora_others}; do
    for cf in endpoint reader_endpoint master_secret_arn; do
      set_metadata "aurora_${ck}_${cf}" "$(printf '%s' "${aurora_clusters_json}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["'"${ck}"'"]["'"${cf}"'"])' 2>/dev/null || true)"
    done
  done
  set_metadata "data_redis_endpoint" "$(tofu -chdir="${DATA_DIR}" output -json cache_endpoints 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); c=d.get("main") or next(iter(d.values()), {}); print(c.get("address",""))' 2>/dev/null || true)"
  # Node-based Valkey group for iris (SaaS shape); empty when the stack predates it.
  set_metadata "iris_redis_endpoint" "$(tofu -chdir="${DATA_DIR}" output -json redis_replication_groups 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("iris",{}).get("primary_endpoint",""))' 2>/dev/null || true)"
  set_metadata "iris_redis_secret_name" "$(tofu -chdir="${DATA_DIR}" output -json redis_replication_groups 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("iris",{}).get("secret_name",""))' 2>/dev/null || true)"
  set_metadata "opensearch_endpoint" "$(tofu -chdir="${DATA_DIR}" output -json opensearch_domains 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("main",{}).get("endpoint",""))' 2>/dev/null || true)"
  set_metadata "opensearch_secret_name" "$(tofu -chdir="${DATA_DIR}" output -json opensearch_domains 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("main",{}).get("secret_name",""))' 2>/dev/null || true)"
  local cognito_json
  cognito_json="$(tofu -chdir="${DATA_DIR}" output -json cognito_pools 2>/dev/null || echo '{}')"
  for cf in pool_id issuer client_id secret_name admin_secret_name saml_acs_url entity_id oidc_redirect_uri; do
    set_metadata "cognito_${cf}" "$(printf '%s' "${cognito_json}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("main",{}).get("'"${cf}"'",""))' 2>/dev/null || true)"
  done
  if saas_auth_on; then
    set_metadata "cognito_lambda_sg" "$(tofu -chdir="${DATA_DIR}" output -json cognito_trigger_network 2>/dev/null | python3 -c 'import json,sys; print((json.load(sys.stdin) or {}).get("lambda_security_group_id",""))' 2>/dev/null || true)"
    set_metadata "cognito_u2s_client_id" "$(tofu -chdir="${DATA_DIR}" output -raw cognito_u2s_client_id 2>/dev/null || true)"
    set_metadata "cognito_s2s_secret" "$(tofu -chdir="${DATA_DIR}" output -json cognito_s2s_clients 2>/dev/null | python3 -c 'import json,sys; print((json.load(sys.stdin) or {}).get("api",{}).get("secret_name",""))' 2>/dev/null || true)"
    set_metadata "foundation_nlb_sg" "$(tofu -chdir="${DATA_DIR}" output -json cognito_trigger_network 2>/dev/null | python3 -c 'import json,sys; print((json.load(sys.stdin) or {}).get("nlb_security_group_id",""))' 2>/dev/null || true)"
  fi
  identity_keycloak || write_sso_handoff
  local saas_json cf
  saas_json="$(tofu -chdir="${DATA_DIR}" output -json saas_frontend 2>/dev/null || echo '{}')"
  for cf in dynamodb_table_name dynamodb_guardrails_table_name audit_logs_stream; do
    set_metadata "saas_${cf}" "$(printf '%s' "${saas_json}" | python3 -c 'import json,sys; print((json.load(sys.stdin) or {}).get("'"${cf}"'",""))' 2>/dev/null || true)"
  done
  set_metadata "artifacts_bucket" "$(tofu -chdir="${DATA_DIR}" output -raw artifacts_bucket 2>/dev/null || true)"
  if [[ "${pathfinder_on}" == "true" ]]; then
    # Queue URLs, stream names and bucket names for the pathfinder charts (read back with get_metadata "pathfinder_<name>").
    local pf_json pf_key
    pf_json="$(tofu -chdir="${DATA_DIR}" output -json pathfinder 2>/dev/null || echo '{}')"
    for pf_key in queue_urls.pathfinder queue_urls.ingest stream_names.turns stream_names.turns-flagged stream_names.detection-events \
      stream_arns.turns stream_arns.turns-flagged stream_arns.detection-events \
      bucket_names.kb-artifacts bucket_names.skywalker bucket_names.cosmos; do
      set_metadata "pathfinder_${pf_key//./_}" "$(printf '%s' "${pf_json}" | python3 -c 'import json,sys; g,k=sys.argv[1].split(".",1); print(((json.load(sys.stdin) or {}).get(g) or {}).get(k,""))' "${pf_key}" 2>/dev/null || true)"
    done
  fi
  if [[ "${surveyor_on}" == "true" ]]; then
    set_metadata "surveyor_blob_url" "$(tofu -chdir="${DATA_DIR}" output -json surveyor 2>/dev/null | python3 -c 'import json,sys; print((json.load(sys.stdin) or {}).get("blob_url",""))' 2>/dev/null || true)"
  fi
  local ses_json
  ses_json="$(tofu -chdir="${DATA_DIR}" output -json ses_domains 2>/dev/null || echo '{}')"
  set_metadata "ses_sender" "$(printf '%s' "${ses_json}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("main",{}).get("sender",""))' 2>/dev/null || true)"
  if [[ -n "$(get_metadata "ses_existing_arn")" ]]; then
    set_metadata "ses_sender" "$(get_metadata "ses_from")"
  fi
  set_metadata "ses_name_servers" "$(printf '%s' "${ses_json}" | python3 -c 'import json,sys; print(" ".join(json.load(sys.stdin).get("main",{}).get("name_servers",[])))' 2>/dev/null || true)"
  set_metadata "msk_cluster_arn" "$(tofu -chdir="${DATA_DIR}" output -json msk_cluster_arns 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("bus") or next(iter(d.values()), ""))' 2>/dev/null || true)"
  set_metadata "efs_file_system_id" "$(tofu -chdir="${DATA_DIR}" output -json efs_file_system_ids 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("models") or next(iter(d.values()), ""))' 2>/dev/null || true)"
  set_metadata "grid_artifacts_bucket" "$(tofu -chdir="${DATA_DIR}" output -json s3_bucket_names 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("grid-artifacts",""))' 2>/dev/null || true)"
  set_metadata "dynamodb_environment_table" "$(tofu -chdir="${DATA_DIR}" output -json dynamodb_table_names 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("environment",""))' 2>/dev/null || true)"
  set_metadata "data_kms_key_arn" "$(tofu -chdir="${DATA_DIR}" output -json kms_key_arns 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("data",""))' 2>/dev/null || true)"
}

# GCP equivalent. Stores the Artifact Registry host under the SAME
# "ecr_registry" metadata key the AWS branch uses (and every downstream
# phase already reads) rather than a parallel gke-specific key — it's
# already just "the destination registry" regardless of cloud, matching
# charts/straiker-artifact's own ecrRegistry value reuse.
phase_aws_artifacts_gke() {
  if [[ -z "${GCP_REGION}" || -z "${GCP_PROJECT_OPT}" ]]; then
    mark_phase_blocked "GCP region and project are required. Use --gcp-region/--gcp-project."
    return
  fi

  require_command gcloud
  require_command tofu
  require_terraform_dir "${GCP_ARTIFACTS_SRC}" || return
  sync_terraform_workdir "${GCP_ARTIFACTS_SRC}" "${GCP_ARTIFACTS_DIR}"

  local bucket_name
  bucket_name="$(get_metadata "bootstrap_bucket")"
  if [[ -z "${bucket_name}" ]]; then
    mark_phase_blocked "Bootstrap bucket not found in state. Run phase 'eks-tfbe' first."
    return
  fi

  # Workload Identity bindings below don't require the cluster to already
  # exist the way EKS Pod Identity associations do (they bind a K8s SA
  # identity that doesn't need to be validated against a live cluster at
  # apply time) — so unlike the AWS branch, there's no equivalent
  # "describe-cluster or fail" precondition needed here.

  write_gke_backend_config "${bucket_name}" "${GCP_ARTIFACTS_DIR}" "artifacts"

  tofu_init "${GCP_ARTIFACTS_DIR}" -upgrade -input=false -migrate-state -force-copy
  tofu -chdir="${GCP_ARTIFACTS_DIR}" apply -auto-approve -input=false \
    -var="region=${GCP_REGION}" \
    -var="project_id=${GCP_PROJECT_OPT}" \
    -var="prefix=${TF_PREFIX}" \
    -var="cluster_name=${CLUSTER_NAME}" \
    -var="namespace=${INFRA_NAMESPACE}" \
    -var="workload_namespace=${INFRA_NAMESPACE}" \
    -var="workload_service_account_names=[\"${INFERENCE_SERVICE_ACCOUNT}\"]"

  local models_bucket registry_host hauler_sa workload_sa
  models_bucket="$(tofu -chdir="${GCP_ARTIFACTS_DIR}" output -raw models_bucket_name)"
  registry_host="$(tofu -chdir="${GCP_ARTIFACTS_DIR}" output -raw artifact_registry_host)"
  hauler_sa="$(tofu -chdir="${GCP_ARTIFACTS_DIR}" output -raw hauler_service_account_email)"
  workload_sa="$(tofu -chdir="${GCP_ARTIFACTS_DIR}" output -raw workload_service_account_email)"

  set_metadata "models_bucket" "${models_bucket}"
  set_metadata "ecr_registry" "${registry_host}"
  set_metadata "hauler_service_account_email" "${hauler_sa}"
  set_metadata "workload_service_account_email" "${workload_sa}"
}

# Resolves the customer's SKU/tier from the artifact broker. Echoes "base"
# if it can't be determined — a safe default, since sku: "base" images in
# charts/straiker-artifact are always attempted regardless, and this only
# widens or narrows what else gets attempted.
fetch_customer_sku_bearer() {
  local sku
  sku="$(curl -sf -H "Authorization: Bearer ${STRAIKER_CUSTOMER_KEY}" -H "X-Customer-Email: $(straiker_customer_email)" "${ARTIFACT_BROKER_WHOAMI_URL}" 2>/dev/null \
    | python3 -c 'import json,sys; print(json.load(sys.stdin).get("tier",""))' 2>/dev/null)"
  echo "${sku:-base}"
}

# Reports one artifact-sync Job's status. Echoes "complete", "failed", or
# "running" and logs a human-readable line; never touches the Job itself — it
# was already created (or not) by this phase's helm install below.
check_artifact_job() {
  local name=$1
  if ! kubectl get job "${name}" -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then
    log "Job '${name}': not found yet."
    echo "running"
    return
  fi

  local complete failed
  complete="$(kubectl get job "${name}" -n "${INFRA_NAMESPACE}" \
    -o jsonpath='{.status.conditions[?(@.type=="Complete")].status}' 2>/dev/null || echo "")"
  if [[ "${complete}" == "True" ]]; then
    log "Job '${name}': complete."
    echo "complete"
    return
  fi

  failed="$(kubectl get job "${name}" -n "${INFRA_NAMESPACE}" \
    -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}' 2>/dev/null || echo "")"
  if [[ "${failed}" == "True" ]]; then
    log "Job '${name}': FAILED (exhausted retries). Check: kubectl logs job/${name} -n ${INFRA_NAMESPACE}"
    echo "failed"
    return
  fi

  log "Job '${name}': still running. Watch live: kubectl logs -f job/${name} -n ${INFRA_NAMESPACE}"
  echo "running"
}

# --release-dir: loads a release downloaded from Distr into this install's ECR and models bucket, from this machine.
# Replaces the in-cluster mirror/model-sync Jobs (no Straiker registry, bucket or broker token involved). Images go to
# "<registry>/<prefix>/<repo>:<tag>" exactly where those Jobs would put them; models to s3://<bucket>/models/<name>/.
# Idempotent: an image already in ECR with the release's digest is skipped; aws s3 sync only uploads what differs.
# release_push_images <ecr_registry_prefixed> [repo...]: copy the release's images into ECR (all of them, or only the named
# repositories), skipping any already there with the same digest. On failure: mark_phase_blocked and return 1.
release_push_images() {
  local ecr_registry_prefixed=$1
  shift
  local manifest="${RELEASE_DIR}/release.json" ecr_host="${ecr_registry_prefixed%%/*}"
  if ! aws ecr get-login-password --region "${AWS_REGION}" | oras login "${ecr_host}" -u AWS --password-stdin >/dev/null 2>&1; then
    mark_phase_blocked "Could not log in to ECR ${ecr_host} with oras. Check AWS credentials for region ${AWS_REGION}."
    return 1
  fi

  local repo tag digest got n=0 total
  total="$(python3 -c '
import json,sys
want = set(sys.argv[2:])
print(sum(1 for i in json.load(open(sys.argv[1]))["images"] if not want or i["repo"] in want))' "${manifest}" "$@")"
  while IFS=$'\t' read -r repo tag digest; do
    n=$((n + 1))
    [[ -d "${RELEASE_DIR}/images/${repo}/${tag}" ]] || { mark_phase_blocked "Image ${repo}:${tag} is missing from ${RELEASE_DIR}/images. Re-run scripts/straiker-release.sh pull."; return 1; }
    got="$(oras manifest fetch --descriptor "${ecr_registry_prefixed}/${repo}:${tag}" 2>/dev/null \
      | python3 -c 'import json,sys; print(json.load(sys.stdin).get("digest",""))' 2>/dev/null || true)"
    if [[ "${got}" == "${digest}" ]]; then
      log "  [${n}/${total}] ${repo}:${tag} already in ECR."
      continue
    fi
    log "  [${n}/${total}] ${repo}:${tag} -> ECR"
    if ! oras cp --from-oci-layout "${RELEASE_DIR}/images/${repo}/${tag}:${tag}" "${ecr_registry_prefixed}/${repo}:${tag}" >/dev/null; then
      mark_phase_blocked "Could not push ${repo}:${tag} to ${ecr_registry_prefixed}. Does the ECR repository '${TF_PREFIX}/${repo}' exist (terraform/aws/artifacts image_names)?"
      return 1
    fi
  done < <(python3 -c '
import json,sys
want = set(sys.argv[2:])
for i in json.load(open(sys.argv[1]))["images"]:
    if not want or i["repo"] in want:
        print("\t".join([i["repo"], i["tag"], i["digest"]]))' "${manifest}" "$@")
}

# --release-dir: Karpenter and External Secrets install before phase artifacts-sync loads the release into ECR, so their
# phases push their own image from the release first (third_party_image_args then points the chart at it). Without
# --release-dir, or a release without that image, nothing happens and the chart pulls its public image.
release_preload_image() {
  local repo=$1 registry
  [[ -n "${RELEASE_DIR}" && "${CLOUD_PROVIDER}" != "gke" ]] || return 0
  [[ -s "${RELEASE_DIR}/release.json" ]] || { mark_phase_blocked "--release-dir '${RELEASE_DIR}' has no release.json. Run scripts/straiker-release.sh pull first."; return 1; }
  registry="$(get_metadata "ecr_registry")"
  if [[ -z "${registry}" ]]; then
    if airgap_on; then mark_phase_blocked "No ECR registry in the install state yet (phase aws-artifacts), so ${repo} cannot be loaded; an air-gapped install has no public registry to fall back to."; return 1; fi
    log "WARNING: no ECR registry in install state yet (phase aws-artifacts); ${repo} comes from its public registry."
    return 0
  fi
  if ! python3 -c 'import json,sys; sys.exit(0 if any(i["repo"] == sys.argv[2] for i in json.load(open(sys.argv[1]))["images"]) else 1)' \
      "${RELEASE_DIR}/release.json" "${repo}"; then
    if airgap_on; then mark_phase_blocked "The release in ${RELEASE_DIR} has no ${repo} image, and an air-gapped install has no public registry to fall back to. Use a release built from the same installer version."; return 1; fi
    log "WARNING: the release in ${RELEASE_DIR} has no ${repo} image; it comes from its public registry."
    return 0
  fi
  require_command oras
  log "Loading ${repo} from the release into ECR before its chart is installed."
  release_push_images "$(docker_registry_with_prefix "${registry}")" "${repo}"
}

release_load_artifacts() {
  local ecr_registry_prefixed=$1 models_bucket=$2 manifest="${RELEASE_DIR}/release.json"
  require_command aws
  require_command oras
  require_command python3
  [[ -s "${manifest}" ]] || { mark_phase_blocked "--release-dir '${RELEASE_DIR}' has no release.json. Run scripts/straiker-release.sh pull first."; return 1; }

  # The charts, and mirrored_image_tag, take their tags from THIS checkout; the release holds the images of the commit it was built from.
  # A mismatch ends as ImagePullBackOff hours later, so stop now. (Both are in the installer folder the release ships.)
  local missing_imgs
  missing_imgs="$(python3 - "${manifest}" "${CHARTS_ROOT}/straiker-artifact/values.yaml" <<'PY' 2>/dev/null || true
import json, re, sys
rel = {(i["repo"], str(i["tag"])) for i in json.load(open(sys.argv[1]))["images"]}
cur_repo = cur_tag = None
want = set()
for line in open(sys.argv[2]):
    m = re.match(r"\s*tag:\s*[\"']?([^\"'\s#]+)", line)
    if m: cur_tag = m.group(1)
    m = re.match(r"\s*destRepository:\s*(\S+)", line)
    if m and cur_tag: want.add((m.group(1), cur_tag))
print(", ".join(sorted(f"{r}:{t}" for r, t in want - rel)))
PY
)"
  if [[ -n "${missing_imgs}" ]]; then
    mark_phase_blocked "This installer needs images that are not in the release in ${RELEASE_DIR}: ${missing_imgs}. The release and the installer come from different versions; use the installer folder inside the release (${RELEASE_DIR}/installer), or ask Straiker for a matching release."
    return 1
  fi
  # The next phases need the namespace, and the in-cluster copy path (which used to create it) does not run.
  ensure_k8s_ready_for_charts || return 1
  kubectl create namespace "${INFRA_NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

  local total
  total="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["images"]))' "${manifest}")"
  log "Loading ${total} images from ${RELEASE_DIR}/images into ${ecr_registry_prefixed}..."
  release_push_images "${ecr_registry_prefixed}" || return 1

  local models=() m
  while IFS= read -r m; do [[ -n "${m}" ]] && models+=("${m}"); done < <(inference_models_for_products)
  for m in "${models[@]}"; do
    [[ -d "${RELEASE_DIR}/models/${m}" ]] || { mark_phase_blocked "Model '${m}' is missing from ${RELEASE_DIR}/models. Re-run scripts/straiker-release.sh pull."; return 1; }
    log "Uploading model '${m}' to s3://${models_bucket}/models/${m}/ (only changed files)..."
    aws s3 sync "${RELEASE_DIR}/models/${m}/" "s3://${models_bucket}/models/${m}/" \
      --region "${AWS_REGION}" --exclude '.straiker-done-*' --delete --only-show-errors \
      || { mark_phase_blocked "Uploading model '${m}' to s3://${models_bucket} failed. Re-run the same command to continue."; return 1; }
  done
  log "Release ${RELEASE_DIR} loaded: ${total} images in ECR, ${#models[@]} model(s) in s3://${models_bucket}/models/."
  # The in-cluster copy path creates the namespace; this one does not run it, and the next phases need it.
  kubectl create namespace "${INFRA_NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
}

# Installs the straiker-artifact chart (mirror + model-sync Jobs) and blocks
# the installer here until both report complete — straiker-system's workloads
# pull images through the ECR mirror these Jobs populate, so it must not run first.
phase_artifacts_sync() {
  require_command helm
  require_command kubectl

  # This phase gets re-invoked every time the installer is re-run while it's
  # blocked (that's not "already done" — Jobs can run for hours), but re-running
  # the setup below on every one of those check-ins would re-prompt for the
  # credential and `helm upgrade --install` again, bumping the release revision
  # and disturbing already-running Jobs for no reason. So: once the release
  # exists, later invocations skip straight to polling. --rerun-phase forces a
  # real redo (e.g. to fix a bad credential).
  if [[ -n "${RELEASE_DIR}" ]]; then
    local rel_ecr rel_bucket
    rel_ecr="$(get_metadata "ecr_registry")"
    rel_bucket="$(get_metadata "models_bucket")"
    if [[ -z "${rel_ecr}" || -z "${rel_bucket}" ]]; then
      mark_phase_blocked "Missing ecr_registry/models_bucket from install state. Run phase 'aws-artifacts' first."
      return
    fi
    # "if !": a load problem is reported with mark_phase_blocked (re-runnable), not as a failed phase.
    if ! release_load_artifacts "$(docker_registry_with_prefix "${rel_ecr}")" "${rel_bucket}"; then
      return
    fi
    # Bifrost in the release is already the multi-arch upstream index (publish-to-distr.sh), so no override is needed.
    return
  fi

  if [[ "${FORCE_RERUN}" != true ]] && helm status "${ARTIFACT_RELEASE}" --namespace "${INFRA_NAMESPACE}" >/dev/null 2>&1; then
    log "Release '${ARTIFACT_RELEASE}' already installed — checking progress (use --rerun-phase to force reinstall)."
  else
    ensure_k8s_ready_for_charts || return

    local ecr_registry models_bucket ecr_registry_prefixed
    ecr_registry="$(get_metadata "ecr_registry")"
    models_bucket="$(get_metadata "models_bucket")"
    if [[ -z "${ecr_registry}" || -z "${models_bucket}" ]]; then
      mark_phase_blocked "Missing ecr_registry/models_bucket from install state. Run phase 'aws-artifacts' first."
      return
    fi
    # ECR repos live under "<registry>/<prefix>/..." (see terraform/aws/artifacts),
    # so the mirror destination and the chart's pull registry must both include
    # the prefix — "<registry>/<prefix>" is itself a valid registry value.
    ecr_registry_prefixed="$(docker_registry_with_prefix "${ecr_registry}")"

    local artifact_chart_ref="${HELM_REPO_NAME}/${ARTIFACT_CHART_NAME}"
    local local_artifact_chart="${CHARTS_ROOT}/${ARTIFACT_CHART_NAME}"
    # Prefer the in-workspace chart when present so local fixes apply immediately
    # during installer development/testing; fall back to the published repo
    # chart for bundle-only installs.
    if [[ -d "${local_artifact_chart}" ]]; then
      artifact_chart_ref="${local_artifact_chart}"
      log "Using local artifact chart at '${artifact_chart_ref}'."
    else
      helm repo add --force-update "${HELM_REPO_NAME}" "${HELM_REPO_URL}" >/dev/null
      helm repo update "${HELM_REPO_NAME}" >/dev/null
    fi

    kubectl create namespace "${INFRA_NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

    local credential_json
    credential_json="$(python3 -c 'import json,sys; print(json.dumps({"api_key": sys.argv[1], "customer_email": sys.argv[2]}))' "${STRAIKER_CUSTOMER_KEY}" "$(straiker_customer_email)")"
    kubectl create secret generic "${STRAIKER_CREDENTIAL_SECRET_NAME}" \
      --namespace "${INFRA_NAMESPACE}" \
      --from-literal="key.json=${credential_json}" \
      --dry-run=client -o yaml | kubectl apply -f - >/dev/null

    local customer_sku
    customer_sku="$(fetch_customer_sku_bearer)"
    log "Detected customer sku '${customer_sku}' from credential (drives which images are attempted)."

    # Job.spec.template is immutable in Kubernetes — if a Job from a previous
    # attempt already exists (e.g. its pod got stuck Pending on a taint before
    # this chart had the right toleration), `helm upgrade` cannot patch it in
    # place; it would just silently leave the stale Job/pod as-is. Delete first
    # so the upgrade below always creates a fresh Job from the current template.
    kubectl delete job straiker-artifact-image-mirror straiker-artifact-model-sync \
      --namespace "${INFRA_NAMESPACE}" --ignore-not-found >/dev/null

    local artifact_cmd=(
      helm upgrade --install "${ARTIFACT_RELEASE}" "${artifact_chart_ref}"
      --namespace "${INFRA_NAMESPACE}"
      --create-namespace
      --set "straikerCredentialSecretName=${STRAIKER_CREDENTIAL_SECRET_NAME}"
      --set "ecrRegistry=${ecr_registry_prefixed}"
      --set "modelsBucket=${models_bucket}"
      --set "customerSku=${customer_sku}"
      --set "imageMirror.enabled=true"
      --set "modelSync.enabled=true"
    )
    # Only sync the models the selected products actually need (same
    # inference_models_for_products mapping phase_straiker_inference's
    # per-model release loop uses) rather than every model this chart knows
    # about — each one is ~10GB, and most installs only ever deploy a
    # subset. Helm's --set "{a,b,c}" list syntax, comma-joined from the
    # same function output, not a second hardcoded model list.
    local sync_models=()
    local sync_model_line
    while IFS= read -r sync_model_line; do
      [[ -n "${sync_model_line}" ]] && sync_models+=("${sync_model_line}")
    done < <(inference_models_for_products)
    if [[ ${#sync_models[@]} -gt 0 ]]; then
      local sync_models_csv
      sync_models_csv="$(IFS=','; echo "${sync_models[*]}")"
      artifact_cmd+=(--set "modelSync.enabledModels={${sync_models_csv}}")
    fi
    if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
      artifact_cmd+=(--set "cloudProvider=gke")
      local hauler_sa
      hauler_sa="$(get_metadata "hauler_service_account_email")"
      if [[ -n "${hauler_sa}" ]]; then
        artifact_cmd+=(--set "gcpServiceAccountEmail=${hauler_sa}")
      fi
    fi
    # Not --wait: these Jobs can run for hours (large model syncs) and must not
    # block this command synchronously. set -e + the ERR trap already mark this
    # phase "failed" and abort if the helm command itself errors; the polling
    # below separately catches the Jobs themselves failing after being created.
    "${artifact_cmd[@]}"
  fi

  local pending=false failed=false status

  status="$(check_artifact_job "straiker-artifact-image-mirror")"
  [[ "${status}" == "failed" ]] && failed=true
  [[ "${status}" != "complete" ]] && pending=true

  status="$(check_artifact_job "straiker-artifact-model-sync")"
  [[ "${status}" == "failed" ]] && failed=true
  [[ "${status}" != "complete" ]] && pending=true

  if [[ "${failed}" == true ]]; then
    mark_phase_blocked "Artifact sync FAILED (a Job exhausted its retries) — see the kubectl logs hint above. straiker-system will not run until this is resolved. Fix the underlying issue, delete the failed Job(s) in namespace '${INFRA_NAMESPACE}', then re-run --phase artifacts-sync."
    return
  fi

  if [[ "${pending}" == true ]]; then
    mark_phase_blocked "Artifact sync still running in-cluster (it survives this command exiting). straiker-system will not run until this completes. Re-run --phase artifacts-sync any time to check again."
    return
  fi

  ensure_multiarch_images
}

# Opt-in, off by default (nothing changes for existing installs). Set
#   MULTIARCH_OVERRIDES="<repo>:<tag>=<upstream-ref> [...]"   (space-separated)
# e.g. "maximhq/bifrost:v1.6.7=docker.io/maximhq/bifrost:v1.6.7".
# Some images in the Straiker artifact mirror are single-arch (amd64) while this
# cluster's shared pool is arm64 (Graviton), so those pods die with "exec format
# error". Once the mirror Job has finished, any listed image whose copy in THIS
# account's ECR lacks arm64 is replaced by the full multi-arch index copied
# straight from the upstream ref. Only this account's ECR is written; the Straiker
# mirror is untouched. Re-applied on every artifacts-sync pass, because re-running
# the mirror Job copies the single-arch image back over it. Needs `crane` locally.
ensure_multiarch_images() {
  # Not set at all (a direct run, not through install-data-layer.sh): default to the Bifrost fix, which every Graviton install needs.
  # Set but empty (--multiarch-override none) stays off.
  if [[ -z "${MULTIARCH_OVERRIDES+x}" ]]; then
    local bifrost_tag
    bifrost_tag="$(awk '/onprem-base\/maximhq\/bifrost/{f=1;next} f&&/tag:/{print $2; exit}' "${CHARTS_ROOT}/straiker-artifact/values.yaml" 2>/dev/null || true)"
    [[ -n "${bifrost_tag}" ]] && MULTIARCH_OVERRIDES="maximhq/bifrost:${bifrost_tag}=docker.io/maximhq/bifrost:${bifrost_tag}"
  fi
  [[ -n "${MULTIARCH_OVERRIDES:-}" ]] || return 0
  if ! command -v crane >/dev/null 2>&1; then
    log "WARN  MULTIARCH_OVERRIDES is set but 'crane' is not installed (brew install crane); skipping the multi-arch fix."
    return 0
  fi

  local ecr_registry registry_prefixed entry dest_ref upstream archs
  ecr_registry="$(get_metadata "ecr_registry")"
  [[ -n "${ecr_registry}" ]] || return 0
  registry_prefixed="$(docker_registry_with_prefix "${ecr_registry}")"
  aws ecr get-login-password --region "${AWS_REGION}" \
    | crane auth login "${ecr_registry}" -u AWS --password-stdin >/dev/null

  for entry in ${MULTIARCH_OVERRIDES}; do
    dest_ref="${registry_prefixed}/${entry%%=*}"
    upstream="${entry#*=}"
    archs="$(crane manifest "${dest_ref}" 2>/dev/null \
      | python3 -c 'import sys,json; m=json.load(sys.stdin); print("\n".join((x.get("platform") or {}).get("architecture","") for x in m.get("manifests",[])))' 2>/dev/null || true)"
    if [[ -z "${archs}" ]]; then
      archs="$(crane config "${dest_ref}" 2>/dev/null \
        | python3 -c 'import sys,json; print(json.load(sys.stdin).get("architecture",""))' 2>/dev/null || true)"
    fi
    if printf '%s\n' "${archs}" | grep -qx arm64; then
      log "Multi-arch OK: ${dest_ref} already includes arm64."
      continue
    fi
    log "Multi-arch fix: ${dest_ref} lacks arm64 (has: $(printf '%s' "${archs}" | tr '\n' ' ')); copying from ${upstream}..."
    crane copy "${upstream}" "${dest_ref}"
  done
}

# Helm refuses to manage a resource that already exists but wasn't created by
# it (missing meta.helm.sh/release-* ownership metadata) — a real scenario on
# bring-your-own clusters that already have overlapping cluster-scoped
# resources (e.g. an existing NVIDIA GPU Operator's RuntimeClass named
# "nvidia", the chart's own default name). Annotating/labeling it for adoption
# is Helm's own documented fix; do it proactively here so this doesn't fail
# the install every time instead of once. namespace="" for cluster-scoped kinds.
adopt_existing_resource() {
  local kind=$1 name=$2 namespace=$3
  local -a ns_args=()
  [[ -n "${namespace}" ]] && ns_args=(--namespace "${namespace}")

  if ! kubectl get "${kind}" "${name}" ${ns_args[@]+"${ns_args[@]}"} >/dev/null 2>&1; then
    return 0
  fi

  # Both annotations must match, not just release-name — a resource adopted
  # under a previous INFRA_NAMESPACE (e.g. after a namespace rename) still has
  # the same release-name but a stale release-namespace, which Helm's own
  # ownership check rejects just as hard as an entirely unmanaged resource.
  local owner owner_ns
  owner="$(kubectl get "${kind}" "${name}" ${ns_args[@]+"${ns_args[@]}"} \
    -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}' 2>/dev/null || true)"
  owner_ns="$(kubectl get "${kind}" "${name}" ${ns_args[@]+"${ns_args[@]}"} \
    -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-namespace}' 2>/dev/null || true)"
  [[ "${owner}" == "${INFRA_RELEASE}" && "${owner_ns}" == "${INFRA_NAMESPACE}" ]] && return 0

  log "Adopting existing ${kind} '${name}' into release '${INFRA_RELEASE}/${INFRA_NAMESPACE}' (unmanaged, or owned under a stale namespace)."
  kubectl annotate "${kind}" "${name}" ${ns_args[@]+"${ns_args[@]}"} \
    "meta.helm.sh/release-name=${INFRA_RELEASE}" \
    "meta.helm.sh/release-namespace=${INFRA_NAMESPACE}" --overwrite >/dev/null
  kubectl label "${kind}" "${name}" ${ns_args[@]+"${ns_args[@]}"} \
    "app.kubernetes.io/managed-by=Helm" --overwrite >/dev/null
}

phase_straiker_system() {
  require_command helm
  require_command kubectl

  # Known collision: charts/straiker-system's default nvidia.runtimeClass.name
  # ("nvidia") often already exists on clusters with GPU support pre-configured
  # (e.g. NVIDIA GPU Operator). Only covers that default name — a customer
  # overriding it via --values to something else would need the same manual
  # `kubectl annotate`/`kubectl label` fix for their custom name.
  adopt_existing_resource "runtimeclass" "nvidia" ""

  # Same class of collision for Karpenter's own cluster-scoped resources —
  # NodePool/EC2NodeClass (or GCENodeClass, on gke) have no namespace of
  # their own, so a prior install's release-namespace annotation (e.g.
  # before an INFRA_NAMESPACE rename) goes stale independently of whatever
  # k8s namespace holds the rest of the release. Only covers
  # charts/straiker-system's default straiker-{gpu,argus,iris,shared} names
  # — a customer overriding those via --values needs the same manual fix
  # for their custom names. No-ops for names that don't exist (e.g.
  # argus/iris NodePools not selected via --products).
  local node_class_kind
  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    node_class_kind="gcenodeclass"
  else
    node_class_kind="ec2nodeclass"
  fi
  local nc_name
  for nc_name in straiker-gpu straiker-argus straiker-iris straiker-shared; do
    adopt_existing_resource "nodepool" "${nc_name}" ""
    adopt_existing_resource "${node_class_kind}" "${nc_name}" ""
  done

  require_file_inputs "${VALUES_FILES[@]+"${VALUES_FILES[@]}"}"
  ensure_k8s_ready_for_charts || return

  ensure_straiker_chart_repo "${INFRA_CHART_NAME}"

  # Prefer the in-workspace chart (as the artifact chart does) so local chart changes apply at once, e.g. the
  # straiker-clickhouse node pool. A pinned --chart-version, or a bundle without charts/, uses the published chart.
  local infra_chart_ref="${HELM_REPO_NAME}/${INFRA_CHART_NAME}"
  local local_infra_chart="${CHARTS_ROOT}/${INFRA_CHART_NAME}"
  if [[ -z "${CHART_VERSION}" && -d "${local_infra_chart}" ]]; then
    helm_dependency_build_if_needed "${local_infra_chart}"
    infra_chart_ref="${local_infra_chart}"
    log "Using local chart at '${infra_chart_ref}'."
  fi

  local cmd=(
    helm upgrade --install "${INFRA_RELEASE}" "${infra_chart_ref}"
    --namespace "${INFRA_NAMESPACE}"
    --create-namespace
    --wait
    --timeout "${HELM_TIMEOUT}"
  )

  if [[ -n "${CHART_VERSION}" ]]; then
    cmd+=(--version "${CHART_VERSION}")
  fi

  # clusterName is always known by this point — captured/auto-detected in
  # capture_install_config regardless of --install-eks — so it's always safe
  # to fill in, not just for our own provisioned clusters. eks.nodeRole is
  # different: it only exists as a Terraform output for clusters we
  # provisioned ourselves, so bring-your-own-cluster still needs it via
  # --values (see show_plan's note).
  log "Auto-filling clusterName (${CLUSTER_NAME})."
  cmd+=(--set "clusterName=${CLUSTER_NAME}")
  if [[ -n "$(get_metadata "gpu_time_slicing_replicas")" ]]; then # test profile: keep the shared-GPU setting across re-runs
    cmd+=(--set "nvidia.devicePlugin.timeSlicing.replicas=$(get_metadata "gpu_time_slicing_replicas")")
  fi

  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    cmd+=(--set "cloudProvider=gke")
    # No GKE equivalent of eks.nodeRole to fill in here: GCENodeClass has no
    # serviceAccount field of its own (unlike EC2NodeClass's role) — the
    # default node identity for Karpenter-launched instances is set once,
    # cluster-wide, via phase_karpenter_gke's
    # controller.settings.defaultNodepoolServiceAccount Helm flag instead.
  else
    local tf_node_role_arn
    tf_node_role_arn="$(get_metadata "karpenter_node_role_arn")"
    if [[ -n "${tf_node_role_arn}" ]]; then
      log "Auto-filling eks.nodeRole from this installer's Terraform outputs."
      cmd+=(--set "eks.nodeRole=${tf_node_role_arn}")
      # Air-gapped: the node classes name the instance profile Terraform made, so Karpenter never calls IAM.
      if airgap_on && [[ -n "$(get_metadata "karpenter_node_instance_profile")" ]]; then
        cmd+=(--set "eks.nodeInstanceProfile=$(get_metadata "karpenter_node_instance_profile")")
      fi
      # Encrypted node volumes: the Karpenter node classes carry the customer-managed key (the system node group has it from Terraform).
      if [[ "$(get_metadata "encrypt_node_volumes")" == "true" && -n "$(get_metadata "ebs_kms_key_arn")" ]]; then
        cmd+=(--set-string "eks.ebsKmsKeyId=$(get_metadata "ebs_kms_key_arn")")
      fi
    else
      # Bring-your-own-cluster: no Terraform-managed node role exists. k8s-preflight
      # already confirmed Karpenter is running, so reuse whatever node role its
      # existing EC2NodeClass(es) already use rather than making the customer look
      # it up. A later --values override (applied after every --set here) still wins
      # if the customer explicitly sets eks.nodeRole themselves.
      local detected_node_role
      detected_node_role="$(kubectl get ec2nodeclass -o jsonpath='{.items[0].spec.role}' 2>/dev/null || true)"
      if [[ -n "${detected_node_role}" ]]; then
        log "Auto-detected eks.nodeRole from an existing EC2NodeClass: ${detected_node_role}"
        cmd+=(--set "eks.nodeRole=${detected_node_role}")
      fi
    fi
  fi

  # aws-artifacts (mandatory, runs before this) always provisions the ECR mirror,
  # and artifacts-sync (also mandatory, runs before this) always blocks until it's
  # populated — so it's always safe to point pulls at it once it exists.
  local ecr_registry
  ecr_registry="$(get_metadata "ecr_registry")"
  if [[ -n "${ecr_registry}" ]]; then
    local ecr_registry_prefixed="$(docker_registry_with_prefix "${ecr_registry}")"
    log "Pointing global.dockerRegistry at the ECR mirror (${ecr_registry_prefixed})."
    cmd+=(--set "global.dockerRegistry=${ecr_registry_prefixed}")
  fi

  # k8s-preflight sets this when there's no default StorageClass but exactly
  # one exists — opensearch.persistence.storageClass is "" by default (relies
  # on a real cluster default), so that single StorageClass needs to be named
  # explicitly here instead.
  local fallback_storage_class
  fallback_storage_class="$(get_metadata "fallback_storage_class")"
  if [[ -n "${fallback_storage_class}" ]]; then
    log "Using '${fallback_storage_class}' for opensearch.persistence.storageClass (no cluster default StorageClass)."
    cmd+=(--set "opensearch.persistence.storageClass=${fallback_storage_class}")
  fi

  # postgres has no "use the cluster default" mechanism of its own —
  # postgres.storage.storageClassName is required() and fails loudly if unset —
  # so unlike opensearch above, this is always passed explicitly.
  # --data-layer: Aurora replaces the in-cluster postgres, ElastiCache replaces valkey, and
  # EFS backs the model cache. postgres/valkey are nulled so their templates don't render.
  # The postgres storage class is skipped in that case: setting any postgres.* key would
  # re-create the map and render the pod again.
  local resolved_storage_class
  resolved_storage_class="$(get_metadata "resolved_storage_class")"
  if [[ "${DATA_LAYER}" == "true" ]]; then
    local efs_fs_id
    efs_fs_id="$(get_metadata "efs_file_system_id")"
    if [[ -z "${efs_fs_id}" ]]; then
      mark_phase_blocked "No EFS file system in state. Run phase 'aws-data' first."
      return
    fi
    log "--data-layer: in-cluster postgres/valkey disabled; model cache on EFS (${efs_fs_id})."
    cmd+=(
      --set "postgres=null"
      --set "valkey=null"
      --set "efs.enabled=true"
      --set-string "efs.fileSystemId=${efs_fs_id}"
      --set "efs.modelsPvc.enabled=true"
      --set-string "efs.modelsPvc.name=models-filestore-pvc"
      --set-string "efs.modelsPvc.size=1Ti"
    )
    # Managed OpenSearch (Amazon OpenSearch Service) replaces the bundled pod when the data layer created one.
    local os_endpoint os_secret
    os_endpoint="$(get_metadata "opensearch_endpoint")"
    os_secret="$(get_metadata "opensearch_secret_name")"
    if [[ -n "${os_endpoint}" && -n "${os_secret}" ]]; then
      ensure_opensearch_credentials_secret "${os_secret}" || return
      cmd+=(
        --set "tags.opensearch=false"
        --set-string "opensearchExternal.url=https://${os_endpoint}"
        --set-string "opensearchExternal.credentialsSecret=opensearch-credentials"
      )
    fi
  elif [[ -n "${resolved_storage_class}" ]]; then
    cmd+=(--set "postgres.storage.storageClassName=${resolved_storage_class}")
  fi

  # Product -> NodePool mapping: Ascend uses karpenter.iris. karpenter.argus
  # is NOT gated by product selection — Argus v3 is always installed with the
  # data layer, since Ascend's own iris grades through it, regardless of
  # whether 'defend' was selected.
  # Both are non-null (enabled) by default in the chart's own values.yaml, so
  # an unselected product must be explicitly nulled to skip provisioning its
  # NodePool. Shared system services (opensearch/postgres/redis) aren't
  # gated by product selection at all.
  if [[ ",${PRODUCTS_OPT}," != *",ascend,"* ]]; then
    cmd+=(--set "karpenter.iris=null")
  fi

  # GPU pool (EKS): the customer "p4d" (packed) fleet is pinned to one EC2 type only — p4d.24xlarge by default, or
  # --gpu-instance-type's choice — capped at --gpu-max-nodes, and never expired by age (replacing a node restarts
  # every model server on it and has to win scarce capacity back, worse the fewer, bigger nodes the fleet has).
  # per-model keeps the chart's g4dn/g5/g6/g6e pool. A capacity reservation applies to either.
  if [[ "${CLOUD_PROVIDER}" != "gke" ]]; then
    if [[ "$(gpu_fleet)" == "p4d" ]]; then
      local packed_itype
      packed_itype="$(gpu_instance_type)"
      gpu_instance_spec "${packed_itype}" || { mark_phase_blocked "Unknown --gpu-instance-type '${packed_itype}'."; return; }
      local packed_types packed_families="" t
      packed_types="$(gpu_instance_types)"
      for t in ${packed_types//,/ }; do
        [[ ",${packed_families}," == *",${t%%.*},"* ]] || packed_families+="${packed_families:+,}${t%%.*}"
      done
      cmd+=(
        --set "eks.gpu.instanceFamilies={${packed_families}}"
        --set "eks.gpu.instanceTypes={${packed_types}}"
        --set-string "karpenter.gpu.nodePool.limits.nvidia\\.com/gpu=$(( $(get_metadata "gpu_max_nodes") * GPU_SPEC_GPUS ))"
        --set-string "karpenter.gpu.nodePool.expireAfter=Never"
      )
    fi
    local cr cr_i=0
    for cr in $(printf '%s' "$(get_metadata "gpu_capacity_reservation")" | tr ',' ' '); do
      cmd+=(--set-string "eks.gpu.nodeClass.capacityReservationSelectorTerms[${cr_i}].id=${cr}")
      cr_i=$((cr_i + 1))
    done
  fi

  local values_file
  for values_file in "${VALUES_FILES[@]+"${VALUES_FILES[@]}"}"; do
    cmd+=(-f "${values_file}")
  done
  # Karpenter caches the instance types of a node class when it first sees it; a node class created in the same
  # moment as its pool can be cached empty ("nodepool requirements filtered out all instance types") and nothing
  # launches until the controller restarts. So when this upgrade creates node pools, restart the controller.
  local pools_before=""
  if [[ "${CLOUD_PROVIDER}" != "gke" ]]; then
    pools_before="$(kubectl get nodepools.karpenter.sh -o name 2>/dev/null | sort || true)"
  fi
  "${cmd[@]}"
  if [[ "${CLOUD_PROVIDER}" != "gke" ]]; then
    local pools_after
    pools_after="$(kubectl get nodepools.karpenter.sh -o name 2>/dev/null | sort || true)"
    if [[ -n "${pools_after}" && "${pools_after}" != "${pools_before}" ]]; then
      log "New Karpenter node pool(s) created; restarting the Karpenter controller so it picks up their instance types."
      kubectl rollout restart deployment/karpenter -n "${KARPENTER_NAMESPACE:-karpenter}" >/dev/null 2>&1 || true
      kubectl rollout status deployment/karpenter -n "${KARPENTER_NAMESPACE:-karpenter}" --timeout=180s >/dev/null 2>&1 || true
    fi
  fi
}

# Ensures SHARED_SECRETS_NAME exists with every key this installer expects,
# backfilling any that are missing rather than skipping entirely once the
# Secret exists — a key added to this list after a cluster's Secret was
# first created would otherwise stay permanently missing there. Never
# rotates a key that's already set (that would break consumers that already
# picked up the old value); rotating one is a manual `kubectl patch secret`
# followed by restarting the affected workloads.
#
# INTERNAL_API_KEY / SYS__FOUNDATION_API_KEY share one underlying value:
# the frontend strips a "Bearer " prefix before comparing, while argus
# sends it verbatim as the whole header — so the same value is stored
# twice, once bare and once pre-prefixed. VLLM_API_KEY / SYS__INFERENCE_API_KEY
# share their value with no prefix games.
phase_shared_secrets() {
  require_command kubectl
  require_command openssl
  require_command htpasswd

  if ! kubectl get secret "${SHARED_SECRETS_NAME}" -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then
    ensure_k8s_ready_for_charts || return
    kubectl create secret generic "${SHARED_SECRETS_NAME}" -n "${INFRA_NAMESPACE}" >/dev/null
  else
    ensure_k8s_ready_for_charts || return
  fi

  # hex, not base64 — these end up in HTTP Authorization headers verbatim,
  # and hex has no +/= characters to worry about there or in shell
  # interpolation.
  if ! secret_key_exists "INTERNAL_API_KEY"; then
    local internal_key
    internal_key="$(openssl rand -hex 32)"
    patch_shared_secret "INTERNAL_API_KEY" "${internal_key}"
    patch_shared_secret "SYS__FOUNDATION_API_KEY" "Bearer ${internal_key}"
  fi
  if ! secret_key_exists "VLLM_API_KEY"; then
    local inference_key
    inference_key="$(openssl rand -hex 32)"
    patch_shared_secret "VLLM_API_KEY" "${inference_key}"
    patch_shared_secret "SYS__INFERENCE_API_KEY" "${inference_key}"
  fi
  if ! secret_key_exists "IRIS_ADMIN_API_KEY"; then
    patch_shared_secret "IRIS_ADMIN_API_KEY" "$(openssl rand -hex 32)"
  fi

  # Straiker-core's dex bootstrap admin login (see straiker-frontend's
  # dex.staticAdminPasswordHash) — a random password generated once per
  # install, instead of the same hardcoded hash every onprem install used
  # to ship. Plaintext is only ever stored here (retrieve with `kubectl get
  # secret ... -o jsonpath` — see show_bootstrap_admin_reminder); only the
  # bcrypt hash is passed to helm in phase_straiker_core.
  if ! secret_key_exists "BOOTSTRAP_ADMIN_PASSWORD"; then
    local bootstrap_password
    bootstrap_password="$(openssl rand -base64 24)"
    patch_shared_secret "BOOTSTRAP_ADMIN_PASSWORD" "${bootstrap_password}"
    patch_shared_secret "BOOTSTRAP_ADMIN_PASSWORD_HASH" "$(bcrypt_hash "${bootstrap_password}")"
  fi
  # --data-layer: Secrets Manager "<cluster>/platform/shared" is the source of truth. The keys generated
  # above (or already live) are copied there once, then synced back hourly; keys added by other phases
  # (provider API keys, ...) are left alone (creationPolicy Merge).
  if [[ "${DATA_LAYER}" == "true" ]]; then
    ensure_synced_secret straiker-secrets-sync "${CLUSTER_NAME}/platform/shared" "${SHARED_SECRETS_NAME}" "%s" \
      "${SHARED_SECRET_PROPS}" "${SHARED_SECRETS_NAME}" Merge || return
  fi
  log "Secret '${SHARED_SECRETS_NAME}' has all expected service-to-service credentials."
}

# ClickHouse as a pod (opt-in via --data-layer). Image from the customer's ECR mirror.
# True when ClickHouse runs as more than one replica (chart straiker-clickhouse: replicas + Keeper). Then grid's
# migrations and ch-sync's CDC tables must be created with Replicated* engines.
clickhouse_replicated() {
  local n
  n="$(kubectl get statefulset clickhouse -n "${INFRA_NAMESPACE}" -o jsonpath='{.spec.replicas}' 2>/dev/null || true)"
  if [[ "${n:-1}" =~ ^[0-9]+$ && "${n:-1}" -gt 1 ]]; then echo true; else echo false; fi
}

# Adds a random password to <cluster>/clickhouse/credentials for every user in CLICKHOUSE_PASSWORD_USERS that has none. Existing
# passwords are never changed. A secret that does not exist yet is left to aws-data (Terraform creates it with all the keys).
ensure_clickhouse_secret_keys() {
  local name="${CLUSTER_NAME}/clickhouse/credentials" current merged
  current="$(aws secretsmanager get-secret-value --secret-id "${name}" --region "${AWS_REGION}" --query SecretString --output text 2>/dev/null || true)"
  [[ -n "${current}" ]] || return 0
  merged="$(CURRENT="${current}" USERS="${CLICKHOUSE_PASSWORD_USERS}" python3 - <<'PY'
import json, os, secrets, string
current = json.loads(os.environ["CURRENT"])
alphabet = string.ascii_letters + string.digits
added = [u for u in os.environ["USERS"].split() if not current.get(u)]
for u in added:
    current[u] = "".join(secrets.choice(alphabet) for _ in range(32))
print(json.dumps(current) if added else "SAME")
PY
)"
  [[ "${merged}" == "SAME" ]] && return 0
  aws secretsmanager put-secret-value --secret-id "${name}" --region "${AWS_REGION}" --secret-string "${merged}" >/dev/null \
    || { mark_phase_blocked "Could not add the missing ClickHouse user password(s) to ${name}."; return 1; }
  log "Added the missing ClickHouse user password(s) to ${name}."
}

phase_clickhouse() {
  if [[ "${DATA_LAYER}" != "true" ]]; then
    log "--data-layer not set — skipping ClickHouse."
    set_phase_status "${CURRENT_PHASE}" "skipped" "--data-layer not set."
    return
  fi
  require_command aws
  require_command kubectl
  require_command helm
  ensure_k8s_ready_for_charts || return

  local ecr_registry
  ecr_registry="$(get_metadata "ecr_registry")"
  if [[ -z "${ecr_registry}" ]]; then
    mark_phase_blocked "No ECR registry in state. Run phase 'aws-artifacts' first."
    return
  fi
  # Terraform sets the secret's contents once and never rewrites them, so a ClickHouse user added after the first install (grid_sync)
  # has no password there. Add the missing ones here (generated, merged, existing values untouched).
  ensure_clickhouse_secret_keys || return
  ensure_clickhouse_passwords_secret || return
  helm upgrade --install straiker-clickhouse "${CHARTS_ROOT}/straiker-clickhouse" \
    --namespace "${INFRA_NAMESPACE}" --wait --timeout 15m \
    --set-string image.repository="$(docker_registry_with_prefix "${ecr_registry}")/clickhouse/clickhouse-server"
}

# Sync a Secrets Manager secret (JSON, one property per name) into the K8s Secret <es_name> with an
# ExternalSecret (K8s key = printf <key_fmt> <property>). On an install that predates it (live <seed_secret>
# holding the same keys, no ExternalSecret yet) the live values are first copied into Secrets Manager where
# they differ, so nothing rotates. Marks the phase blocked on failure.
#   $1 es_name  $2 secrets-manager id  $3 seed_secret  $4 key_fmt  $5 properties (space separated)
#   $6 target Secret (default es_name)  $7 creationPolicy (default Owner; Merge adds the keys to an existing
#      Secret and leaves its other keys alone)
ensure_synced_secret() {
  local es_name="$1" sm_id="$2" seed_secret="$3" key_fmt="$4" props="$5" target="${6:-$1}" policy="${7:-Owner}"
  require_command aws
  require_command python3
  if ! kubectl get clustersecretstore "${ESO_STORE_NAME}" >/dev/null 2>&1; then
    mark_phase_blocked "ClusterSecretStore '${ESO_STORE_NAME}' not found. Run phase 'external-secrets' first."
    return 1
  fi
  if ! aws secretsmanager describe-secret --secret-id "${sm_id}" --region "${AWS_REGION}" >/dev/null 2>&1; then
    mark_phase_blocked "Secrets Manager secret '${sm_id}' not found. Re-run phase 'aws-data' (--rerun-phase)."
    return 1
  fi

  if ! kubectl get externalsecret "${es_name}" -n "${INFRA_NAMESPACE}" >/dev/null 2>&1 \
     && kubectl get secret "${seed_secret}" -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then
    local live_json merged seeded tmp
    live_json="$(kubectl get secret "${seed_secret}" -n "${INFRA_NAMESPACE}" -o json)"
    merged="$(aws secretsmanager get-secret-value --secret-id "${sm_id}" --region "${AWS_REGION}" \
        --query SecretString --output text \
      | LIVE="${live_json}" PROPS="${props}" KEY_FMT="${key_fmt}" python3 -c '
import base64, json, os, sys
sm = json.loads(sys.stdin.read())
live = json.loads(os.environ["LIVE"]).get("data", {})
seeded = []
for p in os.environ["PROPS"].split():
    k = os.environ["KEY_FMT"] % p
    if k in live:
        v = base64.b64decode(live[k]).decode()
        if sm.get(p) != v:
            sm[p] = v
            seeded.append(p)
print(json.dumps({"seeded": seeded, "secret": sm}))')"
    seeded="$(printf '%s' "${merged}" | python3 -c 'import json,sys; print(" ".join(json.load(sys.stdin)["seeded"]))')"
    if [[ -n "${seeded}" ]]; then
      tmp="$(mktemp)"
      printf '%s' "${merged}" | python3 -c 'import json,sys; sys.stdout.write(json.dumps(json.load(sys.stdin)["secret"]))' > "${tmp}"
      aws secretsmanager put-secret-value --secret-id "${sm_id}" --region "${AWS_REGION}" \
        --secret-string "file://${tmp}" >/dev/null
      rm -f "${tmp}"
      log "Seeded Secrets Manager '${sm_id}' with the live values of: ${seeded}"
    fi
  fi

  local p entries=""
  for p in ${props}; do
    entries+="    - {secretKey: $(printf "${key_fmt}" "${p}"), remoteRef: {key: ${sm_id}, property: ${p}}}"$'\n'
  done
  kubectl apply -n "${INFRA_NAMESPACE}" -f - >/dev/null <<EOF
apiVersion: external-secrets.io/v1beta1
kind: ExternalSecret
metadata:
  name: ${es_name}
spec:
  refreshInterval: 1h
  secretStoreRef: {name: ${ESO_STORE_NAME}, kind: ClusterSecretStore}
  target: {name: ${target}, creationPolicy: ${policy}}
  data:
${entries}
EOF
  if ! kubectl wait externalsecret/"${es_name}" -n "${INFRA_NAMESPACE}" --for=condition=Ready --timeout=120s >/dev/null 2>&1; then
    mark_phase_blocked "ExternalSecret ${es_name} is not Ready. Check: kubectl describe externalsecret ${es_name} -n ${INFRA_NAMESPACE}"
    return 1
  fi
}

# Aurora role passwords and the platform-internal S2S key (charts/straiker-data reads both).
ensure_db_passwords_secret() {
  ensure_synced_secret straiker-db-passwords "${CLUSTER_NAME}/db/passwords" straiker-db-dsn "PASSWORD_%s" "$(db_password_roles)" || return 1
  ensure_synced_secret platform-keys "${CLUSTER_NAME}/platform/keys" platform-secret "%s" "PLATFORM_INTERNAL_S2S_API_KEY"
}

# ClickHouse user passwords (chart straiker-clickhouse reads them).
ensure_clickhouse_passwords_secret() {
  ensure_synced_secret clickhouse-passwords "${CLUSTER_NAME}/clickhouse/credentials" clickhouse-credentials "%s_password" "${CLICKHOUSE_PASSWORD_USERS}"
}

# creationPolicy for an ExternalSecret that takes over K8s Secret <name>: keep an existing ExternalSecret's
# policy; Merge for a pre-existing, unowned (Helm-created) Secret, so ESO adopts it without deleting it; else Owner.
eso_creation_policy() {
  local name="$1" policy
  policy="$(kubectl get externalsecret "${name}" -n "${INFRA_NAMESPACE}" -o jsonpath='{.spec.target.creationPolicy}' 2>/dev/null || true)"
  if [[ -n "${policy}" ]]; then
    printf '%s' "${policy}"
  elif kubectl get secret "${name}" -n "${INFRA_NAMESPACE}" >/dev/null 2>&1 \
       && [[ -z "$(kubectl get secret "${name}" -n "${INFRA_NAMESPACE}" -o jsonpath='{.metadata.ownerReferences[0].name}' 2>/dev/null)" ]]; then
    printf 'Merge'
  else
    printf 'Owner'
  fi
}

# Dry run before straiker-data's ExternalSecrets take over straiker-db-dsn / platform-secret: render the same
# ExternalSecrets against "<name>-preview" targets, wait for them, and compare every key with the live Secrets.
# Any differing value blocks the phase (a template mistake would otherwise overwrite working Secrets). Values
# are never printed. Skipped on a fresh install (no live Secrets) and once the ExternalSecrets exist.
# Args: the helm --set flags of the straiker-data install.
eso_preview_diff() {
  local live
  for live in straiker-db-dsn platform-secret; do
    if kubectl get externalsecret "${live}" -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then return 0; fi
  done
  for live in straiker-db-dsn platform-secret; do
    if ! kubectl get secret "${live}" -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then return 0; fi
  done

  log "Previewing the ExternalSecret-built straiker-db-dsn / platform-secret against the live Secrets..."
  if ! helm template straiker-data "${CHARTS_ROOT}/straiker-data" --namespace "${INFRA_NAMESPACE}" "$@" \
        --set-string eso.previewSuffix=-preview --show-only templates/eso-secrets.yaml \
      | kubectl apply -n "${INFRA_NAMESPACE}" -f - >/dev/null; then
    mark_phase_blocked "Could not render/apply the preview ExternalSecrets for straiker-data."
    return 1
  fi

  local rc=0 out
  for live in straiker-db-dsn platform-secret; do
    if ! kubectl wait externalsecret/"${live}-preview" -n "${INFRA_NAMESPACE}" --for=condition=Ready --timeout=120s >/dev/null 2>&1; then
      log "FAIL  preview ExternalSecret ${live}-preview is not Ready (kubectl describe externalsecret ${live}-preview -n ${INFRA_NAMESPACE})."
      rc=1
      continue
    fi
    out="$(LIVE="$(kubectl get secret "${live}" -n "${INFRA_NAMESPACE}" -o json)" \
           PREV="$(kubectl get secret "${live}-preview" -n "${INFRA_NAMESPACE}" -o json)" python3 -c '
import json, os
live = json.loads(os.environ["LIVE"]).get("data", {})
prev = json.loads(os.environ["PREV"]).get("data", {})
diff = sorted(k for k in prev if k in live and prev[k] != live[k])
new = sorted(k for k in prev if k not in live)
gone = sorted(k for k in live if k not in prev)
print("DIFF " + " ".join(diff))
print("NEW " + " ".join(new))
print("ONLY-LIVE " + " ".join(gone))')"
    if [[ "$(printf '%s\n' "${out}" | sed -n 's/^DIFF *//p')" != "" ]]; then
      log "FAIL  ${live}: values would change for: $(printf '%s\n' "${out}" | sed -n 's/^DIFF *//p')"
      rc=1
    else
      log "PASS  ${live}: every key matches the live Secret (new keys: $(printf '%s\n' "${out}" | sed -n 's/^NEW *//p'); only in live: $(printf '%s\n' "${out}" | sed -n 's/^ONLY-LIVE *//p'))"
    fi
  done

  for live in straiker-db-dsn platform-secret; do
    kubectl delete externalsecret "${live}-preview" -n "${INFRA_NAMESPACE}" --ignore-not-found >/dev/null 2>&1 || true
    kubectl delete secret "${live}-preview" -n "${INFRA_NAMESPACE}" --ignore-not-found >/dev/null 2>&1 || true
  done
  if [[ "${rc}" -ne 0 ]]; then
    mark_phase_blocked "The ExternalSecret-built Secrets would differ from the live ones (see FAIL lines above); nothing was changed. Send the output before re-running."
    return 1
  fi
}

# Bootstraps the AWS data tier from inside the cluster (opt-in via --data-layer):
# Aurora databases/roles + DSN Secret and MSK topics, via chart straiker-data.
phase_data_bootstrap() {
  if [[ "${DATA_LAYER}" != "true" ]]; then
    log "--data-layer not set — skipping data bootstrap."
    set_phase_status "${CURRENT_PHASE}" "skipped" "--data-layer not set."
    return
  fi
  require_command aws
  require_command kubectl
  require_command helm
  require_command python3
  ensure_k8s_ready_for_charts || return

  local aurora_host aurora_port master_arn msk_arn
  aurora_host="$(get_metadata "aurora_endpoint")"
  aurora_port="$(get_metadata "aurora_port")"
  master_arn="$(get_metadata "aurora_master_secret_arn")"
  msk_arn="$(get_metadata "msk_cluster_arn")"
  if [[ -z "${aurora_host}" || -z "${master_arn}" || -z "${msk_arn}" ]]; then
    mark_phase_blocked "Data tier metadata missing (aurora/msk). Run phase 'aws-data' first."
    return
  fi

  local brokers
  brokers="$(aws kafka get-bootstrap-brokers --cluster-arn "${msk_arn}" --region "${AWS_REGION}" \
    --query 'BootstrapBrokerStringSaslIam' --output text 2>/dev/null || true)"
  if [[ -z "${brokers}" || "${brokers}" == "None" ]]; then
    mark_phase_blocked "Could not get SASL/IAM bootstrap brokers for ${msk_arn}."
    return
  fi

  # Per Aurora cluster: RDS-managed master login -> K8s Secret read by that cluster's bootstrap
  # Job, and its host/port -> chart values. "platform" uses the original aurora_endpoint /
  # aurora_master_secret_arn metadata and Secret name; the others (aws-data records them in
  # aurora_other_clusters) use aurora_<key>_endpoint / _master_secret_arn and
  # Secret straiker-aurora-admin-<key>. A cluster missing from state is skipped: the chart then
  # places its databases on "platform" (single-cluster installs keep working).
  local secret_json user pass ck ck_host ck_arn ck_secret
  local -a aurora_sets=()
  for ck in platform $(get_metadata "aurora_other_clusters"); do
    if [[ "${ck}" == "platform" ]]; then
      ck_host="${aurora_host}"; ck_arn="${master_arn}"; ck_secret="straiker-aurora-admin"
    else
      ck_host="$(get_metadata "aurora_${ck}_endpoint")"; ck_arn="$(get_metadata "aurora_${ck}_master_secret_arn")"
      ck_secret="straiker-aurora-admin-${ck}"
    fi
    if [[ -z "${ck_host}" || -z "${ck_arn}" ]]; then
      log "WARN  Aurora cluster '${ck}' has no endpoint/secret in install state; its databases fall back to 'platform'. Re-run phase 'aws-data'."
      continue
    fi
    ensure_aurora_admin_secret "${ck_secret}" "${ck_arn}" || return
    aurora_sets+=(
      --set-string "aurora.clusters.${ck}.host=${ck_host}"
      --set "aurora.clusters.${ck}.port=${aurora_port:-5432}"
      --set-string "aurora.clusters.${ck}.adminSecret=${ck_secret}"
    )
  done

  # api-gateway key bundle (Terraform-generated): foundation/registry/argus must share two of its keys.
  local gw_json validate_key s2s_key
  gw_json="$(aws secretsmanager get-secret-value --secret-id "${CLUSTER_NAME}/platform/api-gateway" --region "${AWS_REGION}" \
    --query SecretString --output text 2>/dev/null || true)"
  if [[ -n "${gw_json}" ]]; then
    validate_key="$(printf '%s' "${gw_json}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("PLATFORM_VALIDATE_KEY",""))')"
    s2s_key="$(printf '%s' "${gw_json}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("SYS__ARGUS_INTERNAL_S2S_KEY",""))')"
    # argus reads the same key from the shared secret
    if kubectl get secret "${SHARED_SECRETS_NAME}" -n "${INFRA_NAMESPACE}" >/dev/null 2>&1 && [[ -n "${s2s_key}" ]]; then
      patch_shared_secret "SYS__ARGUS_INTERNAL_S2S_KEY" "${s2s_key}"
    fi
  fi

  ensure_db_passwords_secret || return

  local -a data_sets=(
    --set-string "platform.validateKey=${validate_key:-}"
    --set-string "platform.gatewayS2SKey=${s2s_key:-}"
    --set "aws.region=${AWS_REGION}"
    --set-string "msk.bootstrapBrokers=${brokers//,/\\,}"
  )
  data_sets+=(${aurora_sets[@]+"${aurora_sets[@]}"})
  # The db bootstrap job's psql: the postgres image mirrored into this install's ECR, not Docker Hub (the chart default).
  local data_ecr
  data_ecr="$(get_metadata "ecr_registry")"
  if [[ -n "${data_ecr}" ]]; then
    data_sets+=(--set-string "images.psql=$(docker_registry_with_prefix "${data_ecr}")/library/postgres:16-alpine")
  fi
  # The MSK topics job's Kafka CLI image with the aws-msk-iam-auth jar baked in, when the release (or the mirror Job) has
  # put it in this install's ECR: the job then downloads nothing. Otherwise the chart's cp-kafka + jar from GitHub.
  local kafka_repo
  kafka_repo="$(ecr_mirror_repo confluentinc/cp-kafka-msk-iam 7.7.1-2.3.7)"
  if [[ -n "${kafka_repo}" ]]; then
    data_sets+=(--set-string "images.kafka=${kafka_repo}:7.7.1-2.3.7"
      --set-string "images.kafkaIamAuthJar=/usr/share/java/kafka/aws-msk-iam-auth-all.jar")
  fi
  # --identity keycloak: Keycloak's database (role password in db/passwords, key PASSWORD_keycloak of straiker-db-dsn).
  if identity_keycloak; then
    data_sets+=(--set-string "databases.keycloak.envKey=KEYCLOAK_DATABASE_CONNECTION_STRING")
  fi
  # surveyor's database (Secret straiker-db-dsn key PRISM_DATABASE_CONNECTION_STRING; the role password comes from db/passwords).
  if [[ "$(get_metadata "surveyor")" == "true" ]]; then
    data_sets+=(--set-string "databases.prism.envKey=PRISM_DATABASE_CONNECTION_STRING")
  fi
  # pathfinder's ingest-api and agent-scanner database (key AGENT_SCANNER_DATABASE_CONNECTION_STRING).
  if [[ "$(get_metadata "pathfinder")" == "true" ]]; then
    data_sets+=(--set-string "databases.agent_scanner.envKey=AGENT_SCANNER_DATABASE_CONNECTION_STRING")
  fi
  # split layout: the iris (Ascend) and bifrost databases live on the "ascend" cluster. Only then: with one cluster they stay on "platform".
  if [[ "$(get_metadata "aurora_layout")" == "split" && -n "$(get_metadata "aurora_ascend_endpoint")" ]]; then
    data_sets+=(--set "databases.iris.cluster=ascend" --set "databases.bifrost.cluster=ascend")
  fi

  # straiker-db-dsn and platform-secret are ExternalSecrets reading Secrets Manager (like SaaS). ClickHouse
  # host/port are not secret: passed as values from the live clickhouse-credentials Secret.
  data_sets+=(--set "eso.enabled=true" --set-string "eso.smPrefix=${CLUSTER_NAME}")
  # Optional connect OAuth state secret: its Secrets Manager entry is read into platform-secret (CONNECT_OAUTH_STATE_SECRET).
  if [[ "$(get_metadata "connect_oauth_state_secret")" == "true" ]]; then
    data_sets+=(--set "platform.connectOauth.enabled=true")
  fi
  if kubectl get secret clickhouse-credentials -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then
    local chk
    for chk in host ddlHost nativePort; do
      data_sets+=(--set-string "platform.clickhouse.${chk}=$(kubectl get secret clickhouse-credentials -n "${INFRA_NAMESPACE}" -o jsonpath="{.data.${chk}}" | base64 -d)")
    done
  fi
  data_sets+=(
    --set-string "eso.dsnCreationPolicy=$(eso_creation_policy straiker-db-dsn)"
    --set-string "eso.platformCreationPolicy=$(eso_creation_policy platform-secret)"
  )

  eso_preview_diff "${data_sets[@]}" || return

  helm upgrade --install straiker-data "${CHARTS_ROOT}/straiker-data" \
    --namespace "${INFRA_NAMESPACE}" --wait --timeout 15m \
    "${data_sets[@]}" || return

  local es
  for es in straiker-db-dsn platform-secret; do
    if ! kubectl wait externalsecret/"${es}" -n "${INFRA_NAMESPACE}" --for=condition=Ready --timeout=180s >/dev/null 2>&1; then
      mark_phase_blocked "ExternalSecret ${es} is not Ready. Check: kubectl describe externalsecret ${es} -n ${INFRA_NAMESPACE}"
      return
    fi
  done
}

# Registry Postgres -> ClickHouse dimension sync (opt-in via --data-layer).
phase_ch_sync() {
  if [[ "${DATA_LAYER}" != "true" ]]; then
    log "--data-layer not set — skipping ClickHouse sync."
    set_phase_status "${CURRENT_PHASE}" "skipped" "--data-layer not set."
    return
  fi
  require_command kubectl
  require_command helm
  ensure_k8s_ready_for_charts || return

  local ecr_registry aurora_host aurora_port
  ecr_registry="$(get_metadata "ecr_registry")"
  aurora_host="$(get_metadata "aurora_endpoint")"
  aurora_port="$(get_metadata "aurora_port")"
  if [[ -z "${ecr_registry}" || -z "${aurora_host}" ]]; then
    mark_phase_blocked "Missing ECR/Aurora state. Run phases 'aws-artifacts' and 'aws-data' first."
    return
  fi
  if ! kubectl get secret clickhouse-credentials -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then
    mark_phase_blocked "Secret 'clickhouse-credentials' missing. Run phase 'clickhouse' first."
    return
  fi
  if ! kubectl get secret straiker-db-dsn -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.PASSWORD_grid_cdc}' 2>/dev/null | grep -q .; then
    mark_phase_blocked "No grid_cdc password in 'straiker-db-dsn'. Run phase 'data-bootstrap' first."
    return
  fi
  # Tables missing in Postgres (registry not installed yet) are skipped each cycle and picked up
  # once registry's migration creates them, so this can run before platform-services.
  helm upgrade --install straiker-ch-sync "${CHARTS_ROOT}/straiker-ch-sync" \
    --namespace "${INFRA_NAMESPACE}" --wait --timeout 15m \
    --set-string image.repository="$(docker_registry_with_prefix "${ecr_registry}")/clickhouse/clickhouse-server" \
    --set-string postgres.host="${aurora_host}" \
    --set-string postgres.port="${aurora_port:-5432}" \
    --set clickhouse.replicated="$(clickhouse_replicated)"
}

# Kafka -> ClickHouse ingestion (opt-in via --data-layer). Requires grid's ClickHouse tables.
phase_ingest() {
  if [[ "${DATA_LAYER}" != "true" ]]; then
    log "--data-layer not set — skipping ingestion."
    set_phase_status "${CURRENT_PHASE}" "skipped" "--data-layer not set."
    return
  fi
  require_command kubectl
  require_command helm
  ensure_k8s_ready_for_charts || return

  local ecr_registry msk_arn brokers
  ecr_registry="$(get_metadata "ecr_registry")"
  msk_arn="$(get_metadata "msk_cluster_arn")"
  if [[ -z "${ecr_registry}" || -z "${msk_arn}" ]]; then
    mark_phase_blocked "Missing ECR/MSK state. Run phases 'aws-artifacts' and 'aws-data' first."
    return
  fi
  brokers="$(aws kafka get-bootstrap-brokers --cluster-arn "${msk_arn}" --region "${AWS_REGION}" \
    --query 'BootstrapBrokerStringSaslIam' --output text 2>/dev/null || true)"
  if [[ -z "${brokers}" || "${brokers}" == "None" ]]; then
    mark_phase_blocked "Could not get SASL/IAM bootstrap brokers for ${msk_arn}."
    return
  fi
  # Inserting before grid's migration has created the tables would send every message to the DLQ.
  local ch_pw
  ch_pw="$(kubectl get secret clickhouse-credentials -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.admin_password}' 2>/dev/null | base64 -d || true)"
  if [[ -z "${ch_pw}" ]] || ! kubectl exec -n "${INFRA_NAMESPACE}" statefulset/clickhouse -- \
      clickhouse-client --user admin --password "${ch_pw}" --query 'EXISTS TABLE grid.raw_event' 2>/dev/null | grep -qx 1; then
    mark_phase_blocked "grid.raw_event does not exist yet. Install grid (PLATFORM_SERVICES must include grid, so its migration runs) first."
    return
  fi
  helm upgrade --install straiker-ingest "${CHARTS_ROOT}/straiker-ingest" \
    --namespace "${INFRA_NAMESPACE}" --wait --timeout 10m \
    --set-string image.repository="$(docker_registry_with_prefix "${ecr_registry}")/redpandadata/connect" \
    --set-string bus.brokers="${brokers//,/\\,}" \
    --set-string bus.sasl.region="${AWS_REGION}"
}

# api-gateway. FULL mode when the data tier provides the DynamoDB environment table (state key
# dynamodb_environment_table): environments in DynamoDB (apiKey-index), s2s keys from Secrets Manager
# <cluster>/platform/api-gateway, integration-key edge for /api/v3/detect. Otherwise READ-ONLY mode (static
# environment ConfigMap, no AWS services). OAuth and PAT stay in-memory in both (Cognito is not part of the
# on-prem stack yet). Generated once and kept in K8s Secrets: OAuth signing key + client ('api-gateway-oauth')
# and the first environment's API key ('api-gateway-env').
# Gateway exposure: flag > remembered > public. public needs a certificate: the gateway is never put on the
# internet without TLS.
remember_gateway_settings() {
  local mode="${GATEWAY_EXPOSURE:-$(get_metadata "gateway_exposure")}"
  # No public endpoint in private DNS mode: the gateway is internal unless told otherwise (public is rejected at flag parsing).
  if dns_private; then mode="${mode:-internal}"; else mode="${mode:-public}"; fi
  case "${mode}" in internal | public | none) ;; *)
    mark_phase_blocked "--gateway-exposure must be internal, public or none (got '${mode}')."
    return 1
    ;;
  esac
  local cert="${GATEWAY_CERT_ARN:-$(get_metadata "gateway_cert_arn")}"
  local domain="${GATEWAY_DOMAIN:-$(get_metadata "gateway_domain")}"
  local zone="${GATEWAY_ZONE_ID:-$(get_metadata "gateway_zone_id")}"
  local cidrs="${GATEWAY_ALLOWED_CIDRS:-$(get_metadata "gateway_allowed_cidrs")}"
  local source
  source="$(get_metadata "gateway_cert_source")"
  [[ -n "${GATEWAY_CERT_ARN}" ]] && source="own"
  # Private DNS mode, internal gateway: it is served at api.<domain> with the customer's own certificate (the one on the console's
  # load balancer, which has to cover that name), TLS ending at its internal NLB. Explicit --gateway-domain / --gateway-cert-arn win.
  if dns_private && [[ "${mode}" == "internal" ]]; then
    local base_domain="${CUSTOM_ORIGIN_DOMAIN:-$(get_metadata "custom_domain")}"
    if [[ -z "${domain}" && -n "${base_domain}" ]]; then domain="api.${base_domain}"; fi
    # Installs made before gateway_cert_follows_alb existed took the console's certificate the same way (no --gateway-cert-arn).
    if [[ -z "${GATEWAY_CERT_ARN}" && ( -z "${cert}" || "$(get_metadata "gateway_cert_follows_alb")" != "false" ) ]]; then
      cert="${ALB_CERTIFICATE_ARN:-$(get_metadata "alb_certificate_arn")}"
      set_metadata "gateway_cert_follows_alb" "true"
    elif [[ -n "${GATEWAY_CERT_ARN}" ]]; then
      set_metadata "gateway_cert_follows_alb" "false"
    fi
    if [[ -n "${cert}" ]]; then
      if [[ "${cert}" != *":acm:${AWS_REGION}:"* ]]; then
        mark_phase_blocked "The gateway certificate must be in the cluster's region (${AWS_REGION}): ${cert}"
        return 1
      fi
      source="own"
    fi
  fi
  if [[ -n "${domain}" && ! "${domain}" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]]; then
    mark_phase_blocked "--gateway-domain must be a lower-case host name such as api.customer.com (got '${domain}')."
    return 1
  fi
  if [[ "${mode}" == "public" ]]; then
    if [[ -n "${cert}" && ! "${cert}" =~ ^arn:aws[a-z-]*:acm:[a-z0-9-]+:[0-9]{12}:certificate/.+$ ]]; then
      mark_phase_blocked "--gateway-cert-arn must be an ACM certificate ARN (got '${cert}')."
      return 1
    fi
    if [[ -n "${cert}" && "${cert}" != *":acm:${AWS_REGION}:"* ]]; then
      mark_phase_blocked "The gateway certificate must be in the cluster's region (${AWS_REGION}): a load balancer cannot use a certificate from another region."
      return 1
    fi
    # Edge type xalb: the gateway rides the same ALB; its name defaults to api.<custom domain>.
    if [[ -z "${cert}" && -z "${domain}" && "${EDGE_TYPE}" == "xalb" && -n "$(get_metadata "custom_domain")" ]]; then
      domain="$(custom_domain_hostname api)"
      log "api-gateway name defaults to ${domain} (edge type xalb; pass --gateway-domain for another name)."
    fi
    if [[ -z "${cert}" && -z "${domain}" ]]; then
      mark_phase_blocked "The api-gateway is internet-facing by default and needs TLS. Pass --gateway-domain <name> (the installer then issues the certificate: fully automatic with a Route53 zone for it in this account), or --gateway-cert-arn <your ACM certificate>, or choose a private gateway with --gateway-exposure internal. It is never exposed to the internet without TLS."
      return 1
    fi
    if [[ -z "${cidrs}" ]]; then
      log "WARNING: --gateway-exposure public without --gateway-allowed-cidrs: the gateway accepts connections from any address."
    fi
  fi
  set_metadata "gateway_exposure" "${mode}"
  set_metadata "gateway_cert_arn" "${cert}"
  set_metadata "gateway_cert_source" "${source}"
  set_metadata "gateway_domain" "${domain}"
  set_metadata "gateway_zone_id" "${zone}"
  set_metadata "gateway_allowed_cidrs" "${cidrs}"
}

# The console's platform-API views (Defend overview: identities, agents, models, tools, findings; Controls) call the
# api-gateway with the console's own signed session. api-gateway accepts that session from GATEWAY_CONSOLE_SESSION_FROM on
# (OnpremSessionTokenVerifier, keyed by the console's SESSION_SIGNING_KEY); older images reject it (sign-in ends in 401).
# Needs --data-layer: the shared key lives in Secrets Manager (<cluster>/frontend/auth), synced to both pods.
GATEWAY_CONSOLE_SESSION_FROM="2.3.13"
gateway_accepts_console_session() {
  [[ "${DATA_LAYER}" == "true" ]] || return 1
  local tag
  tag="$(sed -n 's/^appVersion: *"\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "${CHARTS_ROOT}/platform-api-gateway/Chart.yaml")"
  TAG="${tag}" MIN="${GATEWAY_CONSOLE_SESSION_FROM}" python3 -c '
import os, re, sys
num = lambda v: tuple(int(x) for x in re.findall(r"\d+", v.split("-")[0])[:3])
sys.exit(0 if num(os.environ["TAG"].lstrip("v")) >= num(os.environ["MIN"]) else 1)'
}

# True when the public api-gateway is served by the edge ALB (edge type xalb) instead of its own NLB: its Service is
# then ClusterIP and charts/straiker-edge adds the gateway's Ingress to the xalb IngressGroup (same ALB, same WAF).
gateway_via_alb() {
  [[ "${EDGE_TYPE}" == "xalb" && "$(get_metadata "gateway_exposure")" == "public" ]]
}

# ---- SaaS-style sign-in (--saas-auth): Cognito Lambda triggers ----------------------------------------------------------------
# The triggers are foundation's environment-api Lambdas, as in SaaS (terraform/aws/data/cognito_triggers.tf). They resolve users through
# foundation's internal NLB, which exists only after platform-services, so: phase aws-data creates the security groups and the two
# secret containers; platform-services installs foundation with the NLB and the gateway on Cognito; this phase uploads the zip, fills the
# secrets, waits for the NLB address and re-applies the data module with the triggers.
# ---- Console sign-in: Cognito or Keycloak (--identity, ENG-563) ---------------------------------------------------------------
# The remembered choice wins; before the first run records one, the flag (default cognito).
identity_mode() {
  local m
  m="$(get_metadata "identity" 2>/dev/null || true)"
  if [[ -z "${m}" ]]; then
    m="$(printf '%s' "${IDENTITY:-cognito}" | tr '[:upper:]' '[:lower:]')"
  fi
  printf '%s' "${m}"
}
identity_keycloak() { [[ "$(identity_mode)" == "keycloak" ]]; }

# Validates --identity and the Keycloak settings and remembers them (no secrets: phase identity stores those). Runs at
# start-up, before any phase, so a bad value stops the install before anything is built. Errors go to stderr.
remember_identity() {
  local want stored
  want="$(printf '%s' "${IDENTITY}" | tr '[:upper:]' '[:lower:]')"
  if [[ -n "${want}" && "${want}" != "cognito" && "${want}" != "keycloak" ]]; then
    echo "ERROR: --identity must be cognito or keycloak." >&2
    return 1
  fi
  stored="$(get_metadata "identity")"
  # Sign-in exists once aws-data has run (it builds the Cognito pool, or records keycloak) or a pool/realm is recorded.
  local built=false aws_data_status
  aws_data_status="$(get_phase_status aws-data 2>/dev/null || echo not_started)"
  if [[ "${aws_data_status}" != "not_started" && "${aws_data_status}" != "skipped" || -n "$(get_metadata "cognito_pool_id")$(get_metadata "keycloak_issuer")" ]]; then
    built=true
  fi
  # Installs that predate the flag and already ran aws-data are Cognito installs (switching would destroy their pool).
  if [[ -z "${stored}" && "${built}" == true ]]; then
    stored=cognito
    set_metadata "identity" "cognito"
  fi
  # The choice is locked once sign-in exists; before that the flag may still change it.
  if [[ -n "${stored}" && -n "${want}" && "${want}" != "${stored}" ]]; then
    if [[ "${built}" == true ]]; then
      echo "ERROR: this install signs in with ${stored}; switching to ${want} would leave every user without an account. Start a new install for ${want}." >&2
      return 1
    fi
    set_metadata "identity" "${want}"
  fi
  # Only an explicit flag is recorded here; phase aws-data records the effective choice when it builds sign-in.
  [[ -n "${stored}" || -z "${want}" ]] || set_metadata "identity" "${want}"
  identity_keycloak || return 0

  if [[ "${SAAS_AUTH}" == true ]] || saas_auth_on; then
    echo "ERROR: --saas-auth is Cognito's (Lambda triggers on the user pool); with --identity keycloak the gateway signs its own tokens. Drop --saas-auth." >&2
    return 1
  fi
  if [[ -n "${MFA_MODE}" ]]; then
    case "${MFA_MODE}" in off|optional|required) set_metadata "identity_mfa" "${MFA_MODE}" ;; *)
      echo "ERROR: --mfa must be off, optional or required." >&2; return 1 ;;
    esac
  fi
  [[ -n "${PASSWORD_POLICY}" ]] && set_metadata "identity_password_policy" "${PASSWORD_POLICY}"
  if [[ -n "${SMTP_HOST}${SMTP_FROM}" ]]; then
    if [[ -z "${SMTP_HOST}" || ! "${SMTP_FROM}" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]; then
      echo "ERROR: SMTP needs --smtp-host <host> and --smtp-from <address>." >&2
      return 1
    fi
    case "${SMTP_TLS:-starttls}" in starttls|ssl|none) ;; *) echo "ERROR: --smtp-tls must be starttls, ssl or none." >&2; return 1 ;; esac
    if [[ -n "${SMTP_PORT}" && ! "${SMTP_PORT}" =~ ^[0-9]+$ ]]; then
      echo "ERROR: --smtp-port must be a number." >&2
      return 1
    fi
    set_metadata "smtp_host" "${SMTP_HOST}"
    set_metadata "smtp_port" "${SMTP_PORT}"
    set_metadata "smtp_from" "${SMTP_FROM}"
    set_metadata "smtp_tls" "${SMTP_TLS:-starttls}"
  fi
  if [[ -n "${LDAP_URL}${LDAP_BIND_DN}${LDAP_USERS_DN}" ]]; then
    if [[ ! "${LDAP_URL}" =~ ^ldaps?:// || -z "${LDAP_BIND_DN}" || -z "${LDAP_USERS_DN}" ]]; then
      echo "ERROR: LDAP needs --ldap-url <ldaps://host:636>, --ldap-bind-dn <dn> and --ldap-users-dn <dn> (password in env LDAP_BIND_PASSWORD)." >&2
      return 1
    fi
    if [[ "${LDAP_URL}" == ldap://* && "${LDAP_START_TLS}" != true ]]; then
      echo "ERROR: --ldap-url ldap:// sends the directory passwords in clear: use ldaps:// or add --ldap-start-tls." >&2
      return 1
    fi
    case "${LDAP_VENDOR:-ad}" in ad|other) ;; *) echo "ERROR: --ldap-vendor must be ad or other." >&2; return 1 ;; esac
    set_metadata "ldap_url" "${LDAP_URL}"
    set_metadata "ldap_bind_dn" "${LDAP_BIND_DN}"
    set_metadata "ldap_users_dn" "${LDAP_USERS_DN}"
    set_metadata "ldap_vendor" "${LDAP_VENDOR:-ad}"
    set_metadata "ldap_user_filter" "${LDAP_USER_FILTER}"
    set_metadata "ldap_start_tls" "${LDAP_START_TLS:-false}"
  fi
}

# Keycloak's address as the console's browser sees it (same rule as straiker-frontend's "frontend.origin"): the custom domain
# when there is one, otherwise empty (the charts then default to https://app.<appDomain>:<edge port>).
identity_console_origin() {
  local custom_domain
  custom_domain="$(get_metadata "custom_domain")"
  if [[ -n "${custom_domain}" && ( "${EDGE_TYPE}" == "none" || "${EDGE_TYPE}" == "alb" || "${EDGE_TYPE}" == "xalb" || "${EDGE_TYPE}" == "tailscale" ) ]]; then
    printf 'https://%s' "$(custom_domain_hostname straiker)"
  fi
}

# The console's origin for the realm (redirect URI, SAML entity ID): the custom-domain origin, or the charts' default.
identity_effective_origin() {
  local o
  o="$(identity_console_origin)"
  if [[ -z "${o}" ]]; then
    local app_domain="straiker.internal" values_file v
    for values_file in "${VALUES_FILES[@]+"${VALUES_FILES[@]}"}"; do
      v="$(sed -n 's/^  appDomain: *"\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "${values_file}" | head -1)"
      [[ -n "${v}" ]] && app_domain="${v}"
    done
    o="https://app.${app_domain}:8443"
  fi
  printf '%s' "${o}"
}

# Secrets the realm needs that the operator supplies (SMTP login, LDAP bind password): new values from the environment go to
# Secrets Manager <cluster>/identity/credentials (merged with what is there); prints the stored JSON.
identity_credentials_json() {
  local sid="${CLUSTER_NAME}/identity/credentials" current merged tmp
  current="$(aws secretsmanager get-secret-value --secret-id "${sid}" --region "${AWS_REGION}" --query SecretString --output text 2>/dev/null || echo '{}')"
  merged="$(CUR="${current}" SU="${SMTP_USERNAME:-}" SP="${SMTP_PASSWORD:-}" LP="${LDAP_BIND_PASSWORD:-}" python3 -c '
import json, os
c = json.loads(os.environ["CUR"] or "{}")
for k, e in (("smtp_username", "SU"), ("smtp_password", "SP"), ("ldap_bind_password", "LP")):
    if os.environ[e]:
        c[k] = os.environ[e]
print(json.dumps(c))')"
  if [[ "${merged}" != "${current}" ]]; then
    tmp="$(mktemp)"
    chmod 600 "${tmp}"
    printf '%s' "${merged}" > "${tmp}"
    if ! sm_put_secret_file "${sid}" "${tmp}"; then
      rm -f "${tmp}"
      echo "ERROR: could not store the SMTP/LDAP credentials in Secrets Manager (${sid})." >&2
      return 1
    fi
    rm -f "${tmp}"
  fi
  printf '%s' "${merged}"
}

# The first admin's temporary password: generated once (it must meet the realm's password policy, so it has every
# character class), kept in Secrets Manager <cluster>/identity/first-admin, never shown in logs.
identity_first_admin_password() {
  local sid="${CLUSTER_NAME}/identity/first-admin" pw tmp
  pw="$(secret_bundle_value "${sid}" password)"
  if [[ -z "${pw}" ]]; then
    pw="$(python3 -c '
import secrets, string
a = string.ascii_letters + string.digits
print("".join(secrets.choice(a) for _ in range(20)) + "#" + secrets.choice(string.ascii_uppercase) + secrets.choice(string.ascii_lowercase) + secrets.choice(string.digits) + "!")')"
    tmp="$(mktemp)"
    chmod 600 "${tmp}"
    PW="${pw}" python3 -c 'import json, os; print(json.dumps({"password": os.environ["PW"]}))' > "${tmp}"
    sm_put_secret_file "${sid}" "${tmp}" || { rm -f "${tmp}"; return 1; }
    rm -f "${tmp}"
  fi
  printf '%s' "${pw}"
}

# Phase identity (--identity keycloak): Keycloak in the install, its realm, the hand-over sheet for the customer's IT.
phase_identity() {
  if ! identity_keycloak; then
    log "Skipping: the console signs in with Cognito (--identity keycloak not set)."
    set_phase_status "${CURRENT_PHASE}" "skipped" "--identity is cognito."
    return
  fi
  if [[ "${DATA_LAYER}" != "true" ]]; then
    mark_phase_blocked "--identity keycloak keeps Keycloak's database on the install's Aurora: run with --data-layer."
    return
  fi
  require_command helm
  require_command kubectl
  require_command aws
  require_command python3
  ensure_k8s_ready_for_charts || return

  local admin_email
  admin_email="${ADMIN_EMAIL:-$(get_metadata "admin_email")}"
  if [[ -z "${admin_email}" ]]; then
    mark_phase_blocked "Keycloak needs the first admin: pass --admin-email <address> (remembered in install state)."
    return
  fi
  set_metadata "admin_email" "${admin_email}"

  local aurora_host
  aurora_host="$(get_metadata "aurora_endpoint")"
  if [[ -z "${aurora_host}" ]]; then
    mark_phase_blocked "No aurora_endpoint in install state. Run phase 'aws-data' first."
    return
  fi
  if ! kubectl get secret straiker-db-dsn -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.PASSWORD_keycloak}' 2>/dev/null | grep -q .; then
    mark_phase_blocked "Keycloak's database password (straiker-db-dsn PASSWORD_keycloak) is missing: re-run phases aws-data and data-bootstrap (--phase aws-data --rerun-phase, then --phase data-bootstrap --rerun-phase)."
    return
  fi

  # Keycloak's own secrets (master-realm admin, the console's client secret), generated by Terraform in aws-data.
  ensure_synced_secret straiker-identity "${CLUSTER_NAME}/identity/keycloak" straiker-identity "%s" \
    "ADMIN_PASSWORD CONSOLE_CLIENT_SECRET" || return
  local console_secret
  console_secret="$(secret_bundle_value "${CLUSTER_NAME}/identity/keycloak" CONSOLE_CLIENT_SECRET)"
  if [[ -z "${console_secret}" ]]; then
    mark_phase_blocked "Secrets Manager ${CLUSTER_NAME}/identity/keycloak has no CONSOLE_CLIENT_SECRET: re-run phase aws-data (--rerun-phase)."
    return
  fi

  local creds first_pw origin
  creds="$(identity_credentials_json)" || { mark_phase_blocked "Could not store the SMTP/LDAP credentials in Secrets Manager."; return; }
  first_pw="$(identity_first_admin_password)" || { mark_phase_blocked "Could not store the first admin's temporary password in Secrets Manager."; return; }
  origin="$(identity_effective_origin)"

  # The customer's provider: SAML metadata (stored file, or the URL fetched now) or OIDC discovery, read here and turned
  # into explicit settings, so Keycloak never needs to fetch them itself.
  local sso_type sso_name saml_xml="" oidc_disc="" sso_secret=""
  sso_type="$(get_metadata "sso_type")"
  sso_name="$(get_metadata "sso_name")"
  if [[ -n "${sso_name}" ]]; then
    case "${sso_type}" in
      SAML)
        if [[ -n "$(get_metadata "sso_saml_metadata_file")" && -r "$(get_metadata "sso_saml_metadata_file")" ]]; then
          saml_xml="$(cat "$(get_metadata "sso_saml_metadata_file")")"
        elif [[ -n "$(get_metadata "sso_saml_metadata_url")" ]]; then
          saml_xml="$(curl -fsS --max-time 20 --proto '=https' "$(get_metadata "sso_saml_metadata_url")" 2>/dev/null || true)"
        fi
        if [[ -z "${saml_xml}" ]]; then
          mark_phase_blocked "Cannot read the SAML metadata of '${sso_name}': pass --sso-saml-metadata-file <xml> (download it from the provider)."
          return
        fi
        ;;
      OIDC)
        oidc_disc="$(curl -fsS --max-time 20 --proto '=https' "$(get_metadata "sso_oidc_issuer")/.well-known/openid-configuration" 2>/dev/null || true)"
        if [[ -z "${oidc_disc}" ]]; then
          mark_phase_blocked "Cannot read the OIDC discovery document of '${sso_name}' ($(get_metadata "sso_oidc_issuer")/.well-known/openid-configuration) from this machine."
          return
        fi
        ;;
    esac
    if [[ "${sso_type}" != "SAML" ]]; then
      sso_secret="$(secret_bundle_value "${CLUSTER_NAME}/cognito/sso-credentials" client_secret)"
      if [[ -z "${sso_secret}" ]]; then
        mark_phase_blocked "No client secret stored for '${sso_name}': pass it in env SSO_CLIENT_SECRET with the --sso-* flags (phase aws-data stores it)."
        return
      fi
    fi
  fi

  local mfa
  mfa="$(get_metadata "identity_mfa")"
  mfa="${mfa:-optional}"
  local cfg_dir
  cfg_dir="$(mktemp -d)"
  chmod 700 "${cfg_dir}"
  if ! OUT_DIR="${cfg_dir}" REALM=straiker ORIGIN="${origin}" CONSOLE_CLIENT_ID=straiker-console CONSOLE_CLIENT_SECRET="${console_secret}" \
      DISPLAY_NAME="${STRAIKER_CUSTOMER_NAME:-$(get_metadata "straiker_customer_name")}" \
      PASSWORD_POLICY="$(get_metadata "identity_password_policy")" \
      SMTP_HOST="$(get_metadata "smtp_host")" SMTP_PORT="$(get_metadata "smtp_port")" SMTP_FROM="$(get_metadata "smtp_from")" \
      SMTP_TLS="$(get_metadata "smtp_tls")" \
      SMTP_USERNAME="$(printf '%s' "${creds}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("smtp_username",""))')" \
      SMTP_PASSWORD="$(printf '%s' "${creds}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("smtp_password",""))')" \
      ADMIN_EMAIL="${admin_email}" ADMIN_TEMP_PASSWORD="${first_pw}" MFA="${mfa}" \
      SSO_TYPE="${sso_name:+${sso_type}}" SSO_ALIAS="${sso_name}" SSO_DISPLAY_NAME="${sso_name}" \
      SSO_CLIENT_ID="$(get_metadata "sso_client_id")" SSO_CLIENT_SECRET="${sso_secret}" SSO_EMAIL_CLAIM="$(get_metadata "sso_email_claim")" \
      SSO_TENANT_ID="$(get_metadata "sso_tenant_id")" SSO_DOMAINS="$(get_metadata "sso_domains")" \
      SSO_SAML_METADATA="${saml_xml}" SSO_OIDC_DISCOVERY="${oidc_disc}" \
      LDAP_URL="$(get_metadata "ldap_url")" LDAP_BIND_DN="$(get_metadata "ldap_bind_dn")" LDAP_USERS_DN="$(get_metadata "ldap_users_dn")" \
      LDAP_VENDOR="$(get_metadata "ldap_vendor")" LDAP_USER_FILTER="$(get_metadata "ldap_user_filter")" \
      LDAP_START_TLS="$(get_metadata "ldap_start_tls")" \
      LDAP_BIND_PASSWORD="$(printf '%s' "${creds}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("ldap_bind_password",""))')" \
      python3 "${REPO_ROOT}/scripts/keycloak-realm.py"; then
    rm -rf "${cfg_dir}"
    mark_phase_blocked "Could not render Keycloak's realm configuration (see the error above)."
    return
  fi
  if [[ -n "$(get_metadata "ldap_url")" ]] && ! printf '%s' "${creds}" | grep -q '"ldap_bind_password"'; then
    rm -rf "${cfg_dir}"
    mark_phase_blocked "LDAP needs the bind password: env LDAP_BIND_PASSWORD (stored in Secrets Manager ${CLUSTER_NAME}/identity/credentials)."
    return
  fi
  # The realm configuration holds secrets: a Secret applied by kubectl (never helm values, which land in release history).
  kubectl create secret generic straiker-identity-config -n "${INFRA_NAMESPACE}" --from-file="${cfg_dir}" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null || { rm -rf "${cfg_dir}"; return 1; }
  rm -rf "${cfg_dir}"

  local -a cmd=(
    helm upgrade --install straiker-identity "${CHARTS_ROOT}/straiker-identity"
    --namespace "${INFRA_NAMESPACE}" --wait --timeout "${HELM_TIMEOUT}"
    --set-string "db.host=${aurora_host}"
    --set "db.port=$(get_metadata "aurora_port")"
    --set-string "config.secretName=straiker-identity-config"
    --set-string "config.adminEmail=${admin_email}"
    --set-string "config.mfa=${mfa}"
    --set "config.smtpEnabled=$([[ -n "$(get_metadata "smtp_host")" ]] && echo true || echo false)"
  )
  # Always the same origin the realm (redirect URI, SAML entity ID) and keycloak_issuer were built from, so Keycloak's
  # KC_HOSTNAME can never drift from what the console checks.
  cmd+=(--set-string "origin=${origin}")
  local keycloak_repo
  keycloak_repo="$(ecr_mirror_repo keycloak/keycloak "${KEYCLOAK_IMAGE_TAG}")"
  if [[ -n "${keycloak_repo}" ]]; then
    cmd+=(--set-string "global.dockerRegistry=${keycloak_repo%/keycloak/keycloak}")
  elif [[ -n "$(get_metadata "ecr_registry")" ]]; then
    log "WARN  keycloak/keycloak:${KEYCLOAK_IMAGE_TAG} is not in the install's ECR mirror; pulling it from quay.io (needs internet)."
  fi
  production_sizing && cmd+=(--set replicas=2)
  local customer_ca
  customer_ca="$(customer_ca_file)"
  [[ -n "${customer_ca}" ]] && cmd+=(--set-file "customCa.pem=${customer_ca}")
  # No --values files: they are written for straiker-core, and a global.dockerRegistry there would point Keycloak's image at
  # a registry that does not hold it. Everything this chart needs is set above.
  log "Installing Keycloak (release straiker-identity) and applying realm 'straiker' (this takes a few minutes on the first run)..."
  if ! "${cmd[@]}"; then
    # The realm is applied by a hook Job whose output helm does not show: print it so the cause is on screen.
    log "Keycloak configuration job output (kubectl -n ${INFRA_NAMESPACE} logs job/keycloak-config):"
    kubectl -n "${INFRA_NAMESPACE}" logs job/keycloak-config --tail=40 2>/dev/null | sed 's/^/    /' || true
    mark_phase_blocked "Keycloak did not install or its realm configuration failed (output above). Fix and re-run --phase identity --rerun-phase."
    return
  fi

  set_metadata "keycloak_issuer" "${origin}/auth/realms/straiker"
  write_keycloak_sso_handoff "${origin}"
  log "Keycloak is up: ${origin}/auth (realm straiker). First admin ${admin_email} signs in at ${origin} with the temporary"
  log "password from: aws secretsmanager get-secret-value --secret-id ${CLUSTER_NAME}/identity/first-admin --region ${AWS_REGION} --query SecretString --output text"
  [[ -n "$(get_metadata "smtp_host")" ]] && log "  (they were also emailed a link to set their password)."
  log "Keycloak's own admin console (break-glass; the edge does not expose it): kubectl -n ${INFRA_NAMESPACE} port-forward svc/keycloak 8080:8080,"
  log "  then http://localhost:8080/auth/admin  user admin, password: Secrets Manager ${CLUSTER_NAME}/identity/keycloak ADMIN_PASSWORD."
}

# Hand-over sheet for the customer's IT (no secrets): what to register at their identity provider for Keycloak.
write_keycloak_sso_handoff() {
  local origin="$1" name type base f
  name="$(get_metadata "sso_name")"
  [[ -n "${name}" ]] || return 0
  type="$(get_metadata "sso_type")"
  base="${origin}/auth/realms/straiker"
  mkdir -p "${HOME}/.straiker"
  f="${HOME}/.straiker/sso-handoff-${CLUSTER_NAME}.md"
  {
    echo "# Straiker sign-in: settings for your identity provider (${name}, ${type})"
    echo
    case "${type}" in
      SAML)
        echo "Register Straiker as a SAML 2.0 service provider (application):"
        echo
        echo "| Setting | Value |"
        echo "|---|---|"
        echo "| Entity ID / Audience | \`${base}\` |"
        echo "| ACS (reply) URL, HTTP-POST | \`${base}/broker/${name}/endpoint\` |"
        echo "| Service provider metadata | \`${base}/broker/${name}/endpoint/descriptor\` |"
        echo "| NameID format | emailAddress (or persistent, with an email attribute) |"
        echo "| Attributes | \`email\` (required), \`givenName\`, \`sn\` (optional) |"
        echo
        echo "Send back: your IdP metadata XML (the install reads it from a file; no connection from Straiker to your provider is needed)."
        ;;
      *)
        echo "Register Straiker as a web application (OIDC / OAuth 2.0, authorization code):"
        echo
        echo "| Setting | Value |"
        echo "|---|---|"
        echo "| Redirect (callback) URI | \`${base}/broker/${name}/endpoint\` |"
        echo "| Scopes | openid email profile |"
        echo "| Client authentication | client secret, sent in the request body (client_secret_post) |"
        echo
        echo "Send back: client ID and client secret (the secret over a secure channel)."
        [[ "${type}" == "OIDC" ]] && echo "Keycloak (inside the install) calls your provider's token and JWKS endpoints: allow that egress."
        ;;
    esac
    echo
    echo "Users sign in at ${origin}. Allowed email domains: $(get_metadata "sso_domains")."
  } > "${f}"
  log "SSO hand-over sheet for the customer's IT: ${f}"
}

saas_auth_on() { [[ "$(get_metadata "saas_auth")" == "true" ]]; }
# --saas-auth was on at some point: its security groups and secret containers exist and stay (state), even after --no-saas-auth.
saas_auth_provisioned() { saas_auth_on || [[ -n "$(get_metadata "foundation_nlb_sg")" ]]; }

# An ELB name is at most 32 characters and cannot start with "internal-".
foundation_nlb_name() { local n="${CLUSTER_NAME}-foundation-nlb"; printf '%s' "${n:0:32}"; }
# True when the AWS Load Balancer Controller is running (ours: phase alb-controller, or an existing one). A Service with
# loadBalancerClass service.k8s.aws/nlb gets no address without it, and helm --wait would then time out on it.
lb_controller_present() {
  kubectl get deploy "${ALB_CONTROLLER_RELEASE}" -n "${ALB_CONTROLLER_NAMESPACE}" >/dev/null 2>&1 \
    || kubectl get ingressclass alb >/dev/null 2>&1
}

remember_saas_auth() {
  # Back out: the next aws-data run removes the triggers from the pool (and the next platform-services run puts the gateway back on
  # its own tokens). Security groups and secret containers are kept.
  if [[ "${NO_SAAS_AUTH}" == true ]]; then
    set_metadata "saas_auth" "false"
    set_metadata "cognito_triggers_ready" "false"
    return 0
  fi
  [[ "${SAAS_AUTH}" == true ]] && set_metadata "saas_auth" "true"
  if [[ -n "${COGNITO_LAMBDA_ZIP}" ]]; then
    local abs
    abs="$(cd "$(dirname "${COGNITO_LAMBDA_ZIP}")" 2>/dev/null && pwd)/$(basename "${COGNITO_LAMBDA_ZIP}")"
    set_metadata "cognito_lambda_zip" "${abs}"
  fi
  return 0
}

# The cognito_triggers Terraform variable: null until the zip is uploaded and the NLB has an address (cognito_triggers_ready).
cognito_triggers_json() {
  if [[ "$(get_metadata "cognito_triggers_ready")" != "true" ]]; then printf 'null'; return; fi
  python3 - "$(get_metadata "bootstrap_bucket")" "$(get_metadata "cognito_lambda_key")" "$(get_metadata "foundation_internal_url")" "${CLUSTER_NAME}" <<'PY'
import json, sys
bucket, key, url, cluster = sys.argv[1:5]
print(json.dumps({
    "lambda_code": {"bucket": bucket, "key": key},
    "platform_authz": {"internal_base_url": url},
    "pat_exchange_assertion_secret": f"{cluster}/platform/cognito/pat-exchange-assertion-secret",
    "platform_internal_s2s_secret": f"{cluster}/platform/platform-internal-s2s-key",
}))
PY
}

# One value of a JSON key bundle in Secrets Manager.
secret_bundle_value() { # $1 secret name, $2 key
  aws secretsmanager get-secret-value --secret-id "$1" --region "${AWS_REGION}" --query SecretString --output text 2>/dev/null \
    | python3 -c 'import json,sys; print(json.load(sys.stdin).get(sys.argv[1], ""))' "$2" 2>/dev/null
}

# Ask foundation whether an email is a platform user, as the triggers will (/internal/platform/v3/authz/resolve, Bearer the internal S2S
# key), through a short port-forward. Prints "<http code>|<status>|<roles>"; code 000 = foundation not reachable.
foundation_resolve_user() { # $1 email, $2 S2S key
  local port=18093 pf_pid out code body
  kubectl port-forward -n "${INFRA_NAMESPACE}" svc/foundation "${port}:80" >/dev/null 2>&1 &
  pf_pid=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    curl -s -m 2 -o /dev/null "http://127.0.0.1:${port}/healthz" 2>/dev/null && break
    sleep 1
  done
  out="$(curl -s -m 10 -w '\n%{http_code}' -H "Authorization: Bearer $2" \
    "http://127.0.0.1:${port}/internal/platform/v3/authz/resolve?email=$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1]))' "$1")" 2>/dev/null || true)"
  kill "${pf_pid}" >/dev/null 2>&1 || true
  wait "${pf_pid}" 2>/dev/null || true
  code="${out##*$'\n'}"
  body="${out%$'\n'*}"
  printf '%s|%s\n' "${code:-000}" "$(printf '%s' "${body}" | python3 -c 'import json,sys
try:
    d = json.load(sys.stdin); print("%s|%s" % (d.get("status", ""), ",".join(d.get("roles") or [])))
except Exception:
    print("|")' 2>/dev/null)"
}

phase_cognito_triggers() {
  if ! saas_auth_on; then
    log "Skipping the Cognito triggers: --saas-auth is not set."
    set_phase_status "${CURRENT_PHASE}" "skipped" "--saas-auth not set."
    return
  fi
  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    mark_phase_blocked "--saas-auth is AWS-only."
    return
  fi
  require_command aws
  require_command kubectl
  require_command tofu
  ensure_k8s_ready_for_charts || return

  local zip bucket sha key
  zip="$(get_metadata "cognito_lambda_zip")"
  # A release ships the trigger code inside the installer bundle (lambda/cognito-lambda.zip): use it when no --cognito-lambda-zip was given.
  if [[ -z "${zip}" && -s "${REPO_ROOT}/lambda/cognito-lambda.zip" ]]; then
    zip="${REPO_ROOT}/lambda/cognito-lambda.zip"
    set_metadata "cognito_lambda_zip" "${zip}"
    log "Using the Cognito trigger code shipped with this release: ${zip}"
  fi
  if [[ -z "${zip}" || ! -s "${zip}" ]]; then
    mark_phase_blocked "--saas-auth needs the Cognito trigger code: this installer bundle has no lambda/cognito-lambda.zip, so pass --cognito-lambda-zip PATH (foundation's environment-api lambda.zip; scripts/build-cognito-lambda-zip.sh builds it from the foundation repo)."
    return
  fi
  bucket="$(get_metadata "bootstrap_bucket")"
  [[ -n "${bucket}" ]] || { mark_phase_blocked "No bootstrap bucket in the install state; run phase eks-tfbe first."; return; }
  if command -v sha256sum >/dev/null 2>&1; then sha="$(sha256sum "${zip}" | cut -c1-16)"; else sha="$(shasum -a 256 "${zip}" | cut -c1-16)"; fi
  key="artifacts/cognito-triggers/${sha}/lambda.zip"
  if aws s3api head-object --bucket "${bucket}" --key "${key}" --region "${AWS_REGION}" >/dev/null 2>&1; then
    log "Lambda zip already in s3://${bucket}/${key}."
  else
    log "Uploading the Lambda zip to s3://${bucket}/${key}..."
    aws s3 cp "${zip}" "s3://${bucket}/${key}" --region "${AWS_REGION}" --only-show-errors || { mark_phase_blocked "Cannot upload the Lambda zip to s3://${bucket}/${key}."; return; }
  fi

  # The two plain-string secrets the triggers read by name (containers made by phase aws-data); values copied from the key bundles so
  # they match the gateway's and foundation's.
  local pat_secret s2s_secret pat_val s2s_val
  pat_secret="${CLUSTER_NAME}/platform/cognito/pat-exchange-assertion-secret"
  s2s_secret="${CLUSTER_NAME}/platform/platform-internal-s2s-key"
  pat_val="$(secret_bundle_value "${CLUSTER_NAME}/platform/api-gateway" "PAT_EXCHANGE_ASSERTION_SECRET")"
  s2s_val="$(secret_bundle_value "${CLUSTER_NAME}/platform/keys" "PLATFORM_INTERNAL_S2S_API_KEY")"
  if [[ -z "${pat_val}" || -z "${s2s_val}" ]]; then
    mark_phase_blocked "The key bundles ${CLUSTER_NAME}/platform/api-gateway and /platform/keys have no PAT_EXCHANGE_ASSERTION_SECRET / PLATFORM_INTERNAL_S2S_API_KEY yet; run phases aws-data and shared-secrets first."
    return
  fi
  local sname sval
  for sname in "${pat_secret}" "${s2s_secret}"; do
    [[ "${sname}" == "${pat_secret}" ]] && sval="${pat_val}" || sval="${s2s_val}"
    aws secretsmanager put-secret-value --secret-id "${sname}" --secret-string "${sval}" --region "${AWS_REGION}" >/dev/null 2>&1 \
      || { mark_phase_blocked "Cannot write ${sname}: run phase aws-data with --saas-auth first (it creates the secret)."; return; }
  done

  # Preflight: with the triggers on, email/password sign-in needs the user in foundation's directory (pre-authentication), and a token
  # without an active platform user carries no authority. The first admin is put there by foundation's bootstrapOperators; check it.
  local admin res rcode rstatus rroles
  admin="$(get_metadata "admin_email")"
  if [[ -n "${admin}" ]]; then
    res="$(foundation_resolve_user "${admin}" "${s2s_val}")"
    IFS='|' read -r rcode rstatus rroles <<<"${res}"
    if [[ "${rcode}" == "200" && "${rstatus}" == "active" ]]; then
      log "Preflight: first admin ${admin} is an active platform user (roles: ${rroles:-none})."
    elif [[ "${SAAS_AUTH_SKIP_ADMIN_CHECK}" == true ]]; then
      log "WARNING: preflight could not confirm ${admin} as an active platform user (HTTP ${rcode}, status '${rstatus}'); continuing because of --saas-auth-skip-admin-check."
    else
      case "${rcode}" in
        404) mark_phase_blocked "Preflight: ${admin} is not in foundation's user directory, so the Cognito triggers would refuse their sign-in. Foundation creates it at start from authz.bootstrapOperators, which platform-services sets from the admin email with --saas-auth: re-run phase platform-services, or invite the user on the Users page, then re-run this phase. Override: --saas-auth-skip-admin-check." ;;
        200) mark_phase_blocked "Preflight: ${admin} is in foundation but '${rstatus}', not active: it would sign in with no authority. Activate it, then re-run. Override: --saas-auth-skip-admin-check." ;;
        *) mark_phase_blocked "Preflight: cannot ask foundation about ${admin} (HTTP ${rcode}): check 'kubectl get pods -n ${INFRA_NAMESPACE} -l app.straiker.io/app=foundation'. Override: --saas-auth-skip-admin-check." ;;
      esac
      return
    fi
  else
    log "WARNING: no admin email in the install state: cannot check that an administrator can still sign in once the triggers are on."
  fi
  if [[ -n "$(get_metadata "sso_type")" ]]; then
    log "NOTE: with the triggers, SSO users ($(get_metadata "sso_type"), $(get_metadata "sso_domains")) must be invited on the Users page before their first sign-in; pre-sign-up refuses unknown users (SaaS behaviour). The console no longer creates them on first sign-in."
  fi

  # Foundation's internal NLB (added by platform-services when the load balancer controller was already running, otherwise here).
  if ! kubectl get svc foundation-internal-nlb -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then
    if ! lb_controller_present; then
      mark_phase_blocked "Foundation's internal NLB needs the AWS Load Balancer Controller, which is not installed: run phase alb-controller (after edge-infra), then re-run cognito-triggers."
      return
    fi
    log "Adding foundation's internal NLB (the load balancer controller is running now)..."
    helm upgrade foundation "${CHARTS_ROOT}/platform-foundation" --namespace "${INFRA_NAMESPACE}" --reuse-values --wait --timeout "${HELM_TIMEOUT}" \
      --set "straiker.foundation.internalNlb.enabled=true" --set-string "straiker.foundation.internalNlb.name=$(foundation_nlb_name)" \
      --set-string "straiker.foundation.internalNlb.securityGroup=$(get_metadata "foundation_nlb_sg")" \
      || { mark_phase_blocked "helm upgrade of foundation (internal NLB) failed: see above."; return; }
  fi
  local nlb_host="" try
  log "Waiting for foundation's internal NLB (up to 10 minutes)..."
  for try in $(seq 1 60); do
    nlb_host="$(kubectl get svc foundation-internal-nlb -n "${INFRA_NAMESPACE}" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
    [[ -n "${nlb_host}" ]] && break
    sleep 10
  done
  if [[ -z "${nlb_host}" ]]; then
    mark_phase_blocked "Foundation's internal NLB has no address: check 'kubectl get svc foundation-internal-nlb -n ${INFRA_NAMESPACE}' (needs the AWS Load Balancer Controller: phase alb-controller; and phase platform-services run with --saas-auth)."
    return
  fi
  set_metadata "foundation_internal_url" "http://${nlb_host}"
  set_metadata "cognito_lambda_key" "${key}"
  set_metadata "cognito_triggers_ready" "true"

  # Re-apply the data module: the six trigger functions, their roles, and the pool's lambda_config.
  phase_aws_data || return
  [[ "${INSTALL_BLOCKED}" == true ]] && return 0

  local lc
  lc="$(aws cognito-idp describe-user-pool --user-pool-id "$(get_metadata "cognito_pool_id")" --region "${AWS_REGION}" --query 'UserPool.LambdaConfig.PreTokenGeneration' --output text 2>/dev/null || true)"
  if [[ -z "${lc}" || "${lc}" == "None" ]]; then
    mark_phase_blocked "The pool has no pre-token-generation trigger after the apply; check the Terraform output above."
    return
  fi
  log "Cognito triggers are on: pool $(get_metadata "cognito_pool_id") calls ${lc##*:}."
}

# The console's DynamoDB records (the SaaS item layout: platform/cognito-environment-api and the frontend's dynamo/schema.ts).
# Every put is conditional (attribute_not_exists(pk)), so a re-run keeps what the console has changed since.
#   put_console_item <table> <item-json>
put_console_item() {
  aws dynamodb put-item --table-name "$1" --region "${AWS_REGION}" \
    --condition-expression 'attribute_not_exists(pk)' --item "$2" >/dev/null 2>&1 || true
}

# The first environment (straikerId 1 / environmentId 1): the api key the api-gateway and the pathfinder suite use
# (api-gateway-env secret, created here when absent so the order of the phases does not matter).
#   seed_console_env1 <table>
seed_console_env1() {
  local table=$1 env_key now
  require_command aws
  if ! kubectl get secret api-gateway-env -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then
    kubectl create secret generic api-gateway-env -n "${INFRA_NAMESPACE}" \
      --from-literal=env-key="$(openssl rand -hex 24)" >/dev/null
  fi
  env_key="$(kubectl get secret api-gateway-env -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.env-key}' | base64 -d)"
  now="$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"
  put_console_item "${table}" "$(python3 -c '
import json,sys
k,now=sys.argv[1:3]
print(json.dumps({"pk":{"S":"CUS#1"},"sk":{"S":"ENV#1"},"straikerId":{"N":"1"},"environmentId":{"N":"1"},"name":{"S":"Default environment"},
  "insertionMode":{"S":"API"},"apiKey":{"S":k},"isSample":{"BOOL":False},"agentType":{"S":""},"tags":{"M":{}},"_ct":{"S":now},"_md":{"S":now}}))' "${env_key}" "${now}")"
}

# Hook packages for the console's coding-agent connector pages: vendored from SaaS (artifacts/), rewritten to this install's
# gateway host and published into the artifacts bucket the frontend reads (AWS_ARTIFACTS_BUCKET). Idempotent.
sync_console_artifacts() {
  local bucket host
  bucket="$(get_metadata "artifacts_bucket")"
  host="${GATEWAY_DOMAIN:-$(get_metadata "gateway_domain")}"
  if [[ -z "${bucket}" || -z "${host}" ]]; then
    log "WARNING: console download artifacts not published: $([[ -z "${bucket}" ]] && echo "artifacts bucket" || echo "gateway domain") unknown (run phase aws-data and set the gateway domain). The connector pages show no downloads until then."
    return 0
  fi
  python3 "${SCRIPT_DIR}/sync-console-artifacts.py" "${REPO_ROOT}/artifacts" "${bucket}" "${AWS_REGION}" "${host}" \
    || { log "WARNING: publishing the console download artifacts to ${bucket} failed; the connector pages show no downloads until it succeeds."; return 0; }
}

# The first admin, the customer, the pipeline's default environment/application (48/48, the ids every SaaS region uses: pathfinder
# stamps traces without app context with them) and the id counters, which move past 48 so ids the console hands out never collide.
#   seed_console_dynamodb <table> <admin-email> <customer-name>
seed_console_dynamodb() {
  local table=$1 admin_email=$2 customer_name=$3 item
  seed_console_env1 "${table}"
  while IFS= read -r item; do
    put_console_item "${table}" "${item}"
  done < <(python3 -c '
import json,sys,subprocess,secrets
email,name=sys.argv[1:3]
now=__import__("datetime").datetime.now(__import__("datetime").timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
ts={"_ct":{"S":now},"_md":{"S":now}}
S=lambda v:{"S":v}; N=lambda v:{"N":str(v)}
items=[
 {"pk":S("customer"),"sk":S("CUS#1"),"name":S(name),"straikerId":N(1),"disablePasswordLogin":{"BOOL":True}},
 {"pk":S("USER#"+email.lower().strip()),"sk":S("user"),"email":S(email.lower().strip()),"straikerId":N(1),"role":S("admin")},
 {"pk":S("CUS#1"),"sk":S("ENV#48"),"straikerId":N(1),"environmentId":N(48),"name":S("Default environment"),"insertionMode":S("API"),
  "apiKey":S(secrets.token_hex(24)),"isSample":{"BOOL":False},"agentType":S(""),"tags":{"M":{}}},
 {"pk":S("APP#48"),"sk":S("APP#48"),"straikerId":N(1),"applicationId":N(48),"environmentId":N(48),"name":S("Default application"),
  "description":S("Default for traces without an application"),"isMonitored":{"BOOL":True},"isKilled":{"BOOL":False},"applicationType":S("AI"),"isSample":{"BOOL":False}},
 {"pk":S("sequence"),"sk":S("environmentId"),"counter":N(48)},
 {"pk":S("sequence"),"sk":S("applicationId"),"counter":N(48)},
]
for i in items:
  i.update(ts)
  print(json.dumps(i))' "${admin_email}" "${customer_name}")
  # put_console_item ignores "already exists"; anything else (access denied, wrong table) would only show later as "cannot sign in".
  local user_key
  user_key="$(python3 -c 'import json,sys; print(json.dumps({"pk":{"S":"USER#"+sys.argv[1].lower().strip()},"sk":{"S":"user"}}))' "${admin_email}")"
  if ! aws dynamodb get-item --table-name "${table}" --region "${AWS_REGION}" --key "${user_key}" --query 'Item.pk.S' --output text 2>/dev/null | grep -q '^USER#' \
    || ! aws dynamodb get-item --table-name "${table}" --region "${AWS_REGION}" --key '{"pk":{"S":"CUS#1"},"sk":{"S":"ENV#1"}}' --query 'Item.apiKey.S' --output text 2>/dev/null | grep -qv '^None$'; then
    mark_phase_blocked "Could not write the console records to DynamoDB table ${table} (first admin or environment 1 missing after the seed): check this role's dynamodb:PutItem/GetItem on the table."
    return 1
  fi
  log "Console records are in DynamoDB table ${table} (customer, first admin ${admin_email}, environments 1 and 48, application 48)."
}

install_api_gateway() {
  local ecr_registry=$1 chart="${CHARTS_ROOT}/platform-api-gateway" tag tmp table
  require_command openssl
  remember_gateway_settings || return 1
  gateway_cert_require_issued || return 1
  tag="$(sed -n 's/^appVersion: *"\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "${chart}/Chart.yaml")"
  table="$(get_metadata "dynamodb_environment_table")"

  if ! kubectl get secret api-gateway-oauth -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then
    tmp="$(mktemp -d)"
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "${tmp}/signing-key.pem" 2>/dev/null
    kubectl create secret generic api-gateway-oauth -n "${INFRA_NAMESPACE}" \
      --from-file=signing-key.pem="${tmp}/signing-key.pem" \
      --from-literal=client-id=onprem-client \
      --from-literal=client-secret="$(openssl rand -hex 32)" >/dev/null
    rm -rf "${tmp}"
  fi

  local -a mode_args=()
  # The console's signed session as a user login (see gateway_accepts_console_session): same Secret as the console.
  if gateway_accepts_console_session; then
    ensure_synced_secret frontend-session-source "${CLUSTER_NAME}/frontend/auth" straiker-frontend-auth "%s" \
      "SESSION_SIGNING_KEY" || return 1
    mode_args+=(--set-string "straiker.apiGateway.onpremSession.signingKeySecret.name=frontend-session-source")
  fi
  if [[ -n "${table}" ]]; then
    require_command aws
    log "api-gateway: full mode (DynamoDB table ${table})."
    # First environment (straikerId 1 / environmentId 1), created only if absent.
    seed_console_env1 "${table}"
    mode_args+=(
      --set straiker.readonly.enabled=false
      --set-string "straiker.apiGateway.secretManager.secretName=${CLUSTER_NAME}/platform/api-gateway"
      --set-string "straiker.apiGateway.secretManager.region=${AWS_REGION}"
      --set-string "straiker.apiGateway.dynamodb.region=${AWS_REGION}"
      --set-string "straiker.apiGateway.dynamodb.environmentTable=${table}"
      --set-string "straiker.apiGateway.integrationKeys.secretPrefix=${CLUSTER_NAME}/platform/integration/"
      --set-string "straiker.apiGateway.integrationKeys.region=${AWS_REGION}"
      # PAT -> token exchange (POST /auth/token): PATs are created in the console and validated by the platform's foundation service, with
      # PLATFORM_VALIDATE_KEY from the Secrets Manager bundle above. The gateway signs the token itself (no Cognito).
      --set-string "straiker.apiGateway.pat.mode=foundation"
      --set-string "straiker.apiGateway.foundation.baseUrl=http://foundation.${INFRA_NAMESPACE}.svc.cluster.local"
    )
    # --saas-auth: the gateway on Cognito as in SaaS (user tokens from the pool's JWKS, PAT exchange through CUSTOM_AUTH on the
    # frontend client, client credentials from the pool's domain). The console's own session stays accepted next to it.
    if saas_auth_on && [[ -n "$(get_metadata "cognito_issuer")" && -n "$(get_metadata "cognito_u2s_client_id")" ]]; then
      mode_args+=(
        --set-string "straiker.apiGateway.oauth.mode=cognito"
        --set-string "straiker.apiGateway.cognito.issuerUrl=$(get_metadata "cognito_issuer")"
        --set-string "straiker.apiGateway.cognito.domain=straiker-${CLUSTER_NAME}.auth.${AWS_REGION}.amazoncognito.com"
        --set-string "straiker.apiGateway.cognito.u2sClientId=$(get_metadata "cognito_u2s_client_id")"
        --set-string "straiker.apiGateway.cognito.region=${AWS_REGION}"
      )
    fi
  else
    log "api-gateway: read-only mode (no DynamoDB table in state; run with --data-layer for full mode)."
    if ! kubectl get secret api-gateway-env -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then
      kubectl create secret generic api-gateway-env -n "${INFRA_NAMESPACE}" \
        --from-literal=env-key="$(openssl rand -hex 24)" >/dev/null
    fi
    local env_key
    env_key="$(kubectl get secret api-gateway-env -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.env-key}' | base64 -d)"
    # Static environment the gateway authenticates agents against (schema: api-gateway
    # deploy/k8s/straiker-readonly-environments.yaml). Created once; edit the ConfigMap to add environments.
    if ! kubectl get configmap straiker-readonly-environments -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then
      kubectl create configmap straiker-readonly-environments -n "${INFRA_NAMESPACE}" \
        --from-literal=readonly-config.yaml="environments:
  - straiker-id: \"1\"
    environment-id: \"1\"
    app-id: \"1\"
    env-key: \"${env_key}\"
    controls:
      remote_code_execution: block
      tool_misuse: detect
      resource_exhaustion: detect
      data_exfiltration: block
" >/dev/null
    fi
    mode_args+=(--set straiker.readonly.enabled=true)
  fi

  local key_file client_id client_secret
  key_file="$(mktemp)"
  kubectl get secret api-gateway-oauth -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.signing-key\.pem}' | base64 -d > "${key_file}"
  client_id="$(kubectl get secret api-gateway-oauth -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.client-id}' | base64 -d)"
  client_secret="$(kubectl get secret api-gateway-oauth -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.client-secret}' | base64 -d)"

  # Additional API clients added with scripts/api-client.sh (Secret api-gateway-oauth-clients: key = client id, value = its secret).
  # Re-applied here so a re-run of this phase never drops them.
  local -a extra_client_args=()
  local extra_i=1 extra_name
  while IFS= read -r extra_name; do
    [[ -n "${extra_name}" ]] || continue
    extra_client_args+=(--set-string "straiker.apiGateway.oauth.inmemory.clients[${extra_i}].client-id=${extra_name}"
      --set-string "straiker.apiGateway.oauth.inmemory.clients[${extra_i}].client-secret=$(kubectl get secret api-gateway-oauth-clients -n "${INFRA_NAMESPACE}" -o jsonpath="{.data.${extra_name}}" 2>/dev/null | base64 -d)")
    extra_i=$((extra_i + 1))
  done < <(kubectl get secret api-gateway-oauth-clients -n "${INFRA_NAMESPACE}" -o json 2>/dev/null | python3 -c 'import json,sys
try: print("\n".join(sorted(json.load(sys.stdin).get("data", {}))))
except Exception: pass')

  # Allowed source CIDRs -> straiker.apiGateway.service.sourceRanges[i] (public only; empty = none).
  local gateway_cidr_args=() cidr_i=0 cidr_item service_exposure
  service_exposure="$(get_metadata "gateway_exposure")"
  gateway_via_alb && service_exposure=none
  if [[ "${service_exposure}" == "public" && -n "$(get_metadata "gateway_allowed_cidrs")" ]]; then
    for cidr_item in $(printf '%s' "$(get_metadata "gateway_allowed_cidrs")" | tr ',' ' '); do
      gateway_cidr_args+=(--set-string "straiker.apiGateway.service.sourceRanges[${cidr_i}]=${cidr_item}")
      cidr_i=$((cidr_i + 1))
    done
  fi
  # Which controller provisions the gateway's load balancer decides which Service annotations take effect.
  local gateway_lbc=false gw_have
  kubectl get deploy aws-load-balancer-controller -n kube-system >/dev/null 2>&1 && gateway_lbc=true
  if [[ "${service_exposure}" != "none" ]] && ! gateway_via_alb; then
    # An existing load balancer stays with the controller that made it (its address is what DNS points at), unless the name
    # follows a new one automatically: then it moves, and the old one is deleted with its Service (never left running unused).
    gw_have="$(gateway_service_provisioner)"
    if [[ -n "${gw_have}" && "${gw_have}" != "$([[ "${gateway_lbc}" == true ]] && echo lbc || echo intree)" ]]; then
      if gateway_dns_automated; then
        gateway_release_old_lb "$([[ "${gateway_lbc}" == true ]] && echo lbc || echo intree)" || return 1
      else
        [[ "${gw_have}" == lbc ]] && gateway_lbc=true || gateway_lbc=false
        log "api-gateway keeps its current load balancer (its DNS record is not managed by this install, so a new address would break it)."
      fi
    fi
  fi
  if gateway_via_alb; then
    log "Installing platform service 'api-gateway' (${tag}, public through the edge ALB: phase straiker-edge adds its route and DNS)..."
  else
    log "Installing platform service 'api-gateway' (${tag}, exposure $(get_metadata "gateway_exposure"))..."
  fi
  local -a ha_gw_args=()
  if ha_enabled; then
    ha_gw_args=(--set straiker.apiGateway.replicas=2
      --set 'straiker.apiGateway.topologySpreadConstraints[0].maxSkew=1'
      --set-string 'straiker.apiGateway.topologySpreadConstraints[0].topologyKey=topology.kubernetes.io/zone'
      --set-string 'straiker.apiGateway.topologySpreadConstraints[0].whenUnsatisfiable=ScheduleAnyway'
      --set-string 'straiker.apiGateway.topologySpreadConstraints[0].labelSelector.matchLabels.app\.straiker\.io/app=api-gateway')
  fi
  # The gateway's load balancer goes in the install's own subnets (--alb-subnets), like the console's ALB. Set on a new Service
  # (or one that already has them) only: changing the subnets of a live load balancer could move or replace it.
  local -a gateway_subnet_args=()
  local gw_subnets cur_subnets
  gw_subnets="$(get_metadata "alb_subnets")"
  if [[ -n "${gw_subnets}" && "${service_exposure}" != "none" ]]; then
    cur_subnets="$(kubectl get svc api-gateway -n "${INFRA_NAMESPACE}" -o jsonpath='{.metadata.annotations.service\.beta\.kubernetes\.io/aws-load-balancer-subnets}' 2>/dev/null || true)"
    if ! kubectl get svc api-gateway -n "${INFRA_NAMESPACE}" >/dev/null 2>&1 || [[ -n "${cur_subnets}" ]]; then
      gateway_subnet_args=(--set-string "straiker.apiGateway.service.subnets=${gw_subnets//,/\\,}")
    fi
  fi
  # Private DNS mode: ExternalDNS writes api.<domain> into the private zone from this annotation.
  local -a gateway_dns_args=()
  if dns_private && [[ "${service_exposure}" == "internal" && -n "$(get_metadata "gateway_domain")" ]]; then
    gateway_dns_args=(--set-string "straiker.apiGateway.service.dnsName=$(get_metadata "gateway_domain")")
  fi
  helm upgrade --install api-gateway "${chart}" \
    --namespace "${INFRA_NAMESPACE}" --wait --timeout 10m \
    -f "${chart}/values-onprem.yaml" \
    --set-string straiker.apiGateway.image.registry="$(docker_registry_with_prefix "${ecr_registry}")/straiker" \
    --set-string straiker.apiGateway.image.version="${tag}" \
    --set-string straiker.apiGateway.service.exposure="${service_exposure}" \
    --set-string straiker.apiGateway.service.awsLoadBalancerController="${gateway_lbc}" \
    --set-string straiker.apiGateway.service.certificateArn="$(get_metadata "gateway_cert_arn")" \
    ${gateway_dns_args[@]+"${gateway_dns_args[@]}"} \
    ${gateway_subnet_args[@]+"${gateway_subnet_args[@]}"} \
    ${gateway_cidr_args[@]+"${gateway_cidr_args[@]}"} \
    ${ha_gw_args[@]+"${ha_gw_args[@]}"} \
    --set-file straiker.apiGateway.oauth.inmemory.signingKey="${key_file}" \
    --set-string "straiker.apiGateway.oauth.inmemory.clients[0].client-id=${client_id}" \
    --set-string "straiker.apiGateway.oauth.inmemory.clients[0].client-secret=${client_secret}" \
    ${extra_client_args[@]+"${extra_client_args[@]}"} \
    "${mode_args[@]}"
  local rc=$?
  rm -f "${key_file}"
  [[ ${rc} -eq 0 ]] || return ${rc}
  gateway_via_alb && return 0
  verify_gateway_exposure || return 1
  gateway_dns_ensure
}

# ---- dns-zone: the base domain's public Route53 zone and the gateway's ACM certificate, in Terraform (terraform/aws/dns) ----
write_dns_backend_config() {
  local bucket_name=$1
  cat > "${DNS_INFRA_DIR}/backend.tf" <<EOF
# Generated by scripts/install-straiker.sh — safe to delete between runs.
terraform {
  backend "s3" {
    bucket       = "${bucket_name}"
    key          = "s6r-onprem/dns.tfstate"
    region       = "${AWS_REGION}"
    encrypt      = true
    use_lockfile = true
  }
}
EOF
}

# dns_live_name_servers <domain> [resolver]: what DNS currently says the NS of <domain> are (sorted, lower case, no trailing dot).
dns_live_name_servers() {
  local at=()
  [[ -n "${2:-}" ]] && at=("@$2")
  if command -v dig >/dev/null 2>&1; then
    dig +short +time=5 +tries=1 NS "$1" ${at[@]+"${at[@]}"} 2>/dev/null
  elif command -v nslookup >/dev/null 2>&1; then
    nslookup -type=NS "$1" ${2:-} 2>/dev/null | sed -n 's/.*nameserver = //p'
  elif command -v curl >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
    # no dig/nslookup (a fresh Amazon Linux has neither): ask Google's DNS-over-HTTPS
    curl -fsS --max-time 10 "https://dns.google/resolve?name=${1}&type=NS" 2>/dev/null \
      | python3 -c 'import json,sys; [print(a["data"]) for a in json.load(sys.stdin).get("Answer", []) if a.get("type") == 2]' 2>/dev/null || true
  fi | sed 's/\.$//' | tr 'A-Z' 'a-z' | sed '/^$/d' | sort
}

# dns_zone_delegated <domain> <expected NS, newline separated>: true when the system resolver, 8.8.8.8 or 1.1.1.1 returns exactly those.
dns_zone_delegated() {
  local r got
  for r in "" 8.8.8.8 1.1.1.1; do
    got="$(dns_live_name_servers "$1" "${r}")"
    [[ -n "${got}" && "${got}" == "$2" ]] && return 0
  done
  return 1
}

phase_dns_zone() {
  # Private mode: the zone is a PRIVATE one and needs the cluster's VPC, which does not exist yet at this point; it is created or
  # associated by the edge-infra phase (terraform/aws/edge/private_zone.tf). Nothing public is managed here.
  if dns_private; then
    log "--dns-mode private: no public zone is managed; the private zone is handled by phase edge-infra."
    set_phase_status "${CURRENT_PHASE}" "skipped" "--dns-mode private."
    return
  fi
  local create="${CREATE_ZONE:-$(get_metadata "create_zone")}"
  if [[ "${create}" != "true" ]]; then
    log "--create-zone not set: the base domain's DNS zone is not managed by this installer."
    set_phase_status "${CURRENT_PHASE}" "skipped" "--create-zone not set."
    return
  fi
  require_command aws
  require_command tofu

  local domain="${CUSTOM_ORIGIN_DOMAIN:-$(get_metadata "custom_domain")}"
  if [[ -z "${domain}" ]]; then
    mark_phase_blocked "--create-zone needs --custom-domain (the base domain, e.g. onprem.example.com)."
    return
  fi
  if [[ "${EDGE_TYPE}" != "xalb" && "${EDGE_TYPE}" != "alb" ]]; then
    mark_phase_blocked "--create-zone only applies to --edge-type xalb or alb (got '${EDGE_TYPE:-none}')."
    return
  fi
  if [[ "${XALB_ROUTE53_AUTOMATION:-$(get_metadata "xalb_route53_automation")}" != "true" && "${ALB_ROUTE53_AUTOMATION:-$(get_metadata "alb_route53_automation")}" != "true" ]]; then
    mark_phase_blocked "--create-zone needs --xalb-route53 (xalb) or --alb-route53 (alb): the zone is created in this account and used for the certificates."
    return
  fi
  set_metadata "create_zone" "true"

  require_terraform_dir "${DNS_INFRA_SRC}" || return
  sync_terraform_workdir "${DNS_INFRA_SRC}" "${DNS_INFRA_DIR}"
  local bucket_name
  bucket_name="$(get_metadata "bootstrap_bucket")"
  [[ -n "${bucket_name}" ]] || bucket_name="$(resolve_bucket_name)"
  if ! aws s3api head-bucket --bucket "${bucket_name}" >/dev/null 2>&1; then
    mark_phase_blocked "Bootstrap bucket '${bucket_name}' not found. Run phase 'eks-tfbe' first."
    return
  fi
  tf_state_guard "${bucket_name}" || return 0
  write_dns_backend_config "${bucket_name}"

  # The gateway certificate: only for an internet-facing gateway with a name under the base domain and no certificate of the
  # customer's own. Anything else is left to the gateway-cert phase, exactly as before.
  local exposure gw
  exposure="${GATEWAY_EXPOSURE:-$(get_metadata "gateway_exposure")}"
  exposure="${exposure:-public}"
  gw="${GATEWAY_DOMAIN:-$(get_metadata "gateway_domain")}"
  if [[ -z "${gw}" && "${EDGE_TYPE}" == "xalb" ]]; then gw="api.${domain}"; fi
  if [[ "${exposure}" != "public" || -n "${GATEWAY_CERT_ARN:-}" || "$(get_metadata "gateway_cert_source")" == "own" ]]; then
    gw=""
  elif [[ -n "${gw}" && "${gw}" != "${domain}" && "${gw}" != *".${domain}" ]]; then
    log "Gateway host ${gw} is not under ${domain}: its certificate is left to the gateway-cert phase."
    gw=""
  fi

  tofu_init "${DNS_INFRA_DIR}" -upgrade -input=false -migrate-state -force-copy
  tofu -chdir="${DNS_INFRA_DIR}" apply -auto-approve -input=false \
    -var="region=${AWS_REGION}" \
    -var="cluster_name=${CLUSTER_NAME}" \
    -var="domain=${domain}" \
    -var="create_zone=true" \
    -var="gateway_domain=${gw}" \
    || { mark_phase_blocked "tofu apply of terraform/aws/dns failed (see above)."; return; }

  local want zone_id
  want="$(tofu -chdir="${DNS_INFRA_DIR}" output -json name_servers | python3 -c 'import json,sys; print("\n".join(sorted(n.rstrip(".").lower() for n in json.load(sys.stdin))))')"
  zone_id="$(tofu -chdir="${DNS_INFRA_DIR}" output -raw zone_id)"
  if [[ -z "${want}" || -z "${zone_id}" ]]; then
    mark_phase_blocked "terraform/aws/dns returned no name servers for ${domain}."
    return
  fi
  set_metadata "dns_zone_id" "${zone_id}"
  set_metadata "dns_name_servers" "$(printf '%s' "${want}" | tr '\n' ',')"

  if dns_zone_delegated "${domain}" "${want}"; then
    log "Zone ${domain} (${zone_id}) is delegated: DNS returns its name servers."
    return
  fi

  local parent="${domain#*.}" ns answer
  echo
  echo "  Zone ${domain} (${zone_id}) was created in this AWS account. Its name servers:"
  while read -r ns; do echo "      ${ns}."; done <<<"${want}"
  cat <<EOF

  NEXT (manual, outside this account): in the DNS of the PARENT zone (${parent}) add ONE record:
      name   ${domain}
      type   NS
      TTL    300
      values the four name servers above (one value each; DNS only if the parent is Cloudflare)
  Whoever manages ${parent} does this: Route53 in another account, Cloudflare, or a registrar.

  VERIFY (any machine, a few minutes after adding the record):
      dig +short NS ${domain}
  EXPECTED answer: exactly the four name servers above, in any order, each ending with a dot:
EOF
  while read -r ns; do echo "      ${ns}."; done <<<"${want}"
  echo

  if ! { : </dev/tty; } 2>/dev/null; then
    mark_phase_blocked "Add the NS record for ${domain} in the parent zone, check it with 'dig +short NS ${domain}' (it must return the four name servers printed above), then re-run the same command."
    return
  fi
  while true; do
    printf 'Type "yes" once the NS record is added and dig shows the name servers above ("no" to stop here): '
    read -r answer < /dev/tty || answer="no"
    case "${answer}" in
      [Yy][Ee][Ss]|[Yy])
        if dns_zone_delegated "${domain}" "${want}"; then
          log "Delegation verified: ${domain} resolves to this zone's name servers."
          return
        fi
        echo "  Not verified. dig +short NS ${domain} currently returns:"
        if [[ -n "$(dns_live_name_servers "${domain}")" ]]; then
          dns_live_name_servers "${domain}" | sed 's/$/./; s/^/      /'
        else
          echo "      (nothing: the record is missing or has not propagated yet)"
        fi
        echo "  It must return the four name servers listed above. Fix the record or wait a few minutes, then answer again."
        ;;
      [Nn]*|"")
        mark_phase_blocked "Stopped before building anything. The zone ${domain} (${zone_id}) is kept: add the NS record in the parent zone, then re-run the same command."
        return
        ;;
      *) echo '  Please answer "yes" or "no".' ;;
    esac
  done
}

# ---- Gateway TLS certificate: issued by the installer when --gateway-domain is given -----------------------------------------------
# Needs (installer identity): acm:RequestCertificate/DescribeCertificate/ListCertificates/ListTagsForCertificate/AddTagsToCertificate,
# route53:ListHostedZones/ChangeResourceRecordSets, elasticloadbalancing:DescribeLoadBalancers.

# "<zone id>" of the public Route53 zone whose name is the longest suffix of the domain (or the --gateway-zone-id override); empty if none.
gateway_find_zone() {
  local domain=$1 override
  override="$(get_metadata "gateway_zone_id")"
  if [[ -n "${override}" ]]; then printf '%s' "${override}"; return 0; fi
  aws route53 list-hosted-zones --query 'HostedZones[?Config.PrivateZone==`false`].[Id,Name]' --output text 2>/dev/null \
    | DOMAIN="${domain}" python3 -c '
import os, sys
d = os.environ["DOMAIN"].rstrip(".") + "."
best = ("", "")
for line in sys.stdin:
    parts = line.split()
    if len(parts) != 2:
        continue
    zid, name = parts
    if (d == name or d.endswith("." + name)) and len(name) > len(best[1]):
        best = (zid.rsplit("/", 1)[-1], name)
print(best[0], end="")
'
}

# ARN of this cluster's certificate for the domain that is still usable (ISSUED or PENDING_VALIDATION); empty if none.
gateway_cert_find() {
  local domain=$1 arn tag
  for arn in $(aws acm list-certificates --region "${AWS_REGION}" --certificate-statuses ISSUED PENDING_VALIDATION \
      --query "CertificateSummaryList[?DomainName=='${domain}'].CertificateArn" --output text 2>/dev/null); do
    tag="$(aws acm list-tags-for-certificate --region "${AWS_REGION}" --certificate-arn "${arn}" \
      --query "Tags[?Key=='straiker:cluster'].Value | [0]" --output text 2>/dev/null)"
    if [[ "${tag}" == "${CLUSTER_NAME}" ]]; then printf '%s' "${arn}"; return 0; fi
  done
}

gateway_cert_status() {
  aws acm describe-certificate --region "${AWS_REGION}" --certificate-arn "$1" --query Certificate.Status --output text 2>/dev/null
}

# "name type value" of the DNS validation record ACM asks for (it appears a few seconds after the request); empty if not yet.
gateway_cert_validation_record() {
  local arn=$1 n rec=""
  for n in 1 2 3 4 5 6 7 8 9 10 11 12; do
    rec="$(aws acm describe-certificate --region "${AWS_REGION}" --certificate-arn "${arn}" \
      --query 'Certificate.DomainValidationOptions[0].ResourceRecord.[Name,Type,Value]' --output text 2>/dev/null)"
    [[ -n "${rec}" && "${rec}" != "None" && "${rec}" != *"None"* ]] && break
    rec=""
    sleep 5
  done
  printf '%s' "${rec}"
}

# route53_upsert <zone id> <name> <type> <value>
route53_upsert() {
  local batch
  batch="$(NAME="$2" TYPE="$3" VALUE="$4" python3 -c '
import json, os
print(json.dumps({"Changes": [{"Action": "UPSERT", "ResourceRecordSet": {"Name": os.environ["NAME"], "Type": os.environ["TYPE"], "TTL": 300,
      "ResourceRecords": [{"Value": os.environ["VALUE"]}]}}]}))')"
  aws route53 change-resource-record-sets --hosted-zone-id "$1" --change-batch "${batch}" >/dev/null
}

# The manual DNS step (domain not in a Route53 zone of this account) as a sheet for the customer's DNS admin: no secrets, written
# whenever a record becomes known and rewritten as the second one (the gateway name) appears.
gateway_dns_handoff() {
  local domain valid record file
  domain="$(get_metadata "gateway_domain")"
  valid="$(get_metadata "gateway_cert_validation")"
  record="$(get_metadata "gateway_dns_record")"
  [[ -n "${domain}" && -n "${valid}${record}" ]] || return 0
  file="${HOME}/.straiker/gateway-dns-handoff-${CLUSTER_NAME}.md"
  mkdir -p "${HOME}/.straiker"
  {
    echo "# DNS records for the Straiker API gateway: ${domain}"
    echo
    echo "Add these where **${domain}** is hosted (no secrets in this sheet; cluster ${CLUSTER_NAME})."
    echo
    echo "## 1. Certificate validation: add this first"
    if [[ -n "${valid}" ]]; then
      read -r vname vtype vvalue <<<"${valid}"
      echo
      echo "| Name | Type | Value |"
      echo "|---|---|---|"
      echo "| \`${vname}\` | ${vtype} | \`${vvalue}\` |"
      echo
      echo "AWS then issues the TLS certificate, usually within minutes. Keep the record: it renews the certificate automatically."
    else
      echo
      echo "Not published yet; re-run the installer and this sheet is updated."
    fi
    echo
    echo "## 2. The gateway name: add this once the installer prints it"
    echo
    if [[ -n "${record}" ]]; then
      read -r dname dtype dvalue <<<"${record}"
      echo "| Name | Type | Value |"
      echo "|---|---|---|"
      echo "| \`${dname}\` | ${dtype} | \`${dvalue}\` |"
    else
      echo "Created after the gateway's load balancer exists (late in the install). The installer prints it and updates this sheet."
    fi
  } >"${file}"
  log "MANUAL STEP: DNS records for ${domain} are in ${file} (send it to whoever manages that DNS)."
}

# Phase: request the gateway certificate early so DNS validation overlaps with the rest of the install. A Route53 zone in this account:
# the validation record is written here. DNS elsewhere: the record to add is printed now and again when the gateway needs the certificate.
phase_gateway_cert() {
  if [[ "${DATA_LAYER}" != "true" ]]; then
    set_phase_status "${CURRENT_PHASE}" "skipped" "--data-layer not set."
    return
  fi
  remember_gateway_settings || return
  if [[ "$(get_metadata "gateway_exposure")" != "public" ]]; then
    log "Gateway exposure is '$(get_metadata "gateway_exposure")': no certificate needed."
    set_phase_status "${CURRENT_PHASE}" "skipped" "gateway not internet-facing."
    return
  fi
  require_command aws
  local domain cert zone rec rname rtype rvalue status
  domain="$(get_metadata "gateway_domain")"
  cert="$(get_metadata "gateway_cert_arn")"
  if [[ "$(get_metadata "gateway_cert_source")" == "own" ]]; then
    status="$(gateway_cert_status "${cert}")"
    if [[ "${status}" == "ISSUED" ]]; then
      log "Using your ACM certificate ${cert} (issued)."
    else
      log "WARNING: your ACM certificate ${cert} is '${status:-not readable}', not ISSUED: the gateway's TLS listener will not work until it is."
    fi
    return
  fi

  # Issue (or reuse) the certificate for --gateway-domain.
  if [[ -z "${cert}" ]]; then cert="$(gateway_cert_find "${domain}")"; fi
  if [[ -z "${cert}" ]]; then
    cert="$(aws acm request-certificate --region "${AWS_REGION}" --domain-name "${domain}" --validation-method DNS \
      --tags "Key=straiker:cluster,Value=${CLUSTER_NAME}" "Key=managed_by,Value=straiker-installer" \
      --query CertificateArn --output text)" || { mark_phase_blocked "Could not request an ACM certificate for ${domain}."; return; }
    log "Requested ACM certificate for ${domain}: ${cert}"
  else
    log "Reusing ACM certificate for ${domain}: ${cert}"
  fi
  set_metadata "gateway_cert_arn" "${cert}"
  set_metadata "gateway_cert_source" "issued"

  status="$(gateway_cert_status "${cert}")"
  [[ "${status}" == "ISSUED" ]] && { log "The certificate is already issued."; return; }

  gateway_cert_publish_validation "${cert}" "${domain}" || return 0
}

# Writes the certificate's DNS validation record to the Route53 zone for the name (this account), or prints it for the person
# who hosts it. Called by gateway-cert and again before the gateway is installed: ACM can take longer than gateway-cert waits to
# publish the record, and gateway-cert is then already done. Returns 1 when ACM has not published it yet.
gateway_cert_publish_validation() {
  local cert=$1 domain=$2 rec rname rtype rvalue zone
  rec="$(gateway_cert_validation_record "${cert}")"
  if [[ -z "${rec}" ]]; then
    log "WARNING: ACM has not published the validation record yet; the gateway step will look again."
    return 1
  fi
  read -r rname rtype rvalue <<<"${rec}"
  set_metadata "gateway_cert_validation" "${rname} ${rtype} ${rvalue}"
  zone="$(gateway_find_zone "${domain}")"
  if [[ -n "${zone}" ]]; then
    route53_upsert "${zone}" "${rname}" "${rtype}" "${rvalue}" \
      || { mark_phase_blocked "Could not write the validation record to Route53 zone ${zone} (needs route53:ChangeResourceRecordSets)."; return; }
    log "Wrote the DNS validation record to Route53 zone ${zone}; ACM validates it in a few minutes while the install continues."
  else
    log "No public Route53 zone for ${domain} in this account. ADD THIS DNS RECORD where ${domain} is hosted (the install continues; the gateway step waits for it):"
    log "    ${rname}  ${rtype}  ${rvalue}"
    gateway_dns_handoff
  fi
}

# Before the gateway chart: the certificate must be ISSUED. Waits for DNS validation; blocks with the record to add if it does not arrive.
gateway_cert_require_issued() {
  [[ "$(get_metadata "gateway_exposure")" == "public" ]] || return 0
  local cert status n rec waits=60
  cert="$(get_metadata "gateway_cert_arn")"
  [[ -n "${cert}" ]] || { mark_phase_blocked "No gateway certificate: run phase gateway-cert."; return 1; }
  [[ -n "$(gateway_find_zone "$(get_metadata "gateway_domain")")" ]] || waits=20 # a person has to add the record: do not wait as long
  # gateway-cert may have finished before ACM published the record: publish it now.
  if [[ -z "$(get_metadata "gateway_cert_validation")" && "$(get_metadata "gateway_cert_source")" == "issued" \
    && "$(gateway_cert_status "${cert}")" == "PENDING_VALIDATION" ]]; then
    gateway_cert_publish_validation "${cert}" "$(get_metadata "gateway_domain")" || true
    [[ "${INSTALL_BLOCKED}" == true ]] && return 1
  fi
  for n in $(seq 1 "${waits}"); do
    status="$(gateway_cert_status "${cert}")"
    [[ "${status}" == "ISSUED" ]] && { log "Gateway certificate is issued."; return 0; }
    [[ "${status}" == "FAILED" || "${status}" == "VALIDATION_TIMED_OUT" || "${status}" == "REVOKED" || "${status}" == "EXPIRED" ]] && break
    sleep 15
  done
  rec="$(get_metadata "gateway_cert_validation")"
  mark_phase_blocked "The gateway certificate ${cert} is '${status:-unknown}', not ISSUED. DNS validation needs this record where $(get_metadata "gateway_domain") is hosted: ${rec:-(run phase gateway-cert to print it)}. Add it (the sheet ${HOME}/.straiker/gateway-dns-handoff-${CLUSTER_NAME}.md has it), wait a few minutes, then re-run this phase."
  return 1
}

# Which controller made the api-gateway Service's load balancer: lbc (AWS Load Balancer Controller), intree (the cloud
# provider's built-in one), or nothing (no Service, or not a LoadBalancer Service).
gateway_service_provisioner() {
  local t
  t="$(kubectl get svc api-gateway -n "${INFRA_NAMESPACE}" -o jsonpath='{.spec.type}/{.metadata.annotations.service\.beta\.kubernetes\.io/aws-load-balancer-type}' 2>/dev/null || true)"
  case "${t}" in LoadBalancer/external) echo lbc ;; LoadBalancer/*) echo intree ;; esac
}

# The gateway's DNS name follows a new load balancer automatically: ExternalDNS (private zone of this install) or the installer
# (public name with a Route53 zone in this account). Only then may the gateway move to a new load balancer on its own.
gateway_dns_automated() {
  local domain
  domain="$(get_metadata "gateway_domain")"
  [[ -n "${domain}" ]] || return 1
  if dns_private; then
    case "$(private_zone_mode)" in create | existing) return 0 ;; esac
    return 1
  fi
  [[ "$(get_metadata "gateway_exposure")" == "public" && -n "$(gateway_find_zone "${domain}")" ]]
}

# A load balancer made by one controller is never taken over by the other: changing the Service's annotations leaves the old
# one running, unused (the orphaned NLB seen after V1). So when the controller changes, delete the Service first: its own
# controller then deletes its load balancer, and helm creates the Service again for the new one. $1 = lbc | intree.
gateway_release_old_lb() {
  local want=$1 have
  have="$(gateway_service_provisioner)"
  [[ -n "${have}" && "${have}" != "${want}" ]] || return 0
  log "api-gateway's load balancer moves to $([[ "${want}" == lbc ]] && echo "the AWS Load Balancer Controller" || echo "the built-in cloud provider"): deleting its Service first so the old load balancer is removed with it (the gateway gets a new load balancer address; DNS is updated below or by ExternalDNS)."
  if ! kubectl delete svc api-gateway -n "${INFRA_NAMESPACE}" --wait=true --timeout=10m >/dev/null; then
    mark_phase_blocked "Could not delete Service api-gateway (its old load balancer is still there). Check: kubectl describe svc api-gateway -n ${INFRA_NAMESPACE}; then re-run this phase."
    return 1
  fi
}

# Fresh install with edge type alb/xalb: platform-services runs before the AWS Load Balancer Controller exists, so the gateway's
# load balancer was made by the built-in one. Once the controller is installed, move the gateway to it (one load balancer
# again, made the same way as on a re-run).
gateway_adopt_lb_controller() {
  local have exposure
  exposure="$(get_metadata "gateway_exposure")"
  [[ -n "${exposure}" && "${exposure}" != "none" ]] && ! gateway_via_alb || return 0
  helm status api-gateway -n "${INFRA_NAMESPACE}" >/dev/null 2>&1 || return 0
  have="$(gateway_service_provisioner)"
  # lbc: nothing to do. intree: move it, only when its DNS name follows. Empty: an earlier hand-over deleted the Service and
  # stopped before helm re-created it: finish it.
  [[ "${have}" == lbc ]] && return 0
  if [[ "${have}" == intree ]] && ! gateway_dns_automated; then
    log "api-gateway stays on the load balancer the built-in cloud provider made (its DNS record is not managed by this install, so a new address would break it). It is in use: nothing is left over."
    return 0
  fi
  local chart="${CHARTS_ROOT}/platform-api-gateway" reuse=--reuse-values help
  [[ -d "${chart}" ]] || return 0
  help="$(helm upgrade --help 2>/dev/null || true)"
  [[ "${help}" == *--reset-then-reuse-values* ]] && reuse=--reset-then-reuse-values
  gateway_release_old_lb lbc || return 1
  if ! helm upgrade api-gateway "${chart}" --namespace "${INFRA_NAMESPACE}" "${reuse}" --wait --timeout 10m \
    --set-string straiker.apiGateway.service.awsLoadBalancerController=true >/dev/null; then
    mark_phase_blocked "Could not re-create the api-gateway Service on the AWS Load Balancer Controller. Re-run phase platform-services (--phase platform-services --rerun-phase)."
    return 1
  fi
  verify_gateway_exposure || return 1
  gateway_dns_ensure
}

# Load balancers of this cluster that no Service or Ingress uses any more (left by an older install, or a manual change).
# Reported, not deleted: deleting one is the operator's call. Only ones older than 15 minutes (a new one may not be in a
# Service's status yet).
report_unused_load_balancers() {
  local vpc used lbs
  vpc="$(aws eks describe-cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" --query 'cluster.resourcesVpcConfig.vpcId' --output text 2>/dev/null || true)"
  [[ -n "${vpc}" && "${vpc}" != "None" ]] || return 0
  used="$(kubectl get svc,ingress -A -o jsonpath='{range .items[*]}{range .status.loadBalancer.ingress[*]}{.hostname}{"\n"}{end}{end}' 2>/dev/null)" || return 0
  lbs="$(aws elbv2 describe-load-balancers --region "${AWS_REGION}" --output json 2>/dev/null || true)"
  [[ -n "${lbs}" ]] || return 0
  local arn dns
  while IFS=$'\t' read -r arn dns; do
    [[ -n "${arn}" ]] || continue
    local tags
    tags="$(aws elbv2 describe-tags --region "${AWS_REGION}" --resource-arns "${arn}" \
      --query 'TagDescriptions[0].Tags[].[Key,Value]' --output text 2>/dev/null || true)"
    printf '%s\n' "${tags}" | grep -qE "^(kubernetes\.io/cluster/${CLUSTER_NAME}[[:space:]]|elbv2\.k8s\.aws/cluster[[:space:]]+${CLUSTER_NAME}$)" || continue
    printf '%s\n' "${used}" | grep -qxF "${dns}" && continue
    log "WARNING: load balancer ${dns} belongs to cluster ${CLUSTER_NAME} but no Service or Ingress uses it (left over). Delete it: aws elbv2 delete-load-balancer --region ${AWS_REGION} --load-balancer-arn ${arn}"
  done < <(VPC="${vpc}" python3 -c '
import json, os, sys, datetime
now = datetime.datetime.now(datetime.timezone.utc)
for lb in json.load(sys.stdin).get("LoadBalancers", []):
    if lb.get("VpcId") != os.environ["VPC"]:
        continue
    try:
        created = datetime.datetime.fromisoformat(str(lb.get("CreatedTime", "")).replace("Z", "+00:00"))
    except ValueError:
        continue
    if created.tzinfo is None:
        created = created.replace(tzinfo=datetime.timezone.utc)
    if (now - created).total_seconds() < 900:
        continue
    print("%s\t%s" % (lb["LoadBalancerArn"], lb["DNSName"]))
' <<<"${lbs}" 2>/dev/null || true)
}

# After the gateway is up: point the name at the load balancer (Route53 zone in this account), or print the record to add.
gateway_dns_ensure() {
  local domain host zone lbzone
  domain="$(get_metadata "gateway_domain")"
  [[ -n "${domain}" && "$(get_metadata "gateway_exposure")" == "public" ]] || return 0
  if gateway_via_alb; then
    host="$(kubectl get ingress "${EDGE_RELEASE}-xalb-api" -n "${INFRA_NAMESPACE}" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null)"
  else
    host="$(kubectl get svc api-gateway -n "${INFRA_NAMESPACE}" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null)"
  fi
  [[ -n "${host}" ]] || { log "WARNING: no load balancer address yet: point ${domain} at it (CNAME) once it exists."; return 0; }
  zone="$(gateway_find_zone "${domain}")"
  if [[ -z "${zone}" ]]; then
    log "ADD THIS DNS RECORD where ${domain} is hosted:  ${domain}  CNAME  ${host}"
    set_metadata "gateway_dns_record" "${domain} CNAME ${host}"
    gateway_dns_handoff
    return 0
  fi
  # A CNAME is not allowed at a zone apex: use an alias to the load balancer there.
  if [[ "$(aws route53 get-hosted-zone --id "${zone}" --query HostedZone.Name --output text 2>/dev/null)" == "${domain}." ]]; then
    lbzone="$(aws elbv2 describe-load-balancers --region "${AWS_REGION}" --query "LoadBalancers[?DNSName=='${host}'].CanonicalHostedZoneId | [0]" --output text 2>/dev/null)"
    if [[ -z "${lbzone}" || "${lbzone}" == "None" ]]; then
      log "ADD THIS DNS RECORD (an alias, ${domain} is the zone apex):  ${domain}  A ALIAS ${host}"; return 0
    fi
    aws route53 change-resource-record-sets --hosted-zone-id "${zone}" --change-batch \
      "{\"Changes\":[{\"Action\":\"UPSERT\",\"ResourceRecordSet\":{\"Name\":\"${domain}\",\"Type\":\"A\",\"AliasTarget\":{\"HostedZoneId\":\"${lbzone}\",\"DNSName\":\"${host}\",\"EvaluateTargetHealth\":false}}}]}" >/dev/null \
      || { log "WARNING: could not write the alias record for ${domain}."; return 0; }
  else
    route53_upsert "${zone}" "${domain}" CNAME "${host}" || { log "WARNING: could not write the DNS record for ${domain} (needs route53:ChangeResourceRecordSets)."; return 0; }
  fi
  log "Pointed ${domain} at the gateway load balancer (Route53 zone ${zone}). Gateway URL: https://${domain}"
}

# The gateway must never be internet-facing unless --gateway-exposure public was chosen (with TLS and, ideally, source ranges). Looks
# the load balancer up by its hostname and blocks if it is public by accident. No hostname (exposure none, or still pending): nothing
# to check yet. Also run by verify-data-layer.
gateway_lb_scheme() {
  local host=$1 scheme
  scheme="$(aws elbv2 describe-load-balancers --region "${AWS_REGION}" --query "LoadBalancers[?DNSName=='${host}'].Scheme | [0]" --output text 2>/dev/null)"
  if [[ -z "${scheme}" || "${scheme}" == "None" ]]; then
    scheme="$(aws elb describe-load-balancers --region "${AWS_REGION}" --query "LoadBalancerDescriptions[?DNSName=='${host}'].Scheme | [0]" --output text 2>/dev/null)"
  fi
  [[ "${scheme}" == "None" ]] && scheme=""
  printf '%s' "${scheme}"
}

verify_gateway_exposure() {
  local mode host="" scheme="" n
  mode="$(get_metadata "gateway_exposure")"
  [[ "${mode}" == "none" ]] && return 0
  for n in 1 2 3 4 5 6 7 8 9 10 11 12; do
    host="$(kubectl get svc api-gateway -n "${INFRA_NAMESPACE}" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null)"
    [[ -n "${host}" ]] && break
    sleep 10
  done
  if [[ -z "${host}" ]]; then
    log "WARNING: the api-gateway load balancer has no address yet; check 'kubectl describe svc api-gateway -n ${INFRA_NAMESPACE}'."
    return 0
  fi
  scheme="$(gateway_lb_scheme "${host}")"
  if [[ "${mode}" != "public" && "${scheme}" == "internet-facing" ]]; then
    mark_phase_blocked "The api-gateway load balancer ${host} is INTERNET-FACING but --gateway-exposure is '${mode}'. An older install left it (a load balancer's scheme cannot change in place). Delete the Service so a new internal one is created, then re-run this phase: kubectl delete svc api-gateway -n ${INFRA_NAMESPACE}"
    return 1
  fi
  log "api-gateway load balancer is ${scheme:-of unknown scheme} (exposure ${mode})."
}

# Post-install checks for the AWS data tier (opt-in via --data-layer). Gate between the data
# layer and the app charts (core/ascend/defend): any FAIL blocks the run so those charts don't
# install against a broken database, Redis or model volume.
# External Secrets Operator + the ClusterSecretStore "aws-sm" (Secrets Manager, region of the cluster).
# Auth is the controller's Pod Identity role (no keys); see "eso" in the aws-data pod_identities.
phase_external_secrets() {
  require_command helm
  require_command kubectl
  ensure_k8s_ready_for_charts || return

  local eso_chart
  eso_chart="$(third_party_chart external-secrets "${ESO_VERSION}" "${ESO_HELM_REPO_NAME}" "${ESO_HELM_REPO_URL}")" || return

  # This phase runs before Karpenter has any NodePool (straiker-system creates them later), so on a fresh cluster the only node is
  # the tainted system node: without this toleration the three pods stay Pending until Helm's wait times out. The artifact sync
  # jobs (the next phase) tolerate the same taint for the same reason.
  local eso_toleration_args=() eso_scope
  for eso_scope in "tolerations" "webhook.tolerations" "certController.tolerations"; do
    eso_toleration_args+=(
      --set-string "${eso_scope}[0].key=CriticalAddonsOnly"
      --set-string "${eso_scope}[0].operator=Equal"
      --set-string "${eso_scope}[0].value=true"
      --set-string "${eso_scope}[0].effect=NoSchedule"
    )
  done
  release_preload_image external-secrets/external-secrets || return
  local eso_image_args=() arg
  while IFS= read -r arg; do eso_image_args+=("${arg}"); done < <(third_party_image_args external-secrets)
  helm upgrade --install "${ESO_RELEASE}" "${eso_chart}" \
    --version "${ESO_VERSION}" \
    --namespace "${ESO_NAMESPACE}" \
    --create-namespace \
    --set "installCRDs=true" \
    --set "serviceAccount.name=${ESO_SERVICE_ACCOUNT}" \
    "${eso_toleration_args[@]}" \
    ${eso_image_args[@]+"${eso_image_args[@]}"} \
    --wait \
    --timeout "${HELM_TIMEOUT}"

  # The webhook must be serving before the store (a CRD instance) is admitted.
  kubectl -n "${ESO_NAMESPACE}" rollout status deploy/"${ESO_RELEASE}-webhook" --timeout=180s >/dev/null

  kubectl apply -f - >/dev/null <<EOF
apiVersion: external-secrets.io/v1beta1
kind: ClusterSecretStore
metadata:
  name: ${ESO_STORE_NAME}
spec:
  provider:
    aws:
      service: SecretsManager
      region: ${AWS_REGION}
EOF

  local i state=""
  for i in $(seq 1 30); do
    state="$(kubectl get clustersecretstore "${ESO_STORE_NAME}" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
    [[ "${state}" == "True" ]] && break
    sleep 5
  done
  if [[ "${state}" != "True" ]]; then
    mark_phase_blocked "ClusterSecretStore '${ESO_STORE_NAME}' is not Ready. Check: kubectl describe clustersecretstore ${ESO_STORE_NAME} (the 'eso' Pod Identity role comes from phase 'aws-data'; restart the ESO pods if the role was created after they started)."
    return
  fi
  log "ESO ${ESO_VERSION} installed; ClusterSecretStore '${ESO_STORE_NAME}' is Ready."
}

# K8s Secret "opensearch-credentials" (username/password/url of the managed OpenSearch domain) synced from
# Secrets Manager "<cluster>/opensearch/main" with an ExternalSecret. Needs phase 'external-secrets'.
ensure_opensearch_credentials_secret() {
  local secret_name="$1"
  if ! kubectl get clustersecretstore "${ESO_STORE_NAME}" >/dev/null 2>&1; then
    mark_phase_blocked "ClusterSecretStore '${ESO_STORE_NAME}' not found. Run phase 'external-secrets' first."
    return 1
  fi
  kubectl create namespace "${INFRA_NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl apply -n "${INFRA_NAMESPACE}" -f - >/dev/null <<EOF
apiVersion: external-secrets.io/v1beta1
kind: ExternalSecret
metadata:
  name: opensearch-credentials
spec:
  refreshInterval: 1h
  secretStoreRef: {name: ${ESO_STORE_NAME}, kind: ClusterSecretStore}
  target: {name: opensearch-credentials, creationPolicy: Owner}
  data:
    - {secretKey: username, remoteRef: {key: ${secret_name}, property: username}}
    - {secretKey: password, remoteRef: {key: ${secret_name}, property: password}}
    - {secretKey: url, remoteRef: {key: ${secret_name}, property: url}}
EOF
  if ! kubectl wait externalsecret/opensearch-credentials -n "${INFRA_NAMESPACE}" --for=condition=Ready --timeout=120s >/dev/null 2>&1; then
    mark_phase_blocked "ExternalSecret opensearch-credentials is not Ready (secret '${secret_name}'). Check: kubectl describe externalsecret opensearch-credentials -n ${INFRA_NAMESPACE}"
    return 1
  fi
}

# Public https origin of the frontend (what the Cognito app client must allow as callback host): the custom
# domain's "straiker" host for edge types that have one, else the bundled edge's hostname.
app_origin() {
  local d
  d="$(get_metadata "custom_domain")"
  if [[ -n "${d}" && ( "${EDGE_TYPE}" == "none" || "${EDGE_TYPE}" == "alb" || "${EDGE_TYPE}" == "xalb" || "${EDGE_TYPE}" == "tailscale" ) ]]; then
    printf 'https://%s' "$(custom_domain_hostname straiker)"
  else
    printf 'https://app.straiker.internal:8443'
  fi
}

# K8s Secret "cognito-oidc" (the app client's secret, from Secrets Manager "<cluster>/cognito/main") via an ExternalSecret.
ensure_cognito_oidc_secret() {
  local secret_name="$1"
  if ! kubectl get clustersecretstore "${ESO_STORE_NAME}" >/dev/null 2>&1; then
    mark_phase_blocked "ClusterSecretStore '${ESO_STORE_NAME}' not found. Run phase 'external-secrets' first."
    return 1
  fi
  kubectl apply -n "${INFRA_NAMESPACE}" -f - >/dev/null <<EOF
apiVersion: external-secrets.io/v1beta1
kind: ExternalSecret
metadata:
  name: cognito-oidc
spec:
  refreshInterval: 1h
  secretStoreRef: {name: ${ESO_STORE_NAME}, kind: ClusterSecretStore}
  target: {name: cognito-oidc, creationPolicy: Owner}
  data:
    - {secretKey: client_secret, remoteRef: {key: ${secret_name}, property: client_secret}}
    - {secretKey: client_id, remoteRef: {key: ${secret_name}, property: client_id}}
    - {secretKey: issuer, remoteRef: {key: ${secret_name}, property: issuer}}
EOF
  if ! kubectl wait externalsecret/cognito-oidc -n "${INFRA_NAMESPACE}" --for=condition=Ready --timeout=120s >/dev/null 2>&1; then
    mark_phase_blocked "ExternalSecret cognito-oidc is not Ready (secret '${secret_name}'). Check: kubectl describe externalsecret cognito-oidc -n ${INFRA_NAMESPACE}"
    return 1
  fi
}

# Creates the first admin in the Cognito pool (no invitation email; permanent password from Secrets Manager
# "<cluster>/cognito/main-admin") if missing. With --reset-admin-password the password is set again (recovery:
# someone with IAM access to the pool can always get back in). The password goes through a 0600 temp file, not argv.
ensure_cognito_admin_user() {
  local email="$1" pool admin_secret tmp
  pool="$(get_metadata "cognito_pool_id")"
  admin_secret="$(get_metadata "cognito_admin_secret_name")"
  require_command aws
  require_command python3
  if [[ -z "${pool}" || -z "${admin_secret}" ]]; then
    mark_phase_blocked "No Cognito pool in install state. Run phase 'aws-data' first."
    return 1
  fi
  local exists=false
  aws cognito-idp admin-get-user --user-pool-id "${pool}" --username "${email}" --region "${AWS_REGION}" >/dev/null 2>&1 && exists=true
  if [[ "${exists}" == "true" && "${RESET_ADMIN_PASSWORD}" != "true" ]]; then
    return 0
  fi
  if [[ "${exists}" != "true" ]]; then
    aws cognito-idp admin-create-user --user-pool-id "${pool}" --username "${email}" --region "${AWS_REGION}" \
      --user-attributes "Name=email,Value=${email}" "Name=email_verified,Value=true" \
      --message-action SUPPRESS >/dev/null \
      || { mark_phase_blocked "Could not create Cognito user ${email} in pool ${pool}."; return 1; }
    log "Created Cognito admin user ${email}."
  fi
  if [[ "${ROTATE_ADMIN_PASSWORD}" == "true" ]]; then
    tmp="$(mktemp)"
    chmod 600 "${tmp}"
    python3 -c 'import json, secrets, string
sym = "!#%*-_="
while True:
    p = "".join(secrets.choice(string.ascii_letters + string.digits + sym) for _ in range(24))
    if any(c.islower() for c in p) and any(c.isupper() for c in p) and any(c.isdigit() for c in p) and any(c in sym for c in p):
        break
print(json.dumps({"password": p}))' > "${tmp}"
    if ! aws secretsmanager put-secret-value --secret-id "${admin_secret}" --region "${AWS_REGION}" --secret-string "file://${tmp}" >/dev/null; then
      rm -f "${tmp}"
      mark_phase_blocked "Could not store the new admin password in Secrets Manager."
      return 1
    fi
    rm -f "${tmp}"
    log "Generated a new password for ${email} in Secrets Manager."
  fi
  tmp="$(mktemp)"
  chmod 600 "${tmp}"
  aws secretsmanager get-secret-value --secret-id "${admin_secret}" --region "${AWS_REGION}" --query SecretString --output text \
    | python3 -c 'import json,sys; print(json.dumps({"UserPoolId": sys.argv[1], "Username": sys.argv[2], "Password": json.load(sys.stdin)["password"], "Permanent": True}))' "${pool}" "${email}" > "${tmp}"
  if ! aws cognito-idp admin-set-user-password --cli-input-json "file://${tmp}" --region "${AWS_REGION}" >/dev/null; then
    rm -f "${tmp}"
    mark_phase_blocked "Could not set the Cognito password for ${email}."
    return 1
  fi
  rm -f "${tmp}"
  log "Cognito password for ${email} set from Secrets Manager '${admin_secret}'."
}

# Creates or updates a Secrets Manager secret from a file (the value never goes through argv).
sm_put_secret_file() {
  local id="$1" file="$2"
  if aws secretsmanager describe-secret --secret-id "${id}" --region "${AWS_REGION}" >/dev/null 2>&1; then
    aws secretsmanager put-secret-value --secret-id "${id}" --region "${AWS_REGION}" --secret-string "file://${file}" >/dev/null
  else
    aws secretsmanager create-secret --name "${id}" --region "${AWS_REGION}" --secret-string "file://${file}" >/dev/null
  fi
}

# Checks the provider is reachable and sane before anything is applied. SAML: the metadata (URL or file) is valid XML
# with an IdP SSO endpoint and a signing certificate that is not expired (warns under 60 days). OIDC: the discovery
# document is https, names the issuer and has the endpoints. Remembers the certificate's end date for the verify phase.
# $1 = Cognito type, $2 = metadata URL, $3 = metadata file, $4 = issuer.
sso_preflight() {
  local ctype="$1" url="$2" file="$3" issuer="$4" tmp out
  require_command curl
  require_command openssl
  require_command python3
  tmp="$(mktemp)"
  chmod 600 "${tmp}"
  case "${ctype}" in
    SAML)
      if [[ -n "${url}" ]]; then
        if ! curl -fsS --max-time 20 --proto '=https' -o "${tmp}" "${url}" 2>/dev/null; then
          rm -f "${tmp}"
          if identity_keycloak; then
            mark_phase_blocked "The SAML metadata URL is not reachable from here (${url}). The installer reads it to configure Keycloak: use --sso-saml-metadata-file (download it from the provider) instead."
          else
            mark_phase_blocked "The SAML metadata URL is not reachable from here (${url}). Cognito fetches it from AWS, so it must be public: use --sso-saml-metadata-file for a private provider, or --skip-sso-preflight if only this machine cannot reach it."
          fi
          return 1
        fi
      else
        cp "${file}" "${tmp}"
      fi
      if ! out="$(python3 -W ignore -c '
import datetime, re, subprocess, sys
import xml.etree.ElementTree as ET
x = open(sys.argv[1], encoding="utf-8").read()
try:
    root = ET.fromstring(x)
except ET.ParseError as e:
    print("the SAML metadata is not valid XML (%s)" % e); sys.exit(1)
if "IDPSSODescriptor" not in x or "SingleSignOnService" not in x:
    print("the SAML metadata has no IDPSSODescriptor / SingleSignOnService (is it the identity provider metadata?)"); sys.exit(1)
ends = []
for c in re.findall(r"<(?:\w+:)?X509Certificate>\s*([^<]+?)\s*</", x):
    pem = "-----BEGIN CERTIFICATE-----\n" + "\n".join(re.findall(".{1,64}", re.sub(r"\s+", "", c))) + "\n-----END CERTIFICATE-----\n"
    r = subprocess.run(["openssl", "x509", "-noout", "-enddate"], input=pem, capture_output=True, text=True)
    if r.returncode == 0:
        ends.append(datetime.datetime.strptime(r.stdout.strip().split("=")[1], "%b %d %H:%M:%S %Y %Z"))
if not ends:
    print("the SAML metadata has no readable signing certificate"); sys.exit(1)
last = max(ends)
days = (last - datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)).days
if days < 0:
    print("every signing certificate in the SAML metadata has expired (%s)" % last.date()); sys.exit(1)
print("%d %s" % (days, last.date()))
' "${tmp}" 2>&1)"; then
        rm -f "${tmp}"
        mark_phase_blocked "SAML metadata check failed: ${out}"
        return 1
      fi
      set_metadata "sso_cert_not_after" "${out#* }"
      if [[ "${out%% *}" -lt 60 ]]; then
        log "WARN  The SAML signing certificate expires in ${out%% *} days (${out#* }); ask the customer to rotate it and re-run phase aws-data with the new metadata."
      else
        log "SAML metadata OK; signing certificate valid until ${out#* }."
      fi
      ;;
    OIDC)
      if ! curl -fsS --max-time 20 --proto '=https' -o "${tmp}" "${issuer%/}/.well-known/openid-configuration" 2>/dev/null; then
        rm -f "${tmp}"
        if identity_keycloak; then
          mark_phase_blocked "The OIDC discovery document is not reachable from here (${issuer%/}/.well-known/openid-configuration). The installer reads it to configure Keycloak; Keycloak itself must also reach the provider's token and JWKS URLs."
        else
          mark_phase_blocked "The OIDC discovery document is not reachable (${issuer%/}/.well-known/openid-configuration). Cognito fetches it from AWS, so the issuer must be public; use --skip-sso-preflight if only this machine cannot reach it."
        fi
        return 1
      fi
      if ! out="$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
iss = sys.argv[2].rstrip("/")
if str(d.get("issuer", "")).rstrip("/") != iss:
    print("the discovery document names issuer %r, not %r" % (d.get("issuer"), iss)); sys.exit(1)
for k in ("authorization_endpoint", "token_endpoint", "jwks_uri"):
    if not str(d.get(k, "")).startswith("https://"):
        print("the discovery document has no https %s" % k); sys.exit(1)
print("ok")
' "${tmp}" "${issuer}" 2>&1)"; then
        rm -f "${tmp}"
        mark_phase_blocked "OIDC discovery check failed: ${out}"
        return 1
      fi
      log "OIDC discovery OK for ${issuer}."
      ;;
  esac
  rm -f "${tmp}"
}

# Validates and remembers the customer's SSO settings (flags -> install state); secrets go to Secrets Manager
# (<cluster>/cognito/sso-credentials). Run before the Cognito pool is applied.
remember_sso_settings() {
  [[ -n "${SSO_TYPE}${SSO_NAME}${SSO_SAML_METADATA_URL}${SSO_SAML_METADATA_FILE}${SSO_OIDC_ISSUER}" ]] || return 0
  local type ctype name
  type="$(printf '%s' "${SSO_TYPE}" | tr '[:upper:]' '[:lower:]')"
  if [[ -z "${type}" ]]; then
    if [[ -n "${SSO_SAML_METADATA_URL}${SSO_SAML_METADATA_FILE}" ]]; then type=saml; elif [[ -n "${SSO_OIDC_ISSUER}" ]]; then type=oidc; fi
  fi
  if identity_keycloak; then
    # Keycloak: the name is the provider's alias in the realm (built-ins keep Keycloak's own ids).
    case "${type}" in
      google) ctype=Google; name=google ;;
      microsoft) ctype=Microsoft; name=microsoft ;;
      github) ctype=GitHub; name=github ;;
      facebook) ctype=Facebook; name=facebook ;;
      saml) ctype=SAML; name="${SSO_NAME}" ;;
      oidc) ctype=OIDC; name="${SSO_NAME}" ;;
      *)
        mark_phase_blocked "--sso-type with --identity keycloak must be one of saml, oidc, google, microsoft, github, facebook (Okta, Entra ID, PingOne, ADFS: saml or oidc)."
        return 1
        ;;
    esac
  else
    case "${type}" in
      google) ctype=Google; name=Google ;;
      facebook) ctype=Facebook; name=Facebook ;;
      amazon) ctype=LoginWithAmazon; name=LoginWithAmazon ;;
      apple) ctype=SignInWithApple; name=SignInWithApple ;;
      saml) ctype=SAML; name="${SSO_NAME}" ;;
      oidc) ctype=OIDC; name="${SSO_NAME}" ;;
      *)
        mark_phase_blocked "--sso-type must be one of google, facebook, amazon, apple, saml, oidc."
        return 1
        ;;
    esac
  fi
  if [[ "${ctype}" == "SAML" || "${ctype}" == "OIDC" ]]; then
    # Keycloak's own social aliases are only reserved for --identity keycloak (Cognito accepts them as custom names).
    local reserved='^(COGNITO|Google|Facebook|LoginWithAmazon|SignInWithApple)$'
    identity_keycloak && reserved='^(COGNITO|Google|Facebook|LoginWithAmazon|SignInWithApple|google|microsoft|github|facebook)$'
    if [[ ! "${name}" =~ ^[A-Za-z0-9][A-Za-z0-9-]{1,30}[A-Za-z0-9]$ ]] || [[ "${name}" =~ ${reserved} ]]; then
      mark_phase_blocked "--sso-name is required for saml/oidc: 3-32 letters, digits or hyphens (no underscore), not a built-in provider name."
      return 1
    fi
  fi
  if [[ -z "${SSO_DOMAINS}" ]]; then
    mark_phase_blocked "SSO needs --sso-domains <a.com,b.com> (the email domains allowed to sign in through SSO)."
    return 1
  fi
  local d
  for d in ${SSO_DOMAINS//,/ }; do
    if [[ ! "${d}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]]; then
      mark_phase_blocked "--sso-domains: '${d}' is not a valid domain."
      return 1
    fi
  done

  # A different provider than the one already set up orphans the users who signed in through it.
  local prev_name prev_type
  prev_name="$(get_metadata "sso_name")"
  prev_type="$(get_metadata "sso_type")"
  if [[ -n "${prev_name}" && ( "${prev_name}" != "${name}" || "${prev_type}" != "${ctype}" ) && "${ALLOW_SSO_CHANGE}" != "true" ]]; then
    mark_phase_blocked "SSO provider '${prev_name}' (${prev_type}) is already set up; switching to '${name}' (${ctype}) orphans the users who signed in through it. Re-run with --allow-sso-change to do it anyway."
    return 1
  fi

  # Per-type inputs.
  local meta_file="" cs="${SSO_CLIENT_SECRET:-${SSO_OIDC_CLIENT_SECRET:-}}" apple_key="${SSO_APPLE_PRIVATE_KEY:-}"
  case "${ctype}" in
    SAML)
      if [[ -n "${SSO_SAML_METADATA_URL}" && ! "${SSO_SAML_METADATA_URL}" =~ ^https:// ]]; then
        mark_phase_blocked "--sso-saml-metadata-url must be https."
        return 1
      fi
      if [[ -z "${SSO_SAML_METADATA_URL}" && -z "${SSO_SAML_METADATA_FILE}" ]]; then
        mark_phase_blocked "SAML needs --sso-saml-metadata-url <https url> or --sso-saml-metadata-file <xml>."
        return 1
      fi
      if [[ -n "${SSO_SAML_METADATA_FILE}" && ! -r "${SSO_SAML_METADATA_FILE}" ]]; then
        mark_phase_blocked "Cannot read --sso-saml-metadata-file ${SSO_SAML_METADATA_FILE}."
        return 1
      fi
      meta_file="${SSO_SAML_METADATA_FILE}"
      ;;
    OIDC)
      if [[ ! "${SSO_OIDC_ISSUER}" =~ ^https:// || -z "${SSO_CLIENT_ID}" ]]; then
        mark_phase_blocked "OIDC needs --sso-oidc-issuer <https url> and --sso-client-id <id> (secret in env SSO_CLIENT_SECRET)."
        return 1
      fi
      ;;
    SignInWithApple)
      if [[ -n "${SSO_APPLE_PRIVATE_KEY_FILE}" ]]; then
        [[ -r "${SSO_APPLE_PRIVATE_KEY_FILE}" ]] || { mark_phase_blocked "Cannot read --sso-apple-private-key-file."; return 1; }
        apple_key="$(cat "${SSO_APPLE_PRIVATE_KEY_FILE}")"
      fi
      if [[ -z "${SSO_CLIENT_ID}" || -z "${SSO_APPLE_TEAM_ID}" || -z "${SSO_APPLE_KEY_ID}" ]]; then
        mark_phase_blocked "Sign in with Apple needs --sso-client-id (Services ID), --sso-apple-team-id, --sso-apple-key-id and the private key (--sso-apple-private-key-file or env SSO_APPLE_PRIVATE_KEY)."
        return 1
      fi
      if [[ -n "${apple_key}" && "${apple_key}" != *"BEGIN PRIVATE KEY"* ]]; then
        mark_phase_blocked "The Apple private key is not a PEM (.p8) key."
        return 1
      fi
      ;;
    *)
      if [[ -z "${SSO_CLIENT_ID}" ]]; then
        mark_phase_blocked "${ctype} needs --sso-client-id (secret in env SSO_CLIENT_SECRET)."
        return 1
      fi
      ;;
  esac

  # Secrets: new values go to Secrets Manager; otherwise the stored ones must exist (prompt on a terminal).
  local sid="${CLUSTER_NAME}/cognito/sso-credentials"
  if [[ "${ctype}" != "SAML" ]]; then
    local stored=false
    aws secretsmanager describe-secret --secret-id "${sid}" --region "${AWS_REGION}" >/dev/null 2>&1 && stored=true
    if [[ -z "${cs}" && -z "${apple_key}" && "${stored}" != "true" ]]; then
      if [[ -t 0 && "${ctype}" != "SignInWithApple" ]]; then
        read -rsp "Client secret for ${name}: " cs || true
        echo
      fi
      if [[ -z "${cs}" ]]; then
        mark_phase_blocked "${ctype} needs its secret: env SSO_CLIENT_SECRET (or SSO_APPLE_PRIVATE_KEY / --sso-apple-private-key-file for Apple)."
        return 1
      fi
    fi
    if [[ -n "${cs}" || -n "${apple_key}" ]]; then
      local stmp
      stmp="$(mktemp)"
      chmod 600 "${stmp}"
      CS="${cs}" AK="${apple_key}" python3 -c 'import json, os; print(json.dumps({"client_secret": os.environ["CS"], "apple_private_key": os.environ["AK"]}))' > "${stmp}"
      if ! sm_put_secret_file "${sid}" "${stmp}"; then
        rm -f "${stmp}"
        mark_phase_blocked "Could not store the SSO credentials in Secrets Manager (${sid})."
        return 1
      fi
      rm -f "${stmp}"
    fi
  fi

  if [[ "${ctype}" == "SAML" && -n "${meta_file}" ]]; then
    mkdir -p "${HOME}/.straiker"
    cp "${meta_file}" "${HOME}/.straiker/sso-metadata-${CLUSTER_NAME}.xml"
    chmod 600 "${HOME}/.straiker/sso-metadata-${CLUSTER_NAME}.xml"
    set_metadata "sso_saml_metadata_file" "${HOME}/.straiker/sso-metadata-${CLUSTER_NAME}.xml"
  elif [[ "${ctype}" == "SAML" ]]; then
    set_metadata "sso_saml_metadata_file" ""
  fi

  if [[ "${SKIP_SSO_PREFLIGHT}" != "true" && ( "${ctype}" == "SAML" || "${ctype}" == "OIDC" ) ]]; then
    sso_preflight "${ctype}" "${SSO_SAML_METADATA_URL}" "${meta_file}" "${SSO_OIDC_ISSUER}" || return 1
  fi

  set_metadata "sso_name" "${name}"
  set_metadata "sso_type" "${ctype}"
  set_metadata "sso_saml_metadata_url" "${SSO_SAML_METADATA_URL}"
  set_metadata "sso_oidc_issuer" "${SSO_OIDC_ISSUER}"
  set_metadata "sso_client_id" "${SSO_CLIENT_ID}"
  set_metadata "sso_email_claim" "${SSO_EMAIL_CLAIM}"
  set_metadata "sso_domains" "${SSO_DOMAINS}"
  set_metadata "sso_apple_team_id" "${SSO_APPLE_TEAM_ID}"
  set_metadata "sso_apple_key_id" "${SSO_APPLE_KEY_ID}"
  set_metadata "sso_tenant_id" "${SSO_TENANT_ID}"
}

# JSON for Terraform's cognito_identity_providers from the remembered settings ({} when none). Secrets are read from
# Secrets Manager; the result goes to tofu through TF_VAR (never argv or a file).
sso_identity_providers_json() {
  local name type
  name="$(get_metadata "sso_name")"
  if [[ -z "${name}" ]]; then
    printf '{}'
    return 0
  fi
  type="$(get_metadata "sso_type")"
  local creds="{}" meta_xml=""
  if [[ "${type}" != "SAML" ]]; then
    creds="$(aws secretsmanager get-secret-value --secret-id "${CLUSTER_NAME}/cognito/sso-credentials" --region "${AWS_REGION}" --query SecretString --output text 2>/dev/null || echo '{}')"
  elif [[ -n "$(get_metadata "sso_saml_metadata_file")" && -r "$(get_metadata "sso_saml_metadata_file")" ]]; then
    meta_xml="$(cat "$(get_metadata "sso_saml_metadata_file")")"
  fi
  NAME="${name}" TYPE="${type}" SAML="$(get_metadata "sso_saml_metadata_url")" META_XML="${meta_xml}" \
    ISSUER="$(get_metadata "sso_oidc_issuer")" CLIENT="$(get_metadata "sso_client_id")" CREDS="${creds}" \
    CLAIM="$(get_metadata "sso_email_claim")" DOMAINS="$(get_metadata "sso_domains")" \
    TEAM="$(get_metadata "sso_apple_team_id")" KEY="$(get_metadata "sso_apple_key_id")" python3 -c '
import json, os
e = os.environ
c = json.loads(e["CREDS"] or "{}")
p = {"type": e["TYPE"], "domains": [d.strip() for d in e["DOMAINS"].split(",") if d.strip()]}
if e["CLAIM"]:
    p["email_claim"] = e["CLAIM"]
if e["TYPE"] == "SAML":
    if e["SAML"]:
        p["saml_metadata_url"] = e["SAML"]
    else:
        p["saml_metadata_file"] = e["META_XML"]
else:
    p["client_id"] = e["CLIENT"]
    if e["TYPE"] == "OIDC":
        p["oidc_issuer"] = e["ISSUER"]
    if e["TYPE"] == "SignInWithApple":
        p.update({"apple_team_id": e["TEAM"], "apple_key_id": e["KEY"], "apple_private_key": c.get("apple_private_key", "")})
    else:
        p["client_secret"] = c.get("client_secret", "")
print(json.dumps({e["NAME"]: p}))'
}

# Writes the hand-over sheet for the customer's IT (no secrets): what to register in their provider, and what to send
# back. Per provider type; the values come from the Cognito outputs in install state.
write_sso_handoff() {
  local name type file acs eid redir domains
  name="$(get_metadata "sso_name")"
  [[ -n "${name}" ]] || return 0
  type="$(get_metadata "sso_type")"
  acs="$(get_metadata "cognito_saml_acs_url")"
  eid="$(get_metadata "cognito_entity_id")"
  redir="$(get_metadata "cognito_oidc_redirect_uri")"
  domains="$(get_metadata "sso_domains")"
  mkdir -p "${HOME}/.straiker"
  file="${HOME}/.straiker/sso-handoff-${CLUSTER_NAME}.md"
  {
    echo "# Straiker single sign-on: setup for your identity provider (${type})"
    echo
    echo "Users with an email in these domains can sign in: ${domains}. New users get the read-only viewer role."
    echo
    case "${type}" in
      SAML)
        echo "Register Straiker as a SAML application (service provider) in your identity provider:"
        echo
        echo "- Single sign-on URL / ACS URL: ${acs}"
        echo "- Audience URI / Entity ID: ${eid}"
        echo "- Name ID format: EmailAddress"
        echo "- Send the user's email as the attribute \`$(get_metadata "sso_email_claim")\` (default: http://schemas.xmlsoap.org/ws/2005/05/identity/claims/emailaddress)"
        echo "- Sign the assertion (Okta, Entra, ADFS and OneLogin do by default)"
        echo
        echo "Then send us the identity provider's metadata (URL, or the XML file if it is not public)."
        echo "Cognito fetches a metadata URL from the internet, so it must be publicly reachable."
        ;;
      OIDC)
        echo "Register Straiker as an OpenID Connect web application (confidential client, authorization code flow):"
        echo
        echo "- Redirect (callback) URI: ${redir}"
        echo "- Scopes: openid email profile"
        echo "- Token endpoint authentication method: client secret in the request body (client_secret_post). Amazon Cognito does not support HTTP Basic towards an external provider; PingOne defaults to Basic, so set \"Client Secret Post\" there"
        echo "- Make sure ID tokens carry the user's email (claim \`$(get_metadata "sso_email_claim")\` if not the standard \`email\`)"
        echo
        echo "Then send us the issuer URL, client ID and client secret. The issuer must be publicly reachable."
        ;;
      Google)
        echo "In Google Cloud Console > APIs & Services > Credentials, create an OAuth client ID (Web application):"
        echo
        echo "- Authorized redirect URI: ${redir}"
        echo "- Scopes: openid, email, profile (OAuth consent screen: Internal for a Workspace-only audience)"
        echo
        echo "Then send us the client ID and client secret."
        ;;
      Facebook)
        echo "In Meta for Developers, create an app with the Facebook Login product:"
        echo
        echo "- Valid OAuth redirect URI: ${redir}"
        echo "- Permissions: public_profile, email"
        echo
        echo "Then send us the App ID and App secret."
        ;;
      LoginWithAmazon)
        echo "In the Login with Amazon console, create a security profile and a web application:"
        echo
        echo "- Allowed return URL: ${redir}"
        echo "- Scope: profile"
        echo
        echo "Then send us the Client ID and Client secret."
        ;;
      SignInWithApple)
        echo "In the Apple Developer account, create a Services ID with Sign in with Apple and a key:"
        echo
        echo "- Return URL: ${redir}"
        echo "- Domain: the host of that URL"
        echo "- Scopes: email, name"
        echo
        echo "Then send us the Services ID, Team ID, Key ID and the .p8 private key."
        ;;
    esac
    echo
    echo "Do not email the client secret or private key: share them through your password manager or secure channel."
  } > "${file}"
  chmod 600 "${file}"
  set_metadata "sso_handoff_file" "${file}"
}

# Optional Slack/Teams OAuth for connect. Nothing is set unless the customer passes a state secret: either a file
# (--connect-oauth-state-secret-file, stored in Secrets Manager here) or an entry they created themselves
# (--connect-oauth-use-existing-secret, checked and left untouched). The URLs are optional overrides: without them they are derived
# from the domain (connect_oauth_url). Sets CONNECT_OAUTH_CHANGED when the stored secret changed, so phase platform-services
# restarts connect (a URL change rolls the pods through helm on its own).
remember_connect_oauth_settings() {
  local url key meta prev
  for key in redirect return; do
    if [[ "${key}" == redirect ]]; then url="${CONNECT_OAUTH_REDIRECT_URL}"; else url="${CONNECT_OAUTH_RETURN_URL}"; fi
    [[ -n "${url}" ]] || continue
    if [[ ! "${url}" =~ ^https://[^[:space:],]+$ ]]; then
      echo "ERROR: --connect-oauth-${key}-url must be an https URL without spaces or commas (got '${url}')." >&2
      exit 1
    fi
    meta="connect_oauth_${key}_url"
    prev="$(get_metadata "${meta}")"
    if [[ "${prev}" != "${url}" ]]; then set_metadata "${meta}" "${url}"; CONNECT_OAUTH_CHANGED=true; fi
  done

  if [[ -n "${CONNECT_OAUTH_STATE_SECRET_FILE}" && "${CONNECT_OAUTH_USE_EXISTING_SECRET}" == "true" ]]; then
    echo "ERROR: --connect-oauth-state-secret-file and --connect-oauth-use-existing-secret exclude each other." >&2
    exit 1
  fi
  if [[ -n "${CONNECT_OAUTH_STATE_SECRET_FILE}" || "${CONNECT_OAUTH_USE_EXISTING_SECRET}" == "true" ]]; then
    require_command python3
    local secret sm_id tmp current
    sm_id="${CLUSTER_NAME}/platform/connect-oauth"
    current="$(secret_bundle_value "${sm_id}" CONNECT_OAUTH_STATE_SECRET || true)"
    if [[ "${CONNECT_OAUTH_USE_EXISTING_SECRET}" == "true" ]]; then
      # The customer created the entry: only check it (never write it), so a typo fails here and not as a silent OAuth outage.
      if [[ -z "${current}" ]]; then
        echo "ERROR: Secrets Manager entry ${sm_id} (region ${AWS_REGION}) is missing, unreadable, or has no CONNECT_OAUTH_STATE_SECRET key." >&2
        echo "       Create it as JSON: aws secretsmanager create-secret --region ${AWS_REGION} --name ${sm_id} --secret-string \"{\\\"CONNECT_OAUTH_STATE_SECRET\\\":\\\"\$(openssl rand -hex 32)\\\"}\"" >&2
        exit 1
      fi
      if [[ "${#current}" -lt 32 ]]; then
        echo "ERROR: CONNECT_OAUTH_STATE_SECRET in ${sm_id} must be at least 32 characters." >&2
        exit 1
      fi
      log "connect OAuth: using the existing state secret in Secrets Manager (${sm_id})."
    else
      if [[ ! -r "${CONNECT_OAUTH_STATE_SECRET_FILE}" ]]; then
        echo "ERROR: cannot read --connect-oauth-state-secret-file ${CONNECT_OAUTH_STATE_SECRET_FILE}." >&2
        exit 1
      fi
      secret="$(tr -d '\r\n' < "${CONNECT_OAUTH_STATE_SECRET_FILE}")"
      if [[ "${#secret}" -lt 32 ]]; then
        echo "ERROR: the connect OAuth state secret must be at least 32 characters (generate one with: openssl rand -hex 32)." >&2
        exit 1
      fi
      if [[ "${current}" != "${secret}" ]]; then
        tmp="$(mktemp)"
        chmod 600 "${tmp}"
        SECRET="${secret}" python3 -c 'import json,os; print(json.dumps({"CONNECT_OAUTH_STATE_SECRET": os.environ["SECRET"]}))' > "${tmp}"
        if ! sm_put_secret_file "${sm_id}" "${tmp}"; then
          rm -f "${tmp}"
          echo "ERROR: could not store the connect OAuth state secret in Secrets Manager (${sm_id})." >&2
          exit 1
        fi
        rm -f "${tmp}"
        log "connect OAuth: state secret stored in Secrets Manager (${sm_id})."
      fi
    fi
    # A changed secret (file) or an entry the customer may have rotated (existing) needs connect to re-read platform-secret.
    if [[ "${CONNECT_OAUTH_USE_EXISTING_SECRET}" == "true" || "${current}" != "${secret:-}" ]]; then CONNECT_OAUTH_CHANGED=true; fi
    set_metadata "connect_oauth_state_secret" "true"
  fi

  if [[ "$(get_metadata "connect_oauth_state_secret")" != "true" ]] \
    && [[ -n "$(get_metadata "connect_oauth_redirect_url")" || -n "$(get_metadata "connect_oauth_return_url")" ]]; then
    log "WARN  connect OAuth stays off without a state secret: pass --connect-oauth-state-secret-file or --connect-oauth-use-existing-secret."
  fi
}

# The URL connect uses for OAuth, "redirect" (the public API base the provider sends the browser back to) or "return" (the console
# page the user lands on afterwards). An explicit --connect-oauth-*-url (remembered) wins; otherwise, once a state secret is set,
# it comes from the domain: the gateway host (--gateway-domain, else api.<domain>) and https://straiker.<domain>/settings/connectors.
# Prints nothing when OAuth is off or no domain is known (then connect's OAuth stays off).
connect_oauth_url() { # $1 redirect|return
  local explicit domain gw
  explicit="$(get_metadata "connect_oauth_${1}_url")"
  if [[ -n "${explicit}" ]]; then printf '%s' "${explicit}"; return 0; fi
  [[ "$(get_metadata "connect_oauth_state_secret")" == "true" ]] || return 0
  domain="${CUSTOM_ORIGIN_DOMAIN:-$(get_metadata "custom_domain")}"
  if [[ "${1}" == "return" ]]; then
    [[ -n "${domain}" ]] && printf 'https://straiker.%s/settings/connectors' "${domain}"
    return 0
  fi
  [[ "${GATEWAY_EXPOSURE:-$(get_metadata "gateway_exposure")}" != "none" ]] || return 0
  gw="${GATEWAY_DOMAIN:-$(get_metadata "gateway_domain")}"
  if [[ -z "${gw}" && -n "${domain}" ]]; then gw="api.${domain}"; fi
  [[ -n "${gw}" ]] && printf 'https://%s' "${gw}"
  return 0
}

# End-of-install note for connect's Slack/Teams OAuth: the redirect URIs the customer registers in their own Slack/Teams app.
show_connect_oauth_info() {
  [[ "$(get_metadata "connect_oauth_state_secret")" == "true" ]] || return 0
  [[ " ${PLATFORM_SERVICES:-} " == *" connect "* ]] || return 0
  local redirect return_url
  redirect="$(connect_oauth_url redirect)"
  return_url="$(connect_oauth_url return)"
  log ""
  if [[ -z "${redirect}" ]]; then
    log "connect OAuth: no redirect URL could be derived (no domain known). Pass --connect-oauth-redirect-url <https url> to turn it on."
    return 0
  fi
  log "connect OAuth (Slack/Teams) is on. Register these redirect URIs in your Slack/Teams app:"
  log "  Slack : ${redirect%/}/public/v3/connect/oauth/slack/callback"
  log "  Teams : ${redirect%/}/public/v3/connect/oauth/teams/callback"
  log "  After linking, users return to: ${return_url:-the connect default page}"
  log "  The Slack/Teams client ID and secret are entered in the console (Settings > Connectors)."
}

# Validates and remembers the SES domain, and decides once how its DNS is handled: an existing public Route53 zone of
# this account (the longest zone name the domain falls under), else a zone created for the domain. The choice is
# remembered: a zone created by Terraform must never be reclassified as "existing" (Terraform would destroy it).
remember_ses_settings() {
  if [[ -n "${SES_IDENTITY_ARN}" || -n "${SES_FROM}" || -n "${SES_CONFIGURATION_SET}" ]]; then
    if [[ -n "${SES_DOMAIN}" || -n "$(get_metadata "ses_domain")" ]]; then
      mark_phase_blocked "--ses-identity-arn (the customer's own SES) cannot be combined with --ses-domain (an SES domain created by this installer, now or earlier)."
      return 1
    fi
    if [[ -z "${SES_IDENTITY_ARN}" || -z "${SES_FROM}" ]]; then
      mark_phase_blocked "The customer's own SES needs both --ses-identity-arn <arn> and --ses-from <address>."
      return 1
    fi
    if [[ ! "${SES_IDENTITY_ARN}" =~ ^arn:aws[a-z-]*:ses:[a-z0-9-]+:[0-9]{12}:identity/.+$ ]]; then
      mark_phase_blocked "--ses-identity-arn must look like arn:aws:ses:<region>:<account>:identity/<domain-or-address>."
      return 1
    fi
    if [[ ! "${SES_FROM}" =~ ^[^@[:space:]\<\>]+@[^@[:space:]\<\>]+\.[^@[:space:]\<\>]+$ ]]; then
      mark_phase_blocked "--ses-from must be an email address."
      return 1
    fi
    local ses_id_name="${SES_IDENTITY_ARN##*identity/}"
    if [[ "${SES_FROM}" != *"@${ses_id_name}" && "${SES_FROM}" != "${ses_id_name}" && "${SES_FROM}" != *"@${ses_id_name#*@}" ]]; then
      log "WARN  ${SES_FROM} does not look like it belongs to the SES identity ${ses_id_name}: SES rejects mail from addresses outside the identity."
    fi
    set_metadata "ses_existing_arn" "${SES_IDENTITY_ARN}"
    set_metadata "ses_from" "${SES_FROM}"
    set_metadata "ses_configuration_set" "${SES_CONFIGURATION_SET}"
    return 0
  fi
  if [[ -n "${SES_DOMAIN}" && -n "$(get_metadata "ses_existing_arn")" ]]; then
    mark_phase_blocked "--ses-domain cannot be combined with the customer's own SES identity already set up (${SES_DOMAIN} vs $(get_metadata "ses_existing_arn"))."
    return 1
  fi
  [[ -n "${SES_DOMAIN}" ]] || return 0
  set_metadata "ses_domain" "${SES_DOMAIN}"
  if [[ -n "$(get_metadata "ses_zone_mode")" && -z "${SES_ROUTE53_ZONE_ID}" ]]; then
    return 0
  fi
  local zone_id="${SES_ROUTE53_ZONE_ID}"
  if [[ -z "${zone_id}" ]]; then
    zone_id="$(aws route53 list-hosted-zones --output json | DOMAIN="${SES_DOMAIN}" python3 -c '
import json, os, sys
d = os.environ["DOMAIN"].rstrip(".").lower()
best = None
for z in json.load(sys.stdin)["HostedZones"]:
    if z["Config"].get("PrivateZone"):
        continue
    n = z["Name"].rstrip(".").lower()
    if (d == n or d.endswith("." + n)) and (best is None or len(n) > len(best[0])):
        best = (n, z["Id"].split("/")[-1])
print(best[1] if best else "")')"
  fi
  if [[ -n "${zone_id}" ]]; then
    set_metadata "ses_zone_mode" "existing"
    set_metadata "ses_zone_id" "${zone_id}"
    log "SES DNS records go into the existing Route53 zone ${zone_id}."
  else
    set_metadata "ses_zone_mode" "create"
    set_metadata "ses_zone_id" ""
    log "No public Route53 zone covers ${SES_DOMAIN}: one will be created; delegate its name servers from the parent zone."
  fi
}

# JSON for Terraform's ses_domains from the remembered settings ({} when none).
ses_domains_json() {
  local domain mode zone
  domain="$(get_metadata "ses_domain")"
  if [[ -z "${domain}" ]]; then
    printf '{}'
    return 0
  fi
  mode="$(get_metadata "ses_zone_mode")"
  zone="$(get_metadata "ses_zone_id")"
  DOMAIN="${domain}" MODE="${mode}" ZONE="${zone}" python3 -c '
import json, os
e = os.environ
d = {"domain": e["DOMAIN"]}
if e["MODE"] == "create":
    d["create_route53_zone"] = True
elif e["ZONE"]:
    d["route53_zone_id"] = e["ZONE"]
print(json.dumps({"main": d}))'
}

# JSON for Terraform's ses_existing from the remembered settings ("null" when none).
ses_existing_json() {
  local arn
  arn="$(get_metadata "ses_existing_arn")"
  if [[ -z "${arn}" ]]; then
    printf 'null'
    return 0
  fi
  ARN="${arn}" FROM="$(get_metadata "ses_from")" CS="$(get_metadata "ses_configuration_set")" python3 -c '
import json, os
e = os.environ
d = {"identity_arn": e["ARN"], "from_address": e["FROM"]}
if e["CS"]:
    d["configuration_set"] = e["CS"]
print(json.dumps(d))'
}

# True when SES reports the SES identity verified for sending (the installer-created domain or the customer's own).
# An identity of another account cannot be queried from here: it is assumed usable (the sending authorization is the
# customer's step) and Cognito reports a failure if not.
ses_identity_verified() {
  local domain status arn name acct region caller
  arn="$(get_metadata "ses_existing_arn")"
  if [[ -n "${arn}" ]]; then
    name="${arn##*identity/}"
    region="$(printf '%s' "${arn}" | cut -d: -f4)"
    acct="$(printf '%s' "${arn}" | cut -d: -f5)"
    caller="$(aws sts get-caller-identity --query Account --output text 2>/dev/null || true)"
    if [[ "${acct}" != "${caller}" ]]; then
      return 0
    fi
    status="$(aws sesv2 get-email-identity --email-identity "${name}" --region "${region}" --query VerifiedForSendingStatus --output text 2>/dev/null || true)"
    [[ "${status}" == "True" ]]
    return
  fi
  domain="$(get_metadata "ses_domain")"
  [[ -n "${domain}" ]] || return 1
  status="$(aws sesv2 get-email-identity --email-identity "${domain}" --region "${AWS_REGION}" --query VerifiedForSendingStatus --output text 2>/dev/null || true)"
  [[ "${status}" == "True" ]]
}

# --charts-from-ecr: publish every chart in charts/ to the install's ECR, then pull each back and point CHARTS_ROOT at the pulled copy,
# so what is deployed is exactly what ECR holds. Once per run; any failure falls back to charts/ for that chart (never blocks).
setup_charts_root() {
  [[ "${CHARTS_ROOT_READY}" == true ]] && return 0
  CHARTS_ROOT_READY=true
  [[ "${CLOUD_PROVIDER}" == "gke" ]] && return 0
  if [[ "${CHARTS_FROM_ECR}" == true ]]; then
    set_metadata "charts_from_ecr" "true"
  elif [[ "$(get_metadata "charts_from_ecr")" == "true" ]]; then
    CHARTS_FROM_ECR=true
  else
    return 0
  fi
  local registry
  registry="$(get_metadata "ecr_registry")"
  if [[ -z "${registry}" ]]; then
    # Fresh install: the registry exists only after aws-artifacts. Stay "not ready" so every later phase tries again.
    CHARTS_ROOT_READY=false
    return 0
  fi
  require_command helm
  local base="oci://${registry}/${TF_PREFIX}/charts" work chart name version pushed=0 pulled=0
  if ! aws ecr get-login-password --region "${AWS_REGION}" | helm registry login "${registry}" --username AWS --password-stdin >/dev/null 2>&1; then
    log "WARNING: --charts-from-ecr: could not log in to ${registry}; using charts/."
    return 0
  fi
  work="$(mktemp -d)"
  mkdir -p "${work}/pkg" "${work}/charts"
  for chart in "${REPO_ROOT}"/charts/*/; do
    [[ -f "${chart}Chart.yaml" ]] || continue
    name="$(basename "${chart}")"
    version="$(sed -n 's/^version: *"\{0,1\}\([^"]*\)"\{0,1\} *$/\1/p' "${chart}Chart.yaml" | head -1)"
    if helm package "${chart}" -d "${work}/pkg" >/dev/null 2>&1 \
      && helm push "${work}/pkg/${name}-${version}.tgz" "${base}" >/dev/null 2>&1; then
      pushed=$((pushed + 1))
      if helm pull "${base}/${name}" --version "${version}" --untar --untardir "${work}/charts" >/dev/null 2>&1; then
        pulled=$((pulled + 1))
        continue
      fi
    fi
    log "WARNING: chart '${name}' could not be published to or pulled from ${base}: using charts/${name} directly."
    ln -s "${chart%/}" "${work}/charts/${name}"
  done
  CHARTS_ROOT="${work}/charts"
  log "Charts deployed from ECR (${base}): ${pushed} pushed, ${pulled} pulled."
}

# Chart reference for an installer-owned chart: the in-workspace copy (so local chart changes apply at once,
# as for the artifact/infra/data charts), unless --chart-version pins the published one or the bundle has no charts/.
chart_ref() {
  local name="$1"
  if [[ -z "${CHART_VERSION}" && -d "${CHARTS_ROOT}/${name}" ]]; then
    printf '%s' "${CHARTS_ROOT}/${name}"
  else
    printf '%s' "${HELM_REPO_NAME}/${name}"
  fi
}

# Adds Straiker's published chart repo only when one of the named charts will come from it (--chart-version, or a
# bundle without charts/<name>). Charts from charts/ or from ECR (--charts-from-ecr) need no internet, so an
# air-gapped install never reaches HELM_REPO_URL.
ensure_straiker_chart_repo() {
  local name
  for name in "$@"; do
    if [[ "$(chart_ref "${name}")" == "${HELM_REPO_NAME}/"* ]]; then
      helm repo add --force-update "${HELM_REPO_NAME}" "${HELM_REPO_URL}" >/dev/null
      helm repo update "${HELM_REPO_NAME}" >/dev/null
      return
    fi
  done
}

# ecr_mirror_repo <repo> <tag>: "<registry>/<prefix>/<repo>" when this install's ECR already holds <repo>:<tag> (loaded
# from --release-dir, or copied by the artifacts-sync Job); empty otherwise, and the caller keeps the chart's public image.
# Empty before phase aws-artifacts (no registry yet), so Karpenter on a fresh install still pulls its public image.
ecr_mirror_repo() {
  local repo=$1 tag=$2 registry
  [[ "${CLOUD_PROVIDER}" == "gke" ]] && return 0
  registry="$(get_metadata "ecr_registry")"
  if airgap_on; then
    # No public registry to fall back to: always this install's ECR. An image that is not there fails the pull by name, at once,
    # instead of the chart quietly keeping a public image that waits out the Helm timeout.
    if [[ -z "${registry}" ]]; then echo "ERROR: no ECR registry in the install state (phase aws-artifacts has not run), so ${repo} has no image source." >&2; return 1; fi
    printf '%s' "$(docker_registry_with_prefix "${registry}")/${repo}"
    return 0
  fi
  [[ -n "${registry}" ]] || return 0
  aws ecr describe-images --repository-name "${TF_PREFIX}/${repo}" --image-ids "imageTag=${tag}" --region "${AWS_REGION}" \
    >/dev/null 2>&1 || return 0
  printf '%s' "$(docker_registry_with_prefix "${registry}")/${repo}"
}

# third_party_image_args <chart>: the --set flags that point a third-party chart at its image in this install's ECR, one per
# line (read into an array with a while-read loop; bash 3.2 has no mapfile). Nothing when the image is not there yet.
third_party_image_args() {
  local repo=""
  case "$1" in
    karpenter)
      repo="$(ecr_mirror_repo karpenter/controller "${KARPENTER_IMAGE_TAG}")"
      # The chart pins the upstream digest; the ECR copy is addressed by tag.
      [[ -z "${repo}" ]] || printf '%s\n' --set "controller.image.repository=${repo}" --set-string "controller.image.tag=${KARPENTER_IMAGE_TAG}" --set-string "controller.image.digest="
      ;;
    external-secrets)
      repo="$(ecr_mirror_repo external-secrets/external-secrets "${ESO_IMAGE_TAG}")"
      [[ -z "${repo}" ]] || printf '%s\n' --set "image.repository=${repo}" --set "webhook.image.repository=${repo}" --set "certController.image.repository=${repo}" \
        --set-string "image.tag=${ESO_IMAGE_TAG}" --set-string "webhook.image.tag=${ESO_IMAGE_TAG}" --set-string "certController.image.tag=${ESO_IMAGE_TAG}"
      ;;
    aws-load-balancer-controller)
      repo="$(ecr_mirror_repo eks/aws-load-balancer-controller "${ALB_CONTROLLER_IMAGE_TAG}")"
      [[ -z "${repo}" ]] || printf '%s\n' --set "image.repository=${repo}" --set-string "image.tag=${ALB_CONTROLLER_IMAGE_TAG}"
      ;;
    external-dns)
      repo="$(ecr_mirror_repo external-dns/external-dns "${EXTERNAL_DNS_IMAGE_TAG}")"
      [[ -z "${repo}" ]] || printf '%s\n' --set "image.repository=${repo}" --set-string "image.tag=${EXTERNAL_DNS_IMAGE_TAG}"
      ;;
  esac
  [[ -z "${repo}" ]] || log "${1}: image from this install's ECR (${repo})."
  return 0
}

# Chart reference for a third-party chart (Karpenter, ESO, ALB controller, external-dns). With --release-dir it is the
# .tgz the release carries (<release>/charts/<name>-<version>.tgz): no internet. Otherwise the public repo, added here,
# or an oci:// reference used as is. Usage: chart="$(third_party_chart <name> <version> <repo-name> <repo-url>)" || return
third_party_chart() {
  local name=$1 version=$2 repo_name=$3 repo_url=$4
  local tgz="${RELEASE_DIR:+${RELEASE_DIR}/charts/${name}-${version}.tgz}"
  if [[ -n "${tgz}" && -f "${tgz}" ]]; then
    log "Using ${name} ${version} from the release (${tgz})."
    printf '%s' "${tgz}"
    return 0
  fi
  if airgap_on; then
    echo "ERROR: ${tgz} is not in the release, and an air-gapped install cannot reach ${repo_url}. Pull a complete release (scripts/straiker-release.sh pull)." >&2
    return 1
  fi
  [[ -z "${RELEASE_DIR}" ]] || log "WARNING: ${tgz} is not in the release; using ${repo_url} (needs internet)."
  if [[ "${repo_url}" == oci://* ]]; then
    printf '%s' "${repo_url}"
    return 0
  fi
  helm repo add --force-update "${repo_name}" "${repo_url}" >/dev/null || return 1
  helm repo update "${repo_name}" >/dev/null || return 1
  printf '%s' "${repo_name}/${name}"
}

# K8s Secret <name> (username/password of an Aurora cluster's RDS-managed master login) synced straight from
# the RDS secret with an ExternalSecret, so it follows RDS's automatic password rotation.
ensure_aurora_admin_secret() {
  local name="$1" arn="$2"
  if ! kubectl get clustersecretstore "${ESO_STORE_NAME}" >/dev/null 2>&1; then
    mark_phase_blocked "ClusterSecretStore '${ESO_STORE_NAME}' not found. Run phase 'external-secrets' first."
    return 1
  fi
  # A Secret from before ESO (created by kubectl) has no owner; drop it so ESO creates its own.
  if kubectl get secret "${name}" -n "${INFRA_NAMESPACE}" >/dev/null 2>&1 \
     && [[ -z "$(kubectl get secret "${name}" -n "${INFRA_NAMESPACE}" -o jsonpath='{.metadata.ownerReferences[0].name}' 2>/dev/null)" ]]; then
    kubectl delete secret "${name}" -n "${INFRA_NAMESPACE}" >/dev/null
  fi
  kubectl apply -n "${INFRA_NAMESPACE}" -f - >/dev/null <<EOF
apiVersion: external-secrets.io/v1beta1
kind: ExternalSecret
metadata:
  name: ${name}
spec:
  refreshInterval: 1h
  secretStoreRef: {name: ${ESO_STORE_NAME}, kind: ClusterSecretStore}
  target: {name: ${name}, creationPolicy: Owner}
  data:
    - {secretKey: username, remoteRef: {key: "${arn}", property: username}}
    - {secretKey: password, remoteRef: {key: "${arn}", property: password}}
EOF
  if ! kubectl wait externalsecret/"${name}" -n "${INFRA_NAMESPACE}" --for=condition=Ready --timeout=120s >/dev/null 2>&1; then
    mark_phase_blocked "ExternalSecret ${name} is not Ready. Check: kubectl describe externalsecret ${name} -n ${INFRA_NAMESPACE} (the 'eso' role needs read on the RDS master secret; re-run phase 'aws-data')."
    return 1
  fi
}

# Sync iris's Valkey connection details (Secrets Manager "<cluster>/iris/redis") into the K8s Secret
# "iris-redis" with an ExternalSecret, as SaaS does. Needs phase 'external-secrets'. Marks the phase
# blocked on failure.
ensure_iris_redis_secret() {
  local secret_name="$1"
  if ! kubectl get clustersecretstore "${ESO_STORE_NAME}" >/dev/null 2>&1; then
    mark_phase_blocked "ClusterSecretStore '${ESO_STORE_NAME}' not found. Run phase 'external-secrets' first."
    return 1
  fi
  # A Secret from before ESO (created by kubectl) has no owner; drop it so ESO creates its own.
  if kubectl get secret iris-redis -n "${INFRA_NAMESPACE}" >/dev/null 2>&1 \
     && [[ -z "$(kubectl get secret iris-redis -n "${INFRA_NAMESPACE}" -o jsonpath='{.metadata.ownerReferences[0].name}' 2>/dev/null)" ]]; then
    kubectl delete secret iris-redis -n "${INFRA_NAMESPACE}" >/dev/null
  fi
  kubectl apply -n "${INFRA_NAMESPACE}" -f - >/dev/null <<EOF
apiVersion: external-secrets.io/v1beta1
kind: ExternalSecret
metadata:
  name: iris-redis
spec:
  refreshInterval: 1h
  secretStoreRef: {name: ${ESO_STORE_NAME}, kind: ClusterSecretStore}
  target: {name: iris-redis, creationPolicy: Owner}
  data:
    - {secretKey: REDIS_URL, remoteRef: {key: ${secret_name}, property: url}}
    - {secretKey: REDIS_HOST, remoteRef: {key: ${secret_name}, property: host}}
    - {secretKey: REDIS_PORT, remoteRef: {key: ${secret_name}, property: port}}
    - {secretKey: REDIS_AUTH_TOKEN, remoteRef: {key: ${secret_name}, property: auth_token}}
    - {secretKey: REDIS_TLS_ENABLED, remoteRef: {key: ${secret_name}, property: tls}}
EOF
  if ! kubectl wait externalsecret/iris-redis -n "${INFRA_NAMESPACE}" --for=condition=Ready --timeout=120s >/dev/null 2>&1; then
    mark_phase_blocked "ExternalSecret iris-redis is not Ready (secret '${secret_name}'). Check: kubectl describe externalsecret iris-redis -n ${INFRA_NAMESPACE}"
    return 1
  fi
}

phase_verify_data_layer() {
  if [[ "${DATA_LAYER}" != "true" ]]; then
    log "--data-layer not set — skipping data-layer verification."
    set_phase_status "${CURRENT_PHASE}" "skipped" "--data-layer not set."
    return
  fi
  require_command kubectl
  require_command python3
  ensure_k8s_ready_for_charts || return

  local ecr_registry aurora_host redis_endpoint
  ecr_registry="$(get_metadata "ecr_registry")"
  aurora_host="$(get_metadata "aurora_endpoint")"
  redis_endpoint="$(get_metadata "data_redis_endpoint")"
  if [[ -z "${ecr_registry}" || -z "${aurora_host}" || -z "${redis_endpoint}" ]]; then
    mark_phase_blocked "Missing ecr_registry/aurora_endpoint/data_redis_endpoint in install state. Run phases 'aws-artifacts' and 'aws-data' first."
    return
  fi
  local registry_prefixed
  registry_prefixed="$(docker_registry_with_prefix "${ecr_registry}")"

  # Bash 3.2 (macOS /bin/bash) has no safe empty-array expansion, so count failures instead.
  local fail_count=0
  local result pvc_phase

  log "Verifying data layer..."

  # 1. EFS CSI driver — the models PVC mounts through it; without it pods can't mount.
  # The CSIDriver object alone is not a driver: a cluster can have it with no EFS pods, and then no pod can mount the volume.
  if kubectl get csidriver efs.csi.aws.com >/dev/null 2>&1 \
    && [[ "$(kubectl get daemonset efs-csi-node -n kube-system -o jsonpath='{.status.numberReady}' 2>/dev/null || true)" -ge 1 ]]; then
    log "PASS  EFS CSI driver (efs.csi.aws.com) is installed."
  else
    log "FAIL  EFS CSI driver (efs.csi.aws.com) is not installed. Install the aws-efs-csi-driver EKS addon (with a Pod Identity role for EFS) so the models volume can mount."
    fail_count=$((fail_count + 1))
  fi

  pvc_phase="$(kubectl get pvc models-filestore-pvc -n "${INFRA_NAMESPACE}" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  if [[ "${pvc_phase}" == "Bound" ]]; then
    log "PASS  models-filestore-pvc is Bound."
  else
    log "FAIL  models-filestore-pvc is '${pvc_phase:-missing}', expected Bound."
    fail_count=$((fail_count + 1))
  fi

  # 1b. Metrics API (metrics-server): every HPA needs it to see CPU/memory; without it replicas never change.
  local metrics_ok=false metrics_try
  for metrics_try in 1 2 3 4 5 6; do
    if [[ "$(kubectl get apiservice v1beta1.metrics.k8s.io -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null || true)" == "True" ]] \
      && kubectl top nodes >/dev/null 2>&1; then
      metrics_ok=true
      break
    fi
    sleep 20
  done
  if [[ "${metrics_ok}" == true ]]; then
    log "PASS  Metrics API (metrics-server) answers: HPAs can read CPU and memory."
  else
    log "FAIL  The metrics API (v1beta1.metrics.k8s.io) is not available, so HPAs cannot scale. Re-run phase eks-cluster (it installs the metrics-server EKS add-on) or install metrics-server."
    fail_count=$((fail_count + 1))
  fi

  # 1c. Mirrored third-party images must run on every architecture of the cluster's nodes (Graviton and x86 side by side): a tag that is a
  # single-arch image, or an index without a node's architecture, starts on one node and dies with "exec format error" on another.
  local node_archs mi_repo mi_tag mi_manifest mi_info mi_missing mi_digest mi_url mi_arch mi_bad=0
  node_archs="$(kubectl get nodes -o jsonpath='{.items[*].status.nodeInfo.architecture}' 2>/dev/null | tr ' ' '\n' | sort -u | paste -sd, - || true)"
  if [[ -n "${node_archs}" ]]; then
    while read -r mi_repo mi_tag; do
      [[ -z "${mi_repo}" || "${mi_repo}" == straiker/* ]] && continue
      mi_manifest="$(aws ecr batch-get-image --region "${AWS_REGION}" --repository-name "${TF_PREFIX}/${mi_repo}" \
        --image-ids "imageTag=${mi_tag}" --query 'images[0].imageManifest' --output text 2>/dev/null || true)"
      # "index:<archs the nodes need but the index lacks>" or "single:<config digest>"
      mi_info="$(printf '%s' "${mi_manifest}" | NODE_ARCHS="${node_archs}" python3 -c '
import json, os, sys
try:
    m = json.loads(sys.stdin.read())
except Exception:
    sys.exit(0)
if "manifests" in m:
    have = {x["platform"]["architecture"] for x in m["manifests"] if x.get("platform")}
    print("index:" + ",".join(sorted(set(os.environ["NODE_ARCHS"].split(",")) - have)))
elif "config" in m:
    print("single:" + m["config"]["digest"])
' 2>/dev/null || true)"
      mi_missing=""
      case "${mi_info}" in
        index:*) mi_missing="${mi_info#index:}" ;;
        single:*)
          # A single image says its architecture in its config blob.
          mi_digest="${mi_info#single:}"
          mi_url="$(aws ecr get-download-url-for-layer --region "${AWS_REGION}" --repository-name "${TF_PREFIX}/${mi_repo}" \
            --layer-digest "${mi_digest}" --query downloadUrl --output text 2>/dev/null || true)"
          mi_arch=""
          [[ -n "${mi_url}" && "${mi_url}" != "None" ]] && mi_arch="$(curl -fsS --max-time 60 "${mi_url}" 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("architecture",""))' 2>/dev/null || true)"
          if [[ "${mi_arch}" == "unknown" ]]; then
            # An attestation/artifact manifest rather than a runnable image: say so, but do not fail verification over an image that may
            # not be deployed.
            log "WARN  Image ${mi_repo}:${mi_tag} in your ECR is not a runnable image (its config says architecture 'unknown'). Fine while no chart runs it; re-copy it from a multi-arch upstream if one does."
          elif [[ -n "${mi_arch}" ]]; then
            # every node architecture except the one this image is built for
            mi_missing="$(printf '%s' "${node_archs}" | tr ',' '\n' | grep -vx "${mi_arch}" | paste -sd, - || true)"
          fi
          ;;
      esac
      if [[ -n "${mi_missing}" ]]; then
        log "FAIL  Image ${mi_repo}:${mi_tag} has no ${mi_missing} build but the cluster has ${mi_missing} nodes: its pods crash there with 'exec format error'. Re-copy it as a multi-arch index (crane copy <upstream> <mirror source>), then re-run phase artifacts-sync."
        fail_count=$((fail_count + 1))
        mi_bad=$((mi_bad + 1))
      fi
    done < <(awk '/^[[:space:]]*tag:/ { t = $2; gsub(/"/, "", t) } /^[[:space:]]*destRepository:/ { print $2, t }' "${CHARTS_ROOT}/straiker-artifact/values.yaml" 2>/dev/null)
    [[ "${mi_bad}" -eq 0 ]] && log "PASS  Mirrored third-party images run on every node architecture (${node_archs})."
  fi

  # 2. ElastiCache accepts TLS (rediss://). Serverless caches are TLS-only.
  kubectl delete pod verify-redis -n "${INFRA_NAMESPACE}" --ignore-not-found >/dev/null 2>&1 || true
  result="$(probe_run verify-redis -n "${INFRA_NAMESPACE}" --image="${registry_prefixed}/valkey/valkey:8-alpine" \
    --restart=Never --rm -i --quiet --pod-running-timeout=5m -- valkey-cli --tls -h "${redis_endpoint}" -p 6379 PING </dev/null 2>&1 || true)"
  if printf '%s\n' "${result}" | grep -q 'PONG'; then
    log "PASS  ElastiCache (${redis_endpoint}) answers PING over TLS."
  else
    log "FAIL  ElastiCache did not answer PING over TLS (${redis_endpoint}): ${result}"
    fail_count=$((fail_count + 1))
  fi

  # 2b. iris's node-based Valkey: TLS + AUTH (token from the K8s Secret via env, never on the command line).
  local iris_redis_host
  iris_redis_host="$(get_metadata "iris_redis_endpoint")"
  if [[ -n "${iris_redis_host}" ]]; then
    ensure_iris_redis_secret "$(get_metadata "iris_redis_secret_name")" || return
    kubectl delete pod verify-iris-redis -n "${INFRA_NAMESPACE}" --ignore-not-found >/dev/null 2>&1 || true
    result="$(probe_run verify-iris-redis -n "${INFRA_NAMESPACE}" --image="${registry_prefixed}/valkey/valkey:8-alpine" \
      --restart=Never --rm -i --quiet \
      --overrides='{"spec":{"containers":[{"name":"verify-iris-redis","image":"'"${registry_prefixed}"'/valkey/valkey:8-alpine","command":["valkey-cli","--tls","-h","'"${iris_redis_host}"'","-p","6379","PING"],"env":[{"name":"REDISCLI_AUTH","valueFrom":{"secretKeyRef":{"name":"iris-redis","key":"REDIS_AUTH_TOKEN"}}}],"stdin":true}]}}' \
      </dev/null 2>&1 || true)"
    if printf '%s\n' "${result}" | grep -q 'PONG'; then
      log "PASS  iris Valkey (${iris_redis_host}) answers PING over TLS with AUTH."
    else
      log "FAIL  iris Valkey did not answer PING over TLS with AUTH (${iris_redis_host}); needs the iris-redis Secret (phase 'straiker-ascend'): ${result}"
      fail_count=$((fail_count + 1))
    fi
  fi

  # 2b'. Managed OpenSearch answers _cluster/health (green/yellow) with the master login from the K8s Secret.
  local os_host
  os_host="$(get_metadata "opensearch_endpoint")"
  if [[ -n "${os_host}" ]]; then
    ensure_opensearch_credentials_secret "$(get_metadata "opensearch_secret_name")" || return
    local os_try
    # This check runs minutes after the domain's last change and right after other workloads started: the probe pod can be slow to
    # start (image pull, node scale-up) and a single-node domain can answer late. Retry before calling it a failure.
    for os_try in 1 2 3 4; do
    kubectl delete pod verify-opensearch -n "${INFRA_NAMESPACE}" --ignore-not-found >/dev/null 2>&1 || true
    result="$(probe_run verify-opensearch -n "${INFRA_NAMESPACE}" --image="${registry_prefixed}/library/postgres:16-alpine" \
      --restart=Never --rm -i --quiet \
      --overrides='{"spec":{"containers":[{"name":"verify-opensearch","image":"'"${registry_prefixed}"'/library/postgres:16-alpine","command":["sh","-c","wget -qO- -T 20 --header \"Authorization: Basic $(printf %s:%s \"$OS_USER\" \"$OS_PASS\" | base64 | tr -d \"\\n\")\" https://'"${os_host}"'/_cluster/health"],"env":[{"name":"OS_USER","valueFrom":{"secretKeyRef":{"name":"opensearch-credentials","key":"username"}}},{"name":"OS_PASS","valueFrom":{"secretKeyRef":{"name":"opensearch-credentials","key":"password"}}}],"stdin":true}]}}' \
      </dev/null 2>&1 || true)"
      printf '%s' "${result}" | grep -qE '"status":"(green|yellow)"' && break
      [[ ${os_try} -lt 4 ]] && sleep 20
    done
    if printf '%s' "${result}" | grep -qE '"status":"(green|yellow)"'; then
      log "PASS  OpenSearch (${os_host}) cluster health is green/yellow with the master login."
    else
      log "FAIL  OpenSearch (${os_host}) did not report green/yellow health: ${result}"
      fail_count=$((fail_count + 1))
    fi
  fi

  # 2b''. Cognito's OIDC discovery document is reachable from the cluster and names the expected issuer.
  local cg_issuer
  cg_issuer="$(get_metadata "cognito_issuer")"
  if [[ -n "${cg_issuer}" ]]; then
    kubectl delete pod verify-cognito -n "${INFRA_NAMESPACE}" --ignore-not-found >/dev/null 2>&1 || true
    result="$(probe_run verify-cognito -n "${INFRA_NAMESPACE}" --image="${registry_prefixed}/library/postgres:16-alpine" \
      --restart=Never --rm -i --quiet \
      --overrides='{"spec":{"containers":[{"name":"verify-cognito","image":"'"${registry_prefixed}"'/library/postgres:16-alpine","command":["wget","-qO-","-T","20","'"${cg_issuer}"'/.well-known/openid-configuration"],"stdin":true}]}}' \
      </dev/null 2>&1 || true)"
    if printf '%s' "${result}" | grep -q "\"issuer\":\"${cg_issuer}\""; then
      log "PASS  Cognito OIDC discovery answers with issuer ${cg_issuer}."
    else
      log "FAIL  Cognito OIDC discovery did not return issuer ${cg_issuer}: ${result}"
      fail_count=$((fail_count + 1))
    fi
  fi

  # 2e. The frontend really logs in through Cognito: its OIDC issuer is Cognito's and it has no Dex endpoint override.
  if [[ -n "${cg_issuer}" ]] && kubectl get deploy straiker-frontend -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then
    local fe_issuer fe_authz
    fe_issuer="$(kubectl get deploy straiker-frontend -n "${INFRA_NAMESPACE}" -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="OIDC_ISSUER")].value}' 2>/dev/null || true)"
    fe_authz="$(kubectl get deploy straiker-frontend -n "${INFRA_NAMESPACE}" -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="OIDC_AUTHORIZATION_ENDPOINT")].value}' 2>/dev/null || true)"
    if [[ "${fe_issuer}" == "${cg_issuer}" && -z "${fe_authz}" ]]; then
      log "PASS  Frontend OIDC issuer is Cognito and uses its discovery document."
    else
      log "FAIL  Frontend OIDC is not Cognito-only (issuer '${fe_issuer}', authorization endpoint override '${fe_authz}'); re-run phase 'straiker-core' (--rerun-phase)."
      fail_count=$((fail_count + 1))
    fi
  fi

  # 2f. SES sending domain: verification and DKIM, plus the sandbox state (warnings only: DNS delegation and AWS's
  # production-access approval are outside the install).
  local ses_dom ses_info
  ses_dom="$(get_metadata "ses_domain")"
  if [[ -n "${ses_dom}" ]]; then
    ses_info="$(aws sesv2 get-email-identity --email-identity "${ses_dom}" --region "${AWS_REGION}" --query '[VerifiedForSendingStatus,DkimAttributes.Status]' --output text 2>/dev/null || true)"
    if [[ "${ses_info}" == "True"$'\t'"SUCCESS" ]]; then
      log "PASS  SES domain ${ses_dom} is verified (DKIM SUCCESS)."
    else
      log "WARN  SES domain ${ses_dom} is not verified yet (status: ${ses_info:-unknown}); check its DNS records / delegation."
    fi
    if [[ "$(aws sesv2 get-account --region "${AWS_REGION}" --query ProductionAccessEnabled --output text 2>/dev/null || true)" != "True" ]]; then
      log "WARN  SES is still in the sandbox in ${AWS_REGION}: mail only reaches verified addresses until AWS grants production access."
    fi
  fi

  # 2f'. The customer's own SES identity (same account: verified?; another account: cannot be queried from here).
  local ses_arn ses_acct ses_reg ses_name ses_caller
  ses_arn="$(get_metadata "ses_existing_arn")"
  if [[ -n "${ses_arn}" ]]; then
    ses_name="${ses_arn##*identity/}"
    ses_reg="$(printf '%s' "${ses_arn}" | cut -d: -f4)"
    ses_acct="$(printf '%s' "${ses_arn}" | cut -d: -f5)"
    ses_caller="$(aws sts get-caller-identity --query Account --output text 2>/dev/null || true)"
    if [[ "${ses_acct}" == "${ses_caller}" ]]; then
      ses_info="$(aws sesv2 get-email-identity --email-identity "${ses_name}" --region "${ses_reg}" --query 'VerifiedForSendingStatus' --output text 2>/dev/null || true)"
      if [[ "${ses_info}" == "True" ]]; then
        log "PASS  Customer SES identity ${ses_name} is verified for sending."
      else
        log "FAIL  Customer SES identity ${ses_name} is not verified for sending (status: ${ses_info:-unknown}); Cognito cannot mail through it."
        fail_count=$((fail_count + 1))
      fi
      if [[ "$(aws sesv2 get-account --region "${ses_reg}" --query ProductionAccessEnabled --output text 2>/dev/null || true)" != "True" ]]; then
        log "WARN  SES is in the sandbox in ${ses_reg}: mail only reaches verified addresses until production access is granted."
      fi
    else
      log "WARN  Customer SES identity is in account ${ses_acct}: cannot be checked from here; confirm its sending authorization allows this account (Cognito, connect) and that it is out of the sandbox."
    fi
  fi

  # 2g. SSO: the provider is in the pool, the sign-in really redirects to it (no password needed), and a SAML
  # certificate is not about to expire.
  local sso_n sso_t
  sso_n="$(get_metadata "sso_name")"
  sso_t="$(get_metadata "sso_type")"
  if [[ -n "${sso_n}" && -n "$(get_metadata "cognito_pool_id")" ]]; then
    if aws cognito-idp describe-identity-provider --user-pool-id "$(get_metadata "cognito_pool_id")" --provider-name "${sso_n}" --region "${AWS_REGION}" >/dev/null 2>&1; then
      log "PASS  SSO provider ${sso_n} (${sso_t}) exists in the Cognito pool."
      local cg_dom cb enc_cb hdrs loc_host
      cg_dom="$(get_metadata "cognito_oidc_redirect_uri")"
      cg_dom="${cg_dom%/oauth2/idpresponse}"
      cb="$(app_origin)/login/oidc/callback"
      enc_cb="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "${cb}")"
      hdrs="$(curl -s -o /dev/null -D - --max-time 20 "${cg_dom}/oauth2/authorize?client_id=$(get_metadata "cognito_client_id")&response_type=code&scope=openid+email&redirect_uri=${enc_cb}&identity_provider=${sso_n}" 2>/dev/null || true)"
      loc_host="$(printf '%s' "${hdrs}" | tr -d '\r' | awk 'tolower($1)=="location:" {print $2}' | sed -E 's#^https?://([^/]+).*#\1#' | head -1)"
      if printf '%s' "${hdrs}" | head -1 | grep -q ' 302' && [[ -n "${loc_host}" && "${cg_dom}" != *"${loc_host}"* ]]; then
        log "PASS  SSO sign-in redirects to the provider (${loc_host})."
      else
        log "FAIL  SSO sign-in does not redirect to the provider (response: $(printf '%s' "${hdrs}" | head -1 | tr -d '\r'), location host: ${loc_host:-none}); check the provider settings and the app client."
        fail_count=$((fail_count + 1))
      fi
    else
      log "FAIL  SSO provider ${sso_n} is not in the Cognito pool; re-run phase 'aws-data'."
      fail_count=$((fail_count + 1))
    fi
    local cert_end
    cert_end="$(get_metadata "sso_cert_not_after")"
    if [[ "${sso_t}" == "SAML" && -n "${cert_end}" ]]; then
      local cert_days
      cert_days="$(python3 -c 'import datetime, sys; print((datetime.date.fromisoformat(sys.argv[1]) - datetime.date.today()).days)' "${cert_end}" 2>/dev/null || echo 999)"
      if [[ "${cert_days}" -lt 0 ]]; then
        log "FAIL  The SAML signing certificate expired on ${cert_end}: SSO logins fail until the customer's new metadata is applied (phase aws-data)."
        fail_count=$((fail_count + 1))
      elif [[ "${cert_days}" -lt 60 ]]; then
        log "WARN  The SAML signing certificate expires in ${cert_days} days (${cert_end}); get the new metadata and re-run phase aws-data."
      else
        log "PASS  SAML signing certificate valid for ${cert_days} more days."
      fi
    fi
  fi

  # 2h. The Terraform state holds the Cognito client secrets and any SSO secret: its bucket must be private,
  # encrypted and versioned.
  if [[ -n "$(get_metadata "cognito_pool_id")" ]]; then
    local sb sb_enc sb_pab sb_ver
    sb="$(resolve_bucket_name 2>/dev/null || true)"
    if [[ -n "${sb}" ]]; then
      sb_enc="$(aws s3api get-bucket-encryption --bucket "${sb}" --query 'ServerSideEncryptionConfiguration.Rules[0].ApplyServerSideEncryptionByDefault.SSEAlgorithm' --output text 2>/dev/null || true)"
      sb_pab="$(aws s3api get-public-access-block --bucket "${sb}" --query 'PublicAccessBlockConfiguration.[BlockPublicAcls,IgnorePublicAcls,BlockPublicPolicy,RestrictPublicBuckets]' --output text 2>/dev/null || true)"
      sb_ver="$(aws s3api get-bucket-versioning --bucket "${sb}" --query Status --output text 2>/dev/null || true)"
      if [[ "${sb_pab}" == "True"$'\t'"True"$'\t'"True"$'\t'"True" && -n "${sb_enc}" && "${sb_enc}" != "None" ]]; then
        log "PASS  Terraform state bucket ${sb} is private and encrypted (${sb_enc})."
      else
        log "FAIL  Terraform state bucket ${sb} must block public access and be encrypted (public access block: ${sb_pab:-unknown}; encryption: ${sb_enc:-none})."
        fail_count=$((fail_count + 1))
      fi
      if [[ "${sb_ver}" != "Enabled" ]]; then
        log "WARN  Terraform state bucket ${sb} is not versioned; enable versioning so a bad apply can be rolled back."
      fi
    fi
  fi

  # 2c. Ascend really uses the iris cache secret (not a default in-cluster Redis), once Ascend is installed.
  if [[ -n "${iris_redis_host}" ]] && kubectl get deploy straiker-ascend-control-plane -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then
    local ascend_redis_secret
    ascend_redis_secret="$(kubectl get deploy straiker-ascend-control-plane -n "${INFRA_NAMESPACE}" \
      -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="SYS__REDIS_URL")].valueFrom.secretKeyRef.name}' 2>/dev/null || true)"
    if [[ "${ascend_redis_secret}" == "iris-redis" ]]; then
      log "PASS  Ascend reads SYS__REDIS_URL from the iris-redis Secret."
    else
      log "FAIL  Ascend's SYS__REDIS_URL does not come from the iris-redis Secret; re-run phase 'straiker-ascend' (--rerun-phase)."
      fail_count=$((fail_count + 1))
    fi
  fi

  # 2d. Every ExternalSecret is synced.
  local es_bad
  es_bad="$(kubectl get externalsecret -A --no-headers 2>/dev/null | awk '$NF != "True" {print $1"/"$2}' | tr '\n' ' ')"
  if [[ -z "${es_bad}" ]]; then
    log "PASS  All ExternalSecrets are Ready."
  else
    log "FAIL  ExternalSecrets not Ready: ${es_bad}"
    fail_count=$((fail_count + 1))
  fi

  # 3. Every Aurora cluster accepts sslmode=require with its own application role (same DSNs the
  #    app charts use): "platform" as the frontend role, "ascend" (when present) as iris.
  local pg_overrides pg_check pg_label pg_host pg_role pg_port
  local ascend_pg_host
  pg_port="$(get_metadata "aurora_port")"
  ascend_pg_host="$(get_metadata "aurora_ascend_endpoint")"
  for pg_check in "platform|${aurora_host}|frontend" ${ascend_pg_host:+"ascend|${ascend_pg_host}|iris"}; do
    IFS='|' read -r pg_label pg_host pg_role <<<"${pg_check}"
    # --overrides replaces the whole containers array (JSON merge patch), so the command
    # must be inside it: trailing `-- psql ...` args would be dropped and the postgres
    # image would start its server instead.
    pg_overrides='{"spec":{"containers":[{"name":"verify-psql","image":"'"${registry_prefixed}"'/library/postgres:16-alpine","stdin":true,"command":["psql","host='"${pg_host}"' port='"${pg_port:-5432}"' dbname='"${pg_role}"' user='"${pg_role}"' sslmode=require","-tAc","select ssl from pg_stat_ssl where pid = pg_backend_pid();"],"env":[{"name":"PGPASSWORD","valueFrom":{"secretKeyRef":{"name":"straiker-db-dsn","key":"PASSWORD_'"${pg_role}"'"}}}]}]}}'
    kubectl delete pod verify-psql -n "${INFRA_NAMESPACE}" --ignore-not-found >/dev/null 2>&1 || true
    result="$(probe_run verify-psql -n "${INFRA_NAMESPACE}" --image="${registry_prefixed}/library/postgres:16-alpine" \
      --restart=Never --rm -i --quiet --pod-running-timeout=5m --overrides="${pg_overrides}" </dev/null 2>&1 || true)"
    if printf '%s\n' "${result}" | grep -qx 't'; then
      log "PASS  Aurora '${pg_label}' accepts sslmode=require (${pg_role} role, pg_stat_ssl.ssl = t)."
    else
      log "FAIL  Aurora '${pg_label}' sslmode=require check failed: ${result}"
      fail_count=$((fail_count + 1))
    fi
  done

  # 3a. HA: nodes in every zone, and each service's replicas in more than one zone.
  if ha_enabled; then
    local want_zones have_zones svc_az
    want_zones="$(get_metadata "availability_zones" | tr ',' '\n' | sed '/^$/d' | sort -u | wc -l | tr -d ' ')"
    # Your own VPC: no zone list is recorded (the installer did not choose them), so count the zones of the private subnets.
    if [[ "${want_zones}" -eq 0 && -n "$(get_metadata "private_subnet_ids")" ]]; then
      want_zones="$(aws ec2 describe-subnets --region "${AWS_REGION}" --subnet-ids $(get_metadata "private_subnet_ids" | tr ',' ' ') \
        --query 'Subnets[].AvailabilityZone' --output text 2>/dev/null | tr -s '[:space:]' '\n' | sed '/^$/d' | sort -u | wc -l | tr -d ' ')"
      # The cluster spreads over 2 zones under ha (3 under max), even when your VPC has subnets in more.
      local zone_cap=2
      [[ "${PROVISION_STRATEGY}" == "max" ]] && zone_cap=3
      (( want_zones > zone_cap )) && want_zones=${zone_cap}
    fi
    have_zones="$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.labels.topology\.kubernetes\.io/zone}{"\n"}{end}' 2>/dev/null | sed '/^$/d' | sort -u | wc -l | tr -d ' ')"
    if [[ "${want_zones:-0}" -eq 0 ]]; then
      log "WARN  HA: the cluster's zones are not known to the installer (your own cluster); nodes run in ${have_zones:-0} zone(s)."
    elif [[ "${have_zones}" -ge "${want_zones}" ]]; then
      log "PASS  HA: nodes run in ${have_zones}/${want_zones} zones."
    else
      log "FAIL  HA: nodes run in ${have_zones:-0} of ${want_zones} zones: an Availability Zone has no node (capacity or subnet problem)."
      fail_count=$((fail_count + 1))
    fi
    svc_az="$(kubectl get pods -n "${INFRA_NAMESPACE}" -o json 2>/dev/null | python3 -c '
import json, sys
pods = json.load(sys.stdin)["items"]
nodes = json.loads(sys.argv[1])
z = {n["metadata"]["name"]: n["metadata"]["labels"].get("topology.kubernetes.io/zone", "") for n in nodes}
by = {}
for p in pods:
    if p["status"].get("phase") != "Running":
        continue
    lab = p["metadata"].get("labels", {})
    app = lab.get("app.straiker.io/app") or lab.get("app")
    if not app:
        continue
    # A service can have several components (agent-scanner: scheduler and worker), each its own Deployment: judge each on its own.
    if lab.get("app.straiker.io/component"):
        app += "/" + lab["app.straiker.io/component"]
    by.setdefault(app, []).append(z.get(p["spec"].get("nodeName", ""), ""))
for app, zs in sorted(by.items()):
    if len(zs) >= 2 and len(set(zs)) < 2:
        print(app)
' "$(kubectl get nodes -o json 2>/dev/null | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["items"]))')" 2>/dev/null || true)"
    if [[ -z "${svc_az}" ]]; then
      log "PASS  HA: every service with 2+ replicas runs them in more than one zone."
    else
      log "FAIL  HA: replicas share one zone for: $(printf '%s' "${svc_az}" | tr '\n' ' ')."
      fail_count=$((fail_count + 1))
    fi
  fi

  # 3b. ClickHouse as replicas + Keeper: every replica and Keeper member ready, no read-only replica.
  if [[ "$(clickhouse_replicated)" == "true" ]]; then
    local ch_spec ch_ready kp_spec kp_ready ch_ro
    ch_spec="$(kubectl get statefulset clickhouse -n "${INFRA_NAMESPACE}" -o jsonpath='{.spec.replicas}' 2>/dev/null || true)"
    ch_ready="$(kubectl get statefulset clickhouse -n "${INFRA_NAMESPACE}" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
    kp_spec="$(kubectl get statefulset clickhouse-keeper -n "${INFRA_NAMESPACE}" -o jsonpath='{.spec.replicas}' 2>/dev/null || true)"
    kp_ready="$(kubectl get statefulset clickhouse-keeper -n "${INFRA_NAMESPACE}" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
    # A replica is read-only until its Keeper session is up and its tables are attached: normal for a minute or two after the grid
    # migrations created the Replicated tables or after a restart. Give it up to 3 minutes before reporting a failure.
    local ch_try
    for ch_try in 1 2 3 4 5 6 7 8 9 10 11 12; do
      ch_ro="$(kubectl exec -n "${INFRA_NAMESPACE}" clickhouse-0 -c clickhouse -- sh -c 'clickhouse-client --user admin --password "$CH_PW_ADMIN" -q "SELECT countIf(is_readonly) FROM system.replicas"' 2>/dev/null || echo unknown)"
      ch_ready="$(kubectl get statefulset clickhouse -n "${INFRA_NAMESPACE}" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
      kp_ready="$(kubectl get statefulset clickhouse-keeper -n "${INFRA_NAMESPACE}" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
      [[ "${ch_ro}" == "0" && "${ch_ready:-0}" == "${ch_spec}" && "${kp_ready:-0}" == "${kp_spec}" ]] && break
      [[ ${ch_try} -lt 12 ]] && sleep 15
    done
    if [[ -n "${ch_spec}" && "${ch_ready:-0}" == "${ch_spec}" && -n "${kp_spec}" && "${kp_ready:-0}" == "${kp_spec}" && "${ch_ro}" == "0" ]]; then
      log "PASS  ClickHouse replicated: ${ch_ready}/${ch_spec} servers, ${kp_ready}/${kp_spec} Keeper members, 0 read-only replicas."
    else
      log "FAIL  ClickHouse replication: servers ${ch_ready:-0}/${ch_spec:-?}, Keeper ${kp_ready:-0}/${kp_spec:-?}, read-only replicas: ${ch_ro}."
      fail_count=$((fail_count + 1))
    fi
  fi

  # 4. No failed Jobs (data bootstrap, grid/registry migrations, ch-sync init, topics).
  local failed_jobs
  # A failed run of a CronJob (e.g. ch-sync while ClickHouse restarted) does not count once a later run of the
  # same CronJob has succeeded.
  failed_jobs="$(kubectl get jobs -n "${INFRA_NAMESPACE}" -o json 2>/dev/null | python3 -c '
import json, sys
items = json.load(sys.stdin).get("items", [])
def owner(j):
    for o in j["metadata"].get("ownerReferences", []):
        if o.get("kind") == "CronJob":
            return o["name"]
    return None
latest_ok = {}
for j in items:
    o = owner(j)
    if o and j.get("status", {}).get("succeeded", 0):
        t = j["metadata"]["creationTimestamp"]
        latest_ok[o] = max(latest_ok.get(o, ""), t)
for j in items:
    s = j.get("status", {})
    if s.get("failed", 0) and not s.get("succeeded", 0):
        o = owner(j)
        if o and latest_ok.get(o, "") > j["metadata"]["creationTimestamp"]:
            continue
        print(j["metadata"]["name"])
' || true)"
  if [[ -z "${failed_jobs}" ]]; then
    log "PASS  No failed Jobs in '${INFRA_NAMESPACE}'."
  else
    log "FAIL  Failed Jobs in '${INFRA_NAMESPACE}': $(printf '%s' "${failed_jobs}" | tr '\n' ' ')— see kubectl -n ${INFRA_NAMESPACE} logs job/<name>."
    fail_count=$((fail_count + 1))
  fi

  if [[ "${fail_count}" -gt 0 ]]; then
    mark_phase_blocked "${fail_count} data-layer check(s) failed — see the FAIL lines above. Fix, then re-run: --phase verify-data-layer --rerun-phase."
    return
  fi
  log "All data-layer checks passed."
}

# The tag the artifact chart mirrors for <repo> (from charts/straiker-artifact/values.yaml): one source of truth, so a chart can never
# ask for a tag the mirror does not carry.
mirrored_image_tag() {
  awk -v repo="$1" '$0 ~ "source:.*(onprem-base|public[.]ecr[.]aws)/" repo "$" { found = 1; next } found && $1 == "tag:" { gsub(/"/, "", $2); print $2; exit }' \
    "${CHARTS_ROOT}/straiker-artifact/values.yaml"
}

# The gateway client of the pathfinder suite (pathfinder, ingest-api, agent-scanner, bridge): in SaaS one shared S2S client for all of
# them (ACTIVE_S2S_COGNITO_CLIENT_ID / _SECRET), here the Cognito app client "api" that --saas-auth creates (id and secret in Secrets
# Manager <cluster>/cognito/s2s/api). Sets S2S_CLIENT_ID / S2S_CLIENT_SECRET (empty, with a warning, without --saas-auth: the services
# start but their calls to the gateway are refused).
load_s2s_gateway_client() {
  S2S_CLIENT_ID=""
  S2S_CLIENT_SECRET=""
  if saas_auth_on; then
    S2S_CLIENT_ID="$(secret_bundle_value "${CLUSTER_NAME}/cognito/s2s/api" client_id)"
    S2S_CLIENT_SECRET="$(secret_bundle_value "${CLUSTER_NAME}/cognito/s2s/api" client_secret)"
  elif identity_keycloak; then
    # The gateway signs its own client-credentials tokens (oauth.mode inmemory; any requested scope): its first client
    # (Secret api-gateway-oauth, created by install_api_gateway) serves the suite, so no Cognito is needed.
    S2S_CLIENT_ID="$(kubectl get secret api-gateway-oauth -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.client-id}' 2>/dev/null | base64 -d 2>/dev/null || true)"
    S2S_CLIENT_SECRET="$(kubectl get secret api-gateway-oauth -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.client-secret}' 2>/dev/null | base64 -d 2>/dev/null || true)"
  fi
  if [[ -z "${S2S_CLIENT_ID}" || -z "${S2S_CLIENT_SECRET}" ]]; then
    log "WARNING: no gateway client for the pathfinder suite (needs --saas-auth: ${CLUSTER_NAME}/cognito/s2s/api, or --identity keycloak with the api-gateway installed); its calls to the gateway will be refused."
  fi
}

# Installs the vendored platform service charts (opt-in via --data-layer). Images come
# from the customer's ECR mirror; DSNs/brokers/keys from platform-secret (straiker-data).
# pathfinder's credentials, from the platform secrets (the chart's own Secret is skipped, see scripts/sync-pathfinder-chart.sh):
# the internal API key it calls the console with, and the registry S2S key. Values for the model-provider keys and the S2S
# client are empty on-prem (pathfinder falls back to the default detection mode and Bedrock).
ensure_pathfinder_inputs() {
  local internal_key registry_key
  internal_key="$(kubectl get secret "${SHARED_SECRETS_NAME}" -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.INTERNAL_API_KEY}' 2>/dev/null | base64 -d 2>/dev/null || true)"
  registry_key="$(kubectl get secret platform-secret -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.PLATFORM_INTERNAL_S2S_API_KEY}' 2>/dev/null | base64 -d 2>/dev/null || true)"
  if [[ -z "${internal_key}" || -z "${registry_key}" ]]; then
    mark_phase_blocked "INTERNAL_API_KEY (${SHARED_SECRETS_NAME}) or PLATFORM_INTERNAL_S2S_API_KEY (platform-secret) is missing. Run phases 'shared-secrets' and 'data-bootstrap' first."
    return 1
  fi
  if [[ -z "$(get_metadata "pathfinder_queue_urls_pathfinder")" ]]; then
    mark_phase_blocked "No pathfinder queue in install state. Run phase 'aws-data' with --pathfinder first."
    return 1
  fi
  load_s2s_gateway_client
  kubectl create secret generic pathfinder-secrets-onprem -n "${INFRA_NAMESPACE}" \
    --from-literal=S6R_INTERNALAPI_APIKEY="${internal_key}" \
    --from-literal=S6R_REGISTRY_S2STOKEN="${registry_key}" \
    --from-literal=S6R_OPENAI_APIKEY="" --from-literal=S6R_ANTHROPIC_APIKEY="" \
    --from-literal=S6R_S2S_CLIENTID="${S2S_CLIENT_ID}" --from-literal=S6R_S2S_CLIENTSECRET="${S2S_CLIENT_SECRET}" \
    --from-literal=S6R_FTM_APIKEY="" --from-literal=S6R_POSTHOG_APIKEY="" --from-literal=S6R_POSTHOG_PERSONALAPIKEY="" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
}

# surveyor (prism, job-watcher, scanner jobs): its chart's values are top-level (prism.*, jobWatcher.*, config.*), so it has its own
# install instead of the generic platform-service loop. Postgres: the data tier's "prism" database, as Secret prism-postgres-dsn.
install_surveyor() {
  local ecr_registry=$1 chart="${CHARTS_ROOT}/platform-surveyor" tag reg blob cache dsn bf_ns
  [[ -d "${chart}" ]] || { mark_phase_blocked "No ${chart}."; return 1; }
  tag="$(sed -n 's/^appVersion: *"\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "${chart}/Chart.yaml")"
  if [[ "${tag}" == "unreleased" ]]; then
    mark_phase_blocked "The surveyor chart is vendored without released images (appVersion 'unreleased'). Build and push the onprem-v<version> images, then run scripts/sync-surveyor-chart.sh <tag>."
    return 1
  fi
  blob="$(get_metadata "surveyor_blob_url")"
  cache="$(get_metadata "data_redis_endpoint")"
  if [[ -z "${blob}" || -z "${cache}" ]]; then
    mark_phase_blocked "No surveyor blob bucket or cache endpoint in install state. Run phase 'aws-data' with --surveyor first."
    return 1
  fi
  dsn="$(kubectl get secret straiker-db-dsn -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.PRISM_DATABASE_CONNECTION_STRING}' 2>/dev/null | base64 -d 2>/dev/null || true)"
  if [[ -z "${dsn}" ]]; then
    mark_phase_blocked "straiker-db-dsn has no PRISM_DATABASE_CONNECTION_STRING. Run phase 'data-bootstrap' with --surveyor first."
    return 1
  fi
  kubectl create secret generic prism-postgres-dsn -n "${INFRA_NAMESPACE}" --from-literal=STRAIKER_POSTGRES_DSN="${dsn}" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  # Scanner credentials the pipeline mounts (E2B sandbox and Hugging Face tokens): empty unless the customer sets them; never overwritten.
  if ! kubectl get secret prism-scanner-llm-secrets -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then
    kubectl create secret generic prism-scanner-llm-secrets -n "${INFRA_NAMESPACE}" --from-literal=e2b_api_key="" --from-literal=hf_token="" >/dev/null
  fi
  # Scanners reach models through the cluster's Bifrost (whatever namespace straiker-core put it in).
  bf_ns="$(kubectl get svc -A --field-selector metadata.name=straiker-bifrost-service -o jsonpath='{.items[0].metadata.namespace}' 2>/dev/null || true)"
  reg="$(docker_registry_with_prefix "${ecr_registry}")/straiker"
  log "Installing surveyor (${tag})..."
  helm upgrade --install surveyor "${chart}" --namespace "${INFRA_NAMESPACE}" --wait --timeout 10m \
    -f "${chart}/values-onprem.yaml" \
    --set-string "prism.image.repository=${reg}/prism" --set-string "prism.image.tag=${tag}" \
    --set-string "jobWatcher.image.repository=${reg}/job-watcher" --set-string "jobWatcher.image.tag=${tag}" \
    --set-string "config.blobUrl=${blob}" --set-string "config.cacheAddr=${cache}:6379" \
    --set-string "config.fingerprint.image=${reg}/fingerprint:${tag}" \
    --set-string "config.scanners.mcpScan.image=${reg}/mcp-scanner:${tag}" \
    --set-string "config.scanners.modelScan.image=${reg}/llm-model-scanner:${tag}" \
    --set-string "config.scanners.skillScan.image=${reg}/skill-scanner:${tag}" \
    ${bf_ns:+--set-string "config.workerEnv.BIFROST_BASE_URL=http://straiker-bifrost-service.${bf_ns}.svc.cluster.local:8090"} \
    --set-string "config.workerEnv.AWS_REGION=${AWS_REGION}"
}

# Bridge receiver certificate without --bridge-cert-arn: request (or reuse) an ACM certificate for the host name, write its DNS
# validation record to the Route53 zone for the name in this account (or print it for whoever hosts the zone), and wait until it is
# ISSUED (the NLB's TLS listener needs it). Sets bridge_cert_arn / bridge_cert_source=issued. Same approach as phase gateway-cert.
bridge_cert_issue() {
  local domain=$1 cert rec rname rtype rvalue zone status n waits=60
  cert="$(get_metadata "bridge_cert_arn")"
  [[ "$(get_metadata "bridge_cert_source")" == "issued" ]] || cert=""
  [[ -n "${cert}" ]] || cert="$(gateway_cert_find "${domain}")"
  if [[ -z "${cert}" ]]; then
    cert="$(aws acm request-certificate --region "${AWS_REGION}" --domain-name "${domain}" --validation-method DNS \
      --tags "Key=straiker:cluster,Value=${CLUSTER_NAME}" "Key=managed_by,Value=straiker-installer" \
      --query CertificateArn --output text)" || { mark_phase_blocked "Could not request an ACM certificate for ${domain}."; return 1; }
    log "Requested ACM certificate for the bridge receiver ${domain}: ${cert}"
  else
    log "Reusing ACM certificate for ${domain}: ${cert}"
  fi
  set_metadata "bridge_cert_arn" "${cert}"
  set_metadata "bridge_cert_source" "issued"
  status="$(gateway_cert_status "${cert}")"
  if [[ "${status}" != "ISSUED" ]]; then
    zone="$(gateway_find_zone "${domain}")"
    rec="$(gateway_cert_validation_record "${cert}")"
    if [[ -n "${rec}" ]]; then
      read -r rname rtype rvalue <<<"${rec}"
      if [[ -n "${zone}" ]]; then
        route53_upsert "${zone}" "${rname}" "${rtype}" "${rvalue}" \
          || { mark_phase_blocked "Could not write the validation record to Route53 zone ${zone} (needs route53:ChangeResourceRecordSets)."; return 1; }
        log "Wrote the bridge certificate's DNS validation record to Route53 zone ${zone}."
      else
        waits=20 # a person has to add the record: do not wait as long
        log "No public Route53 zone for ${domain} in this account. ADD THIS DNS RECORD where ${domain} is hosted (the bridge step waits for it):"
        log "    ${rname}  ${rtype}  ${rvalue}"
      fi
    fi
    for n in $(seq 1 "${waits}"); do
      status="$(gateway_cert_status "${cert}")"
      [[ "${status}" == "ISSUED" ]] && break
      [[ "${status}" == "FAILED" || "${status}" == "VALIDATION_TIMED_OUT" || "${status}" == "REVOKED" || "${status}" == "EXPIRED" ]] && break
      sleep 15
    done
  fi
  if [[ "${status}" != "ISSUED" ]]; then
    mark_phase_blocked "The bridge certificate ${cert} is '${status:-unknown}', not ISSUED. DNS validation needs this record where ${domain} is hosted: ${rname:-?}  ${rtype:-?}  ${rvalue:-?}. Re-run the phase once it is added."
    return 1
  fi
  log "The bridge certificate is issued."
}

# After the receiver's NLB exists: point the host name at it (Route53 zone for the name in this account), or print the record to add.
bridge_dns_ensure() {
  local domain=$1 host=$2 zone
  [[ -n "${domain}" ]] || { log "Bridge receiver address: ${host}. Point the host name of its certificate at it (CNAME)."; return 0; }
  # --dns-mode private: the name lives in the private zone. When the installer owns the zone (create / existing) it writes the record
  # there; otherwise the private DNS handover page lists it for the customer's DNS team.
  if [[ "$(get_metadata "dns_mode")" == "private" ]]; then
    case "$(get_metadata "private_zone_mode")" in
      create | existing)
        zone="$(get_metadata "private_zone_id")"
        if [[ -n "${zone}" ]] && route53_upsert "${zone}" "${domain}" CNAME "${host}"; then
          log "Pointed ${domain} at the bridge receiver (private zone ${zone})."
        else
          log "WARNING: could not write the DNS record for ${domain} into private zone ${zone:-?}: add  ${domain}  CNAME  ${host}"
        fi
        ;;
      *) log "The bridge receiver's record (${domain} CNAME ${host}) is on the private DNS handover page." ;;
    esac
    return 0
  fi
  zone="$(gateway_find_zone "${domain}")"
  if [[ -z "${zone}" ]]; then
    log "ADD THIS DNS RECORD where ${domain} is hosted:  ${domain}  CNAME  ${host}"
    set_metadata "bridge_dns_record" "${domain} CNAME ${host}"
    return 0
  fi
  route53_upsert "${zone}" "${domain}" CNAME "${host}" \
    || { log "WARNING: could not write the DNS record for ${domain} (needs route53:ChangeResourceRecordSets): ${domain}  CNAME  ${host}"; return 0; }
  log "Pointed ${domain} at the bridge receiver (Route53 zone ${zone}). Customers send OTLP to https://${domain}"
}

# Skywalker bridge (--pathfinder): the L7 detect/protect receiver customers' gateways send traces to. It writes assembled traces to the
# skywalker bucket and notifies pathfinder through its SQS queue (both made by aws-data with --pathfinder; Pod Identity role bridge_data),
# and calls pathfinder through the api-gateway with the gateway client. Its chart values are under straiker.bridge, and its credentials
# are an existing Secret (the chart's own is skipped, see scripts/sync-bridge-chart.sh), so it has its own install.
install_bridge() {
  local ecr_registry=$1 chart="${CHARTS_ROOT}/platform-bridge" tag reg ns_url="${INFRA_NAMESPACE}.svc.cluster.local" gw
  local internal_key client_id="" client_secret=""
  [[ -d "${chart}" ]] || { mark_phase_blocked "No ${chart}."; return 1; }
  tag="$(sed -n 's/^appVersion: *"\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "${chart}/Chart.yaml")"
  if [[ "${tag}" == "unreleased" ]]; then
    mark_phase_blocked "The bridge chart is vendored without a released image (appVersion 'unreleased'). Build and push the onprem-v<version> image (straiker-ai/skywalker, branch onprem/release-next), then run scripts/sync-bridge-chart.sh <tag>."
    return 1
  fi
  if [[ -z "$(get_metadata "pathfinder_queue_urls_pathfinder")" || -z "$(get_metadata "pathfinder_bucket_names_skywalker")" ]]; then
    mark_phase_blocked "No pathfinder queue or skywalker bucket in install state. Run phase 'aws-data' with --pathfinder first."
    return 1
  fi
  internal_key="$(kubectl get secret "${SHARED_SECRETS_NAME}" -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.INTERNAL_API_KEY}' 2>/dev/null | base64 -d 2>/dev/null || true)"
  if [[ -z "${internal_key}" ]]; then
    mark_phase_blocked "INTERNAL_API_KEY (${SHARED_SECRETS_NAME}) is missing. Run phase 'shared-secrets' first."
    return 1
  fi
  # The gateway client: the shared S2S client (--saas-auth), as for the other pathfinder-suite services.
  load_s2s_gateway_client
  client_id="${S2S_CLIENT_ID}"; client_secret="${S2S_CLIENT_SECRET}"
  # Receiver exposure: flag > remembered > private. The NLB terminates TLS, so a certificate is always needed; the AWS Load Balancer
  # Controller provisions it (the Service annotations are controller annotations).
  local mode cert cidrs scheme domain
  mode="${BRIDGE_EXPOSURE:-$(get_metadata "bridge_exposure")}"
  mode="${mode:-private}"
  case "${mode}" in private | public) ;; *)
    mark_phase_blocked "--bridge-exposure must be private or public (got '${mode}')."
    return 1
    ;;
  esac
  cidrs="${BRIDGE_ALLOWED_CIDRS:-$(get_metadata "bridge_allowed_cidrs")}"
  domain="${BRIDGE_DOMAIN:-$(get_metadata "bridge_domain")}"
  if [[ -z "${domain}" && -n "$(get_metadata "custom_domain")" ]]; then domain="$(custom_domain_hostname sink)"; fi
  if [[ -n "${domain}" && ! "${domain}" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]]; then
    mark_phase_blocked "--bridge-domain must be a lower-case host name such as sink.customer.com (got '${domain}')."
    return 1
  fi
  if [[ -n "${BRIDGE_CERT_ARN}" ]]; then
    cert="${BRIDGE_CERT_ARN}"
    if [[ ! "${cert}" =~ ^arn:aws[a-z-]*:acm:[a-z0-9-]+:[0-9]{12}:certificate/.+$ ]]; then
      mark_phase_blocked "--bridge-cert-arn must be an ACM certificate ARN (got '${cert}')."
      return 1
    fi
    if [[ "${cert}" != *":acm:${AWS_REGION}:"* ]]; then
      mark_phase_blocked "The bridge certificate must be in the cluster's region (${AWS_REGION}): a load balancer cannot use a certificate from another region."
      return 1
    fi
    set_metadata "bridge_cert_arn" "${cert}"
    set_metadata "bridge_cert_source" "own"
  elif [[ "$(get_metadata "bridge_cert_source")" == "own" ]]; then
    cert="$(get_metadata "bridge_cert_arn")"
  elif [[ "$(get_metadata "dns_mode")" == "private" ]]; then
    # ACM validates a public certificate through public DNS, which a private name does not have.
    mark_phase_blocked "--dns-mode private: the bridge receiver's name has no public DNS, so the installer cannot issue its certificate. Pass --bridge-cert-arn <your ACM certificate in ${AWS_REGION}> for ${domain:-the bridge host name}."
    return 1
  else
    if [[ -z "${domain}" ]]; then
      mark_phase_blocked "The bridge receiver needs TLS and a name: pass --bridge-domain <name> (the installer issues the certificate) or --bridge-cert-arn <ACM certificate in ${AWS_REGION}>; --custom-domain gives the default sink.<domain>."
      return 1
    fi
    bridge_cert_issue "${domain}" || return 1
    cert="$(get_metadata "bridge_cert_arn")"
  fi
  if ! kubectl get deploy aws-load-balancer-controller -n kube-system >/dev/null 2>&1; then
    mark_phase_blocked "The bridge receiver's load balancer needs the AWS Load Balancer Controller (deployment aws-load-balancer-controller in kube-system)."
    return 1
  fi
  if [[ "${mode}" == "public" && -z "${cidrs}" ]]; then
    log "WARNING: --bridge-exposure public without --bridge-allowed-cidrs: the bridge receiver accepts connections from any address."
  fi
  set_metadata "bridge_exposure" "${mode}"
  set_metadata "bridge_cert_arn" "${cert}"
  set_metadata "bridge_allowed_cidrs" "${cidrs}"
  set_metadata "bridge_domain" "${domain}"
  scheme="internal"; [[ "${mode}" == "public" ]] && scheme="internet-facing"
  local -a bridge_lb=(
    --set-string "straiker.bridge.service.annotations.service\.beta\.kubernetes\.io/aws-load-balancer-scheme=${scheme}"
    --set-string "straiker.bridge.service.annotations.service\.beta\.kubernetes\.io/aws-load-balancer-type=external"
    --set-string "straiker.bridge.service.annotations.service\.beta\.kubernetes\.io/aws-load-balancer-ssl-cert=${cert}"
    --set-string "straiker.bridge.service.annotations.service\.beta\.kubernetes\.io/aws-load-balancer-ssl-ports=443"
    --set-string "straiker.bridge.service.annotations.service\.beta\.kubernetes\.io/aws-load-balancer-ssl-negotiation-policy=ELBSecurityPolicy-TLS13-1-2-2021-06"
  )
  if [[ "${mode}" == "public" && -n "${cidrs}" ]]; then
    bridge_lb+=(--set-string "straiker.bridge.service.annotations.service\.beta\.kubernetes\.io/load-balancer-source-ranges=${cidrs//,/\\,}")
  fi
  gw="http://api-gateway.${ns_url}:443"
  kubectl create secret generic bridge-secrets-onprem -n "${INFRA_NAMESPACE}" \
    --from-literal=COGNITO_TOKEN_URL="${gw}/auth/token" --from-literal=COGNITO_CLIENT_ID="${client_id}" \
    --from-literal=COGNITO_CLIENT_SECRET="${client_secret}" --from-literal=VERCEL_API_KEY="${internal_key}" \
    --from-literal=INTERNAL_OTLP_EXPORT_TOKEN="" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  reg="$(docker_registry_with_prefix "${ecr_registry}")"
  log "Installing the Skywalker bridge (${tag})..."
  helm upgrade --install bridge "${chart}" --namespace "${INFRA_NAMESPACE}" --wait --timeout 10m \
    -f "${chart}/values-onprem.yaml" \
    --set-string "straiker.bridge.image.registry=${reg}/straiker" --set-string "straiker.bridge.image.version=${tag}" \
    --set-string "straiker.bridge.existingSecret=bridge-secrets-onprem" \
    --set-string "straiker.bridge.app.region=${AWS_REGION}" \
    --set-string "straiker.bridge.exporter.bucket=$(get_metadata "pathfinder_bucket_names_skywalker")" \
    --set-string "straiker.bridge.exporter.traceSqsUrl=$(get_metadata "pathfinder_queue_urls_pathfinder")" \
    --set-string "straiker.bridge.compass.url=${gw}/internal/compass/v1" \
    --set-string "straiker.bridge.pathfinder.url=${gw}/internal/detection" \
    --set-string "straiker.bridge.policies.url=${gw}" \
    --set-string "straiker.bridge.cognito.tokenUrl=${gw}/auth/token" \
    --set-string "straiker.bridge.vercelAPI.service=http://straiker-frontend-service.${ns_url}" \
    --set-string "straiker.bridge.envoy.image.repository=${reg}/envoyproxy/envoy" \
    --set-string "straiker.bridge.service.annotations.service\.beta\.kubernetes\.io/aws-load-balancer-name=$(printf '%s' "${CLUSTER_NAME}-sink" | cut -c1-32)" \
    ${bridge_lb[@]+"${bridge_lb[@]}"}
  # The receiver's address: the customer points the host name of the certificate at it (CNAME / Route53 alias).
  local nlb="" i
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    nlb="$(kubectl get svc bridge-envoy-public -n "${INFRA_NAMESPACE}" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
    [[ -n "${nlb}" ]] && break
    sleep 10
  done
  if [[ -n "${nlb}" ]]; then
    set_metadata "bridge_nlb_hostname" "${nlb}"
    log "Bridge receiver (${mode}): ${nlb}"
    bridge_dns_ensure "${domain}" "${nlb}"
  else
    log "WARNING: the bridge receiver's load balancer has no address yet: check 'kubectl get svc bridge-envoy-public -n ${INFRA_NAMESPACE}'."
  fi
}

# pathfinder's 3rd-party services (--pathfinder): agent-scanner (scheduler + worker; Liquibase schema first) and ingest-api (webhook +
# SQS consumer). Both use the data tier's "agent_scanner" database and the SQS ingest queue made by aws-data. Their charts' values
# are under straiker.agentscanner / straiker.ingestapi, so they have their own install instead of the platform-service loop.
install_3p_services() {
  local ecr_registry=$1 ns_url="${INFRA_NAMESPACE}.svc.cluster.local" reg dsn tag_as tag_ia queue
  local ch_as="${CHARTS_ROOT}/platform-agent-scanner" ch_ia="${CHARTS_ROOT}/platform-ingest-api"
  tag_as="$(sed -n 's/^appVersion: *"\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "${ch_as}/Chart.yaml")"
  tag_ia="$(sed -n 's/^appVersion: *"\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "${ch_ia}/Chart.yaml")"
  if [[ "${tag_as}" == "unreleased" || "${tag_ia}" == "unreleased" ]]; then
    mark_phase_blocked "The ingest-api / agent-scanner charts are vendored without released images (appVersion 'unreleased'). Build and push the onprem-v<version> images, then run scripts/sync-3p-charts.sh <tag>."
    return 1
  fi
  queue="$(get_metadata "pathfinder_queue_urls_ingest")"
  dsn="$(kubectl get secret straiker-db-dsn -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.AGENT_SCANNER_DATABASE_CONNECTION_STRING}' 2>/dev/null | base64 -d 2>/dev/null || true)"
  if [[ -z "${queue}" || -z "${dsn}" ]]; then
    mark_phase_blocked "No ingest queue in install state or no AGENT_SCANNER_DATABASE_CONNECTION_STRING in straiker-db-dsn. Run phases 'aws-data' and 'data-bootstrap' with --pathfinder first."
    return 1
  fi
  local internal_key registry_key
  internal_key="$(kubectl get secret "${SHARED_SECRETS_NAME}" -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.INTERNAL_API_KEY}' 2>/dev/null | base64 -d 2>/dev/null || true)"
  registry_key="$(kubectl get secret platform-secret -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.PLATFORM_INTERNAL_S2S_API_KEY}' 2>/dev/null | base64 -d 2>/dev/null || true)"
  if [[ -z "${internal_key}" || -z "${registry_key}" ]]; then
    mark_phase_blocked "INTERNAL_API_KEY (${SHARED_SECRETS_NAME}) or PLATFORM_INTERNAL_S2S_API_KEY (platform-secret) is missing. Run phases 'shared-secrets' and 'data-bootstrap' first."
    return 1
  fi
  reg="$(docker_registry_with_prefix "${ecr_registry}")/straiker"

  # Credentials as Secrets (the charts' own are skipped, see scripts/sync-3p-charts.sh). The gateway client is the --saas-auth S2S client
  # (load_s2s_gateway_client); PostHog is empty on-prem. The M365 app credentials are Straiker's own SaaS integration (not used on-prem),
  # but both services refuse to start with them empty ("M365 client ID and secret are required"): an inert placeholder is set instead.
  local PF_UNUSED_PLACEHOLDER="not-configured-onprem"
  load_s2s_gateway_client
  kubectl create secret generic agent-scanner-secrets-onprem -n "${INFRA_NAMESPACE}" \
    --from-literal=S6R_DATABASE_URL="${dsn}" --from-literal=S6R_SINK_COGNITO_CLIENT_ID="${S2S_CLIENT_ID}" --from-literal=S6R_SINK_COGNITO_CLIENT_SECRET="${S2S_CLIENT_SECRET}" \
    --from-literal=S6R_M365_CLIENT_ID="${PF_UNUSED_PLACEHOLDER}" --from-literal=S6R_M365_CLIENT_SECRET="${PF_UNUSED_PLACEHOLDER}" --from-literal=S6R_INTERNAL_API_API_KEY="${internal_key}" \
    --from-literal=S6R_SINK_PLATFORM_S2S_TOKEN="${registry_key}" --from-literal=S6R_POSTHOG_API_KEY="" --from-literal=S6R_POSTHOG_PERSONAL_API_KEY="" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl create secret generic ingest-api-secrets-onprem -n "${INFRA_NAMESPACE}" \
    --from-literal=INGEST_DATABASE_URL="${dsn}" --from-literal=INGEST_COGNITO_CLIENT_ID="${S2S_CLIENT_ID}" --from-literal=INGEST_COGNITO_CLIENT_SECRET="${S2S_CLIENT_SECRET}" \
    --from-literal=INGEST_INTERNAL_API_API_KEY="${internal_key}" --from-literal=INGEST_M365_CLIENT_ID="${PF_UNUSED_PLACEHOLDER}" --from-literal=INGEST_M365_CLIENT_SECRET="${PF_UNUSED_PLACEHOLDER}" \
    --from-literal=INGEST_SENTRY_REGISTRY_S2S_KEY="${registry_key}" --from-literal=INGEST_POSTHOG_API_KEY="" \
    --from-literal=INGEST_POSTHOG_PERSONAL_API_KEY="" --from-literal=INGEST_OTLP_INTERNAL_TOKEN="" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null

  # The Liquibase schema (SaaS CD runs it from a runner): a Job from the migrations image, derived from the same DSN.
  log "Migrating the agent-scanner database (${tag_as})..."
  kubectl create secret generic agent-scanner-migrate-env -n "${INFRA_NAMESPACE}" --from-literal=AGENT_SCANNER_DATABASE_CONNECTION_STRING="${dsn}" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl delete job agent-scanner-migrate -n "${INFRA_NAMESPACE}" --ignore-not-found >/dev/null
  kubectl apply -n "${INFRA_NAMESPACE}" -f - >/dev/null <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: agent-scanner-migrate
spec:
  backoffLimit: 2
  activeDeadlineSeconds: 600
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: migrate
          image: ${reg}/agent-scanner-migrations:${tag_as}
          args: ["update"]
          envFrom:
            - secretRef:
                name: agent-scanner-migrate-env
EOF
  kubectl wait --for=condition=complete job/agent-scanner-migrate -n "${INFRA_NAMESPACE}" --timeout=10m >/dev/null 2>&1 \
    || { mark_phase_blocked "The agent-scanner database migration did not complete: kubectl logs job/agent-scanner-migrate -n ${INFRA_NAMESPACE}"; return 1; }

  # The chart's river-migrate Job is a pre-install hook that runs as the chart's ServiceAccount, but the ServiceAccount is an ordinary
  # release resource, created after the hooks: on a fresh install the Job's pod is forbidden ("serviceaccount not found") and the hook
  # times out. Create it first, labelled for Helm to adopt (name pinned by values-onprem.yaml: serviceAccount.name).
  local sa_as="straiker-3p-scanner-sa"
  if ! kubectl get serviceaccount "${sa_as}" -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then
    kubectl create serviceaccount "${sa_as}" -n "${INFRA_NAMESPACE}" >/dev/null || { mark_phase_blocked "Cannot create ServiceAccount ${sa_as}."; return 1; }
    kubectl annotate serviceaccount "${sa_as}" -n "${INFRA_NAMESPACE}" "meta.helm.sh/release-name=agent-scanner" \
      "meta.helm.sh/release-namespace=${INFRA_NAMESPACE}" --overwrite >/dev/null
    kubectl label serviceaccount "${sa_as}" -n "${INFRA_NAMESPACE}" "app.kubernetes.io/managed-by=Helm" --overwrite >/dev/null
  fi
  # HA: 2 workers, spread across the zones (the chart's default is off; verify-data-layer fails when replicas share a zone).
  local -a as_ha=()
  ha_enabled && as_ha=(--set "straiker.agentscanner.worker.replicas=2" --set "straiker.agentscanner.worker.topologySpread.enabled=true")
  log "Installing agent-scanner (${tag_as})..."
  helm upgrade --install agent-scanner "${ch_as}" --namespace "${INFRA_NAMESPACE}" --wait --timeout 10m ${as_ha[@]+"${as_ha[@]}"} \
    -f "${ch_as}/values-onprem.yaml" --set-string "straiker.environment=onprem" \
    --set-string "straiker.agentscanner.image.registry=${reg}" --set-string "straiker.agentscanner.image.version=${tag_as}" \
    --set-string "straiker.agentscanner.existingSecret=agent-scanner-secrets-onprem" \
    --set-string "straiker.agentscanner.sqs.queueUrl=${queue}" --set-string "straiker.agentscanner.sqs.region=${AWS_REGION}" \
    --set-string "straiker.agentscanner.sink.pathfinder.url=http://api-gateway.${ns_url}:443/internal/detection" \
    --set-string "straiker.agentscanner.sink.cognito.tokenUrl=http://api-gateway.${ns_url}:443/auth/token" \
    --set-string "straiker.agentscanner.sink.platform.url=http://registry.${ns_url}:80" \
    --set-string "straiker.agentscanner.internalAPI.service=http://straiker-frontend-service.${ns_url}" || return 1
  log "Installing ingest-api (${tag_ia})..."
  helm upgrade --install ingest-api "${ch_ia}" --namespace "${INFRA_NAMESPACE}" --wait --timeout 10m \
    -f "${ch_ia}/values-onprem.yaml" --set-string "straiker.environment=onprem" \
    --set-string "straiker.ingestapi.image.registry=${reg}" --set-string "straiker.ingestapi.image.version=${tag_ia}" \
    --set-string "straiker.ingestapi.existingSecret=ingest-api-secrets-onprem" \
    --set-string "straiker.ingestapi.sqs.queueUrl=${queue}" --set-string "straiker.ingestapi.sqs.region=${AWS_REGION}" \
    --set-string "straiker.ingestapi.cognito.tokenUrl=http://api-gateway.${ns_url}:443/auth/token" \
    --set-string "straiker.ingestapi.agentScanner.url=http://api-gateway.${ns_url}:443/internal/agent-config" \
    --set-string "straiker.ingestapi.internalApi.service=http://straiker-frontend-service.${ns_url}" \
    --set-string "straiker.ingestapi.sentry.registryUrl=http://registry.${ns_url}:80"
}

phase_platform_services() {
  if [[ "${DATA_LAYER}" != "true" ]]; then
    log "--data-layer not set — skipping platform services."
    set_phase_status "${CURRENT_PHASE}" "skipped" "--data-layer not set."
    return
  fi
  require_command kubectl
  require_command helm
  ensure_k8s_ready_for_charts || return

  local ecr_registry
  ecr_registry="$(get_metadata "ecr_registry")"
  if [[ -z "${ecr_registry}" ]]; then
    mark_phase_blocked "No ECR registry in state. Run phase 'aws-artifacts' first."
    return
  fi
  if ! kubectl get secret platform-secret -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then
    mark_phase_blocked "Secret 'platform-secret' missing. Run phase 'data-bootstrap' first."
    return
  fi

  local svc chart tag key services="${PLATFORM_SERVICES}" connect_was_installed=false
  # --pathfinder (aws-data created its queues, streams and buckets): pathfinder joins the platform services.
  if [[ "$(get_metadata "pathfinder")" == "true" && " ${services} " != *" pathfinder "* ]]; then services+=" pathfinder"; fi
  for svc in ${services}; do
    if [[ "${svc}" == "api-gateway" ]]; then
      install_api_gateway "${ecr_registry}" || return
      continue
    fi
    chart="${CHARTS_ROOT}/platform-${svc}"
    [[ -d "${chart}" ]] || { mark_phase_blocked "Unknown platform service '${svc}' (no ${chart})."; return; }
    tag="$(sed -n 's/^appVersion: *"\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "${chart}/Chart.yaml")"
    key="straiker.${svc}"
    # Chart values keys have no dash; the Deployment is named "<release>", not "<release>-deployment".
    local dep_name="${svc}-deployment"
    if [[ "${svc}" == "policy-consumer" ]]; then key="straiker.policyconsumer"; dep_name="${svc}"; fi
    local -a extra=()
    case "${svc}" in
      foundation)
        extra+=(--set-string "${key}.bus.saslRegion=${AWS_REGION}")
        if saas_auth_on; then
          # Internal NLB for the Cognito trigger Lambdas (they resolve users through foundation); its security group admits only them.
          # It needs the AWS Load Balancer Controller, which phase alb-controller installs later: until then the Service has no address
          # and this release's --wait would time out. Without the controller foundation is installed without the NLB, and phase
          # cognito-triggers (after alb-controller) adds it.
          if lb_controller_present; then
            extra+=(--set "${key}.internalNlb.enabled=true" --set-string "${key}.internalNlb.name=$(foundation_nlb_name)"
              --set-string "${key}.internalNlb.securityGroup=$(get_metadata "foundation_nlb_sg")")
          else
            log "AWS Load Balancer Controller not installed yet: foundation's internal NLB is added by phase cognito-triggers."
          fi
          # The first admin must exist in foundation's user directory: with the triggers, email/password sign-in is refused for anyone
          # who is not a platform user. Foundation ensures this operator at every start (ensure-only; the Users page owns the rest).
          # admin_email is otherwise only remembered by phase straiker-edge (later): on a first run it is still empty here, so
          # take --admin-email and remember it now.
          if [[ -n "${ADMIN_EMAIL}" ]]; then set_metadata "admin_email" "${ADMIN_EMAIL}"; fi
          if [[ -n "$(get_metadata "admin_email")" ]]; then
            extra+=(--set-string "${key}.authz.bootstrapOperators=$(get_metadata "admin_email")")
          fi
        fi
        ;;
      registry)
        extra+=(--set-string "${key}.bus.sasl.region=${AWS_REGION}" --set-string "${key}.secrets.prefix=${CLUSTER_NAME}/platform/integration/")
        # Argus control catalog (Controls page, default policies): fetched through the gateway's /internal/argus tier with
        # REGISTRY_GATEWAY_S2S_KEY (platform-secret). Without the URL the surface is off ("control catalog is unavailable").
        extra+=(--set-string "${key}.gateway.url=http://api-gateway.${INFRA_NAMESPACE}.svc.cluster.local:443")
        ;;
      databridge)
        # The chart pins docker.redpanda.com/redpandadata/connect:<tag>, a public pull at runtime (breaks locked-down egress and the
        # "every image from the customer's registry" rule): use the mirrored copy, at the tag the mirror list carries.
        extra+=(--set-string "${key}.bus.sasl.region=${AWS_REGION}" --set-string "${key}.secrets.prefix=${CLUSTER_NAME}/platform/databridge/"
          --set-string "${key}.benthos.image=$(docker_registry_with_prefix "${ecr_registry}")/redpandadata/connect:$(mirrored_image_tag redpandadata/connect)")
        ;;
      connect)
        # Optional Slack/Teams OAuth (only when the customer passed the URLs; the state secret comes through platform-secret).
        if [[ -n "$(connect_oauth_url redirect)" ]]; then
          extra+=(--set-string "${key}.oauth.redirectBaseURL=$(connect_oauth_url redirect)")
        fi
        if [[ -n "$(connect_oauth_url return)" ]]; then
          extra+=(--set-string "${key}.oauth.returnURL=$(connect_oauth_url return)")
        fi
        kubectl get deploy connect-connect -n "${INFRA_NAMESPACE}" >/dev/null 2>&1 && connect_was_installed=true
        extra+=(--set-string "${key}.secrets.prefix=${CLUSTER_NAME}/platform/connect/" --set-string "${key}.email.region=${AWS_REGION}" --set-string "${key}.notify.bus.sasl.region=${AWS_REGION}")
        if ! connect_ses_enabled; then
          log "connect: --dns-mode private, so email delivery (SES) is off: no From address is set (Slack, Teams and the connection registry are unaffected)."
        elif [[ -n "$(get_metadata "ses_domain")" ]]; then
          extra+=(--set-string "${key}.email.defaultFrom=notifications@$(get_metadata "ses_domain")")
        elif [[ -n "$(get_metadata "ses_existing_arn")" ]]; then
          extra+=(--set-string "${key}.email.defaultFrom=$(get_metadata "ses_from")" --set-string "${key}.email.region=$(get_metadata "ses_existing_arn" | cut -d: -f4)")
        fi
        ;;
      policy-consumer)
        # Controls enforcement: calls registry (actions:execute, enrichment:lookup) and connect notify-api (notify:send); the
        # Deployment is not restarted by helm on secret changes, so the chart is the only writer of its settings.
        extra+=(--set-string "${key}.bus.sasl.region=${AWS_REGION}"
          --set-string "${key}.registryURL=http://registry.${INFRA_NAMESPACE}.svc.cluster.local:80"
          --set-string "${key}.notifyURL=http://connect-notify.${INFRA_NAMESPACE}.svc.cluster.local:80")
        ;;
      portico) extra+=(--set-string "${key}.internalApi.url=http://straiker-frontend-service.${INFRA_NAMESPACE}.svc.cluster.local") ;;
      pathfinder)
        if [[ "${tag}" == "unreleased" ]]; then
          mark_phase_blocked "The pathfinder chart is vendored without a released image (appVersion 'unreleased'). Build and push the onprem-v<version> image, then run scripts/sync-pathfinder-chart.sh <tag>."
          return
        fi
        ensure_pathfinder_inputs || return
        local pf_ns_url="${INFRA_NAMESPACE}.svc.cluster.local" pf_brokers pf_msk_arn
        pf_msk_arn="$(get_metadata "msk_cluster_arn")"
        pf_brokers="$(aws kafka get-bootstrap-brokers --cluster-arn "${pf_msk_arn}" --region "${AWS_REGION}" \
          --query 'BootstrapBrokerStringSaslIam' --output text 2>/dev/null || true)"
        if [[ -z "${pf_brokers}" || "${pf_brokers}" == "None" ]]; then
          mark_phase_blocked "Could not get SASL/IAM bootstrap brokers for ${pf_msk_arn} (pathfinder's grid publisher)."
          return
        fi
        # Queue, streams and bucket made by the data tier (--pathfinder); names are in install state.
        extra+=(--set-string "${key}.awsRegion=${AWS_REGION}"
          --set-string "${key}.existingSecret=pathfinder-secrets-onprem"
          --set-string "${key}.source.sqs.queueUrl=$(get_metadata "pathfinder_queue_urls_pathfinder")"
          --set-string "${key}.sink.verdict.s3.bucket=$(get_metadata "pathfinder_bucket_names_skywalker")"
          --set-string "${key}.sink.verdict.s3.region=${AWS_REGION}"
          --set-string "${key}.sink.verdict.kds.streamArn=$(get_metadata "pathfinder_stream_arns_detection-events")"
          --set-string "${key}.sink.verdict.kds.awsRegion=${AWS_REGION}"
          --set-string "${key}.sink.turns.kds.streamArn=$(get_metadata "pathfinder_stream_arns_turns")"
          --set-string "${key}.sink.turns.kds.awsRegion=${AWS_REGION}"
          --set-string "${key}.sink.turns.incident_kds.streamArn=$(get_metadata "pathfinder_stream_arns_turns-flagged")"
          --set-string "${key}.sink.turns.incident_kds.awsRegion=${AWS_REGION}"
          --set-string "${key}.argus.url=http://argus-service.argus.svc.cluster.local:80"
          --set-string "${key}.internalAPI.service=http://straiker-frontend-service.${pf_ns_url}"
          --set-string "${key}.s2s.gatewayUrl=http://api-gateway.${pf_ns_url}:443"
          --set-string "${key}.s2s.tokenUrl=http://api-gateway.${pf_ns_url}:443/auth/token"
          --set-string "${key}.registry.url=http://registry.${pf_ns_url}:80"
          --set-string "${key}.grid.brokers=${pf_brokers//,/\\,}"
          --set-string "${key}.grid.region=${AWS_REGION}"
          --set-string "${key}.grid.transcriptBucket=$(get_metadata "grid_artifacts_bucket")")
        ;;
      grid)
        extra+=(--set-string "${key}.registryBaseURL=http://registry.${INFRA_NAMESPACE}.svc.cluster.local:80")
        # ClickHouse as replicas + Keeper: grid's migrations must create Replicated* tables (init container rewrite).
        extra+=(--set "${key}.migrations.replicatedEngines=$(clickhouse_replicated)")
        extra+=(--set-string "${key}.artifacts.bucket=$(get_metadata "grid_artifacts_bucket")" --set-string "${key}.artifacts.region=${AWS_REGION}")
        ;;
    esac
    # HA: 2 replicas spread over zones (these four charts expose replicas and topologySpread under straiker.<svc>; connect and
    # databridge group their replicas per component and stay at 1).
    case "${svc}" in
      foundation | grid | portico | registry)
        if production_sizing; then
          extra+=(--set "${key}.replicas=2" --set "${key}.topologySpread.enabled=true"
            --set-string "${key}.topologySpread.whenUnsatisfiable=ScheduleAnyway" --set "${key}.topologySpread.minDomains=null")
          # Autoscale from 2 on CPU/memory (needs the metrics API: the metrics-server EKS add-on).
          extra+=(--set "${key}.hpa.enabled=true" --set "${key}.hpa.minReplicas=2" --set "${key}.hpa.maxReplicas=4")
        fi
        ;;
      databridge)
        # api autoscales; ingest, reconcile and the delivery pipeline (Benthos) run 2 each.
        if production_sizing; then
          extra+=(--set "${key}.roles.api.replicas=2" --set "${key}.roles.ingest.replicas=2" --set "${key}.roles.reconcile.replicas=2"
            --set "${key}.benthos.replicas=2" --set "${key}.hpa.enabled=true" --set "${key}.hpa.minReplicas=2" --set "${key}.hpa.maxReplicas=4")
        fi
        ;;
      connect)
        if production_sizing; then
          extra+=(--set "${key}.roles.connect.replicas=3" --set "${key}.roles.notify-api.replicas=3" --set "${key}.roles.notify-worker.replicas=3")
        fi
        ;;
    esac
    [[ "$(get_metadata "otel")" == "true" ]] && extra+=(--set "${key}.observability.otel.enabled=true")
    log "Installing platform service '${svc}' (${tag})..."
    # The platform charts carry no config checksum: a config-only change (ConfigMap <svc>-config) does not restart the
    # pods, which keep the old environment. Compare it around the upgrade and restart when it changed.
    # No ConfigMap before (first install): nothing runs with an old config, so there is nothing to restart. The read must not abort
    # the installer either (set -e / pipefail: a missing ConfigMap makes the pipeline fail).
    local cfg_before="" cfg_after=""
    if kubectl get configmap "${svc}-config" -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then
      cfg_before="$(kubectl get configmap "${svc}-config" -n "${INFRA_NAMESPACE}" -o jsonpath='{.data}' 2>/dev/null | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-12 || true)"
    fi
    helm upgrade --install "${svc}" "${chart}" \
      --namespace "${INFRA_NAMESPACE}" --wait --timeout 15m \
      -f "${chart}/values-onprem.yaml" \
      --set-string "${key}.image.registry=$(docker_registry_with_prefix "${ecr_registry}")/straiker" \
      --set-string "${key}.image.version=${tag}" \
      --set-string "${key}.migrations.image.registry=$(docker_registry_with_prefix "${ecr_registry}")/straiker" \
      --set-string "${key}.migrations.image.version=${tag}" \
      --set "${key}.observability.otel.requireSecret=false" \
      ${extra[@]+"${extra[@]}"}
    cfg_after="$(kubectl get configmap "${svc}-config" -n "${INFRA_NAMESPACE}" -o jsonpath='{.data}' 2>/dev/null | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-12 || true)"
    if [[ -n "${cfg_before}" && "${cfg_before}" != "${cfg_after}" ]] && kubectl get deploy "${dep_name}" -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then
      log "Configuration of '${svc}' changed: restarting it."
      kubectl rollout restart "deploy/${dep_name}" -n "${INFRA_NAMESPACE}" >/dev/null
      kubectl rollout status "deploy/${dep_name}" -n "${INFRA_NAMESPACE}" --timeout=10m >/dev/null \
        || { mark_phase_blocked "'${svc}' did not become ready after its configuration changed."; return; }
    fi
  done
  # connect reads its OAuth URLs and state secret at start; the chart has no checksum and its Deployment is not "<svc>-deployment",
  # so the generic restart above does not cover it. Restart it when this run changed them (not on its first install).
  if [[ "${CONNECT_OAUTH_CHANGED}" == "true" && "${connect_was_installed}" == "true" ]]; then
    log "connect: OAuth settings changed, restarting connect."
    kubectl rollout restart deploy/connect-connect -n "${INFRA_NAMESPACE}" >/dev/null
    kubectl rollout status deploy/connect-connect -n "${INFRA_NAMESPACE}" --timeout=10m >/dev/null \
      || { mark_phase_blocked "connect did not become ready after its OAuth settings changed."; return; }
  fi
  if [[ "$(get_metadata "surveyor")" == "true" ]]; then install_surveyor "${ecr_registry}" || return; fi
  if [[ "$(get_metadata "pathfinder")" == "true" ]]; then install_3p_services "${ecr_registry}" || return; fi
  if [[ "$(get_metadata "pathfinder")" == "true" ]]; then install_bridge "${ecr_registry}" || return; fi
  apply_ha_pdbs "${INFRA_NAMESPACE}" foundation-deployment grid-deployment portico-deployment registry-deployment api-gateway api-gateway-deployment
}

# $1=key name (e.g. "SYS__OPENAI_API_KEY"). True if that key already has a
# non-empty value in the shared secret. Used for per-mode idempotency below
# instead of tracking "already asked" in ~/.straiker/install.json — the
# own-keys/bedrock provider credential values this gates are never persisted
# to disk, so the live Secret itself is the only available source of truth
# for "do we still need to ask."
secret_key_exists() {
  local key=$1
  local val
  val="$(kubectl get secret "${SHARED_SECRETS_NAME}" -n "${INFRA_NAMESPACE}" -o jsonpath="{.data.${key}}" 2>/dev/null || true)"
  [[ -n "${val}" ]]
}

# $1=key $2=value. Merge-patches a single key into the already-existing
# shared secret without disturbing any other key — unlike phase_shared_secrets'
# own `kubectl create secret`, which only ever runs once against a
# not-yet-existing Secret. Piped through python3 for JSON-safe escaping since
# provider API keys can contain characters (+, /, =) that break naive shell
# quoting.
patch_shared_secret() {
  local key=$1 value=$2
  local patch_json
  patch_json="$(python3 -c 'import json,sys; print(json.dumps({"stringData": {sys.argv[1]: sys.argv[2]}}))' "${key}" "${value}")"
  kubectl patch secret "${SHARED_SECRETS_NAME}" -n "${INFRA_NAMESPACE}" --type=merge -p "${patch_json}" >/dev/null
}

# Argus v3's Secrets Manager bundle <cluster>/argus/v3. Three values must EQUAL ones held elsewhere, so they are copied here
# (never regenerated) and only when different: the two service keys (gateway, platform) and SYS__INFERENCE_API_KEY, which must
# be the VLLM_API_KEY the model servers check. Terraform seeds its own random SYS__INFERENCE_API_KEY, so without this copy every
# classifier call from Argus gets a 401 and no guardrail ever fires (allow, controls: []).
ensure_argus_v3_secret() {
  local name="${CLUSTER_NAME}/${ARGUS_V3_SECRET}" gw platform bundle merged inference_key
  inference_key="$(kubectl get secret "${SHARED_SECRETS_NAME}" -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.VLLM_API_KEY}' 2>/dev/null | base64 -d 2>/dev/null || true)"
  gw="$(aws secretsmanager get-secret-value --secret-id "${CLUSTER_NAME}/platform/api-gateway" --region "${AWS_REGION}" --query SecretString --output text 2>/dev/null || true)"
  platform="$(aws secretsmanager get-secret-value --secret-id "${CLUSTER_NAME}/platform/keys" --region "${AWS_REGION}" --query SecretString --output text 2>/dev/null || true)"
  bundle="$(aws secretsmanager get-secret-value --secret-id "${name}" --region "${AWS_REGION}" --query SecretString --output text 2>/dev/null || true)"
  if [[ -z "${gw}" || -z "${platform}" || -z "${bundle}" ]]; then
    mark_phase_blocked "Cannot fill ${name}: ${CLUSTER_NAME}/platform/api-gateway, ${CLUSTER_NAME}/platform/keys and ${name} must exist (run phase aws-data first)."
    return 1
  fi
  merged="$(GW="${gw}" PLATFORM="${platform}" BUNDLE="${bundle}" INFERENCE_KEY="${inference_key}" python3 - <<'PY'
import json, os, sys
gw, platform, bundle = (json.loads(os.environ[k]) for k in ("GW", "PLATFORM", "BUNDLE"))
want = {
    "SYS__ARGUS_INTERNAL_S2S_KEY": gw.get("SYS__ARGUS_INTERNAL_S2S_KEY", ""),
    "SYS__PLATFORM_INTERNAL_S2S_API_KEY": platform.get("PLATFORM_INTERNAL_S2S_API_KEY", ""),
    "SYS__INFERENCE_API_KEY": os.environ.get("INFERENCE_KEY", ""),
}
missing = [k for k, v in want.items() if not v]
if missing:
    print("MISSING:" + ",".join(missing)); sys.exit(0)
merged = {**bundle, **want}
print("SAME" if merged == bundle else json.dumps(merged))
PY
)"
  case "${merged}" in
    MISSING:*)
      mark_phase_blocked "Cannot fill ${name}: ${merged#MISSING:} not found in the source secrets."
      return 1
      ;;
    SAME) return 0 ;;
  esac
  aws secretsmanager put-secret-value --secret-id "${name}" --region "${AWS_REGION}" --secret-string "${merged}" >/dev/null || return 1
  log "Filled ${name} with the gateway and platform service keys and the inference key."
}

# $1=plaintext password. Prints its bcrypt hash (cost 10) on stdout — dex's
# staticPasswords entries require bcrypt, which openssl can't produce.
# htpasswd emits "$2y$" (Apache's bcrypt variant marker); dex's bcrypt
# library (golang.org/x/crypto/bcrypt) decodes "$2y$" identically to
# "$2a$"/"$2b$", so this verifies correctly against dex without translation.
# Password goes over stdin (-i), never as a command-line argument, so it
# doesn't show up in this machine's process listing.
bcrypt_hash() {
  local password=$1
  printf '%s' "${password}" | htpasswd -inBC 10 admin | cut -d: -f2
}

# Removes one key from the shared secret without touching others.
delete_shared_secret_key() {
  local key=$1
  if ! secret_key_exists "${key}"; then
    return
  fi
  local patch_json
  patch_json="$(python3 -c 'import json,sys; print(json.dumps({"data": {sys.argv[1]: None}}))' "${key}")"
  kubectl patch secret "${SHARED_SECRETS_NAME}" -n "${INFRA_NAMESPACE}" --type=merge -p "${patch_json}" >/dev/null
}

# Writes whichever provider-specific keys AI_PROVIDER_MODE needs into
# straiker-secrets, using values capture_install_config already collected
# interactively. Only relevant when 'ascend' is selected. Runs after
# shared-secrets and before straiker-core/straiker-ascend, since bifrost/
# ascend's pods only read secretKeyRef env vars at container start — if
# you're re-running this after already deploying either release, roll the
# affected workloads afterward:
#   kubectl rollout restart deployment/bifrost -n <namespace>
#   kubectl rollout restart deployment -n <namespace> -l app.kubernetes.io/name=straiker-ascend
phase_ai_provider_secrets() {
  if [[ ",${PRODUCTS_OPT}," != *",ascend,"* ]]; then
    log "'ascend' not selected — skipping AI provider secrets (bifrost has nothing to route for it)."
    return
  fi

  require_command kubectl

  if ! kubectl get secret "${SHARED_SECRETS_NAME}" -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then
    mark_phase_blocked "Secret '${SHARED_SECRETS_NAME}' doesn't exist yet. Run phase 'shared-secrets' first."
    return
  fi

  ensure_k8s_ready_for_charts || return

  case "${AI_PROVIDER_MODE}" in
    own-keys)
      [[ -n "${AI_OPENAI_KEY}" ]] && patch_shared_secret "SYS__OPENAI_API_KEY" "${AI_OPENAI_KEY}"
      [[ -n "${AI_ANTHROPIC_KEY}" ]] && patch_shared_secret "SYS__ANTHROPIC_API_KEY" "${AI_ANTHROPIC_KEY}"
      [[ -n "${AI_XAI_KEY}" ]] && patch_shared_secret "SYS__XAI_API_KEY" "${AI_XAI_KEY}"
      if [[ -n "${AI_OPENAI_KEY}" || -n "${AI_ANTHROPIC_KEY}" || -n "${AI_XAI_KEY}" ]]; then
        log "Stored provider API key(s) in '${SHARED_SECRETS_NAME}' for bifrost."
      else
        log "No new own-keys provider key to store (already present in '${SHARED_SECRETS_NAME}', or none captured)."
      fi
      ;;
    bedrock)
      # Preflight: verify bedrock:InvokeModel is actually usable for both
      # models Ascend is pinned to, before bifrost/straiker-ascend even
      # deploy. Confirmed live: an AWS Organizations SCP explicit deny on
      # bedrock:InvokeModel (account-wide, layered on top of an IAM role that
      # correctly allows it) surfaces identically to "model access not yet
      # granted under Bedrock > Model access" — both show up as a 403
      # AccessDeniedException, but only once a live probe run actually hits
      # it, hours into the install. An SCP applies to every principal in the
      # account, not just bifrost's own Pod-Identity role, so testing with
      # the installer's own already-authenticated credentials is an accurate
      # proxy without needing to reach into the cluster.
      require_command aws
      local bedrock_region bedrock_inference_profile model preflight_err bedrock_preflight_failed=false
      bedrock_region="$(get_metadata "bedrock_region")"
      # Pre-existing installs from before bedrock_inference_profile existed
      # have this metadata key unset - "global" matches their actual
      # long-standing behavior (the prefix used to be hardcoded to it).
      bedrock_inference_profile="$(get_metadata "bedrock_inference_profile")"
      bedrock_inference_profile="${bedrock_inference_profile:-global}"
      for model in "anthropic.claude-haiku-4-5-20251001-v1:0" "anthropic.claude-sonnet-4-6"; do
        if ! preflight_err="$(aws bedrock-runtime invoke-model \
          --region "${bedrock_region}" \
          --model-id "${bedrock_inference_profile}.${model}" \
          --body '{"anthropic_version":"bedrock-2023-05-31","max_tokens":1,"messages":[{"role":"user","content":"hi"}]}' \
          --cli-binary-format raw-in-base64-out \
          /dev/null 2>&1)"; then
          bedrock_preflight_failed=true
          echo "  [!] bedrock:InvokeModel preflight failed for '${bedrock_inference_profile}.${model}':" >&2
          echo "      ${preflight_err}" >&2
        fi
      done
      if [[ "${bedrock_preflight_failed}" == true ]]; then
        mark_phase_blocked "Bedrock preflight failed (see above) — either an AWS Organizations SCP is denying bedrock:InvokeModel for this account, one/both pinned models (anthropic.claude-haiku-4-5-20251001-v1:0, anthropic.claude-sonnet-4-6) haven't been enabled yet (open each once in the Bedrock playground; Anthropic may ask first-time accounts for a use-case form) for region '${bedrock_region}', or (if inference profile '${bedrock_inference_profile}' isn't 'global') that profile family has no endpoint for one of these models. Fix in AWS (or re-run with --ai-provider-mode bedrock to pick a different profile), then re-run this phase (--phase ai-provider-secrets --rerun-phase)."
        return
      fi
      log "Bedrock preflight OK: bedrock:InvokeModel confirmed usable for both pinned models via the '${bedrock_inference_profile}' profile in '${bedrock_region}'."

      # Pod Identity handles auth — no static keys needed. Ensure the bifrost
      # ServiceAccount exists (chart creates it on helm upgrade, but this phase
      # runs before straiker-core) so the Pod Identity association Terraform
      # already created has something to bind to.
      delete_shared_secret_key "SYS__OPENAI_API_KEY"
      delete_shared_secret_key "SYS__ANTHROPIC_API_KEY"
      delete_shared_secret_key "SYS__XAI_API_KEY"
      delete_shared_secret_key "BIFROST_API_KEY"
      kubectl create serviceaccount "${BIFROST_SERVICE_ACCOUNT}" \
        -n "${INFRA_NAMESPACE}" --dry-run=client -o yaml \
        | kubectl apply -f - >/dev/null
      kubectl annotate serviceaccount "${BIFROST_SERVICE_ACCOUNT}" -n "${INFRA_NAMESPACE}" \
        "meta.helm.sh/release-name=straiker-core" \
        "meta.helm.sh/release-namespace=${INFRA_NAMESPACE}" \
        --overwrite >/dev/null
      kubectl label serviceaccount "${BIFROST_SERVICE_ACCOUNT}" -n "${INFRA_NAMESPACE}" \
        "app.kubernetes.io/managed-by=Helm" \
        --overwrite >/dev/null
      log "Bedrock mode: cleared non-bedrock provider keys and prepared ServiceAccount '${BIFROST_SERVICE_ACCOUNT}' for Pod Identity."
      ;;
    trial-key)
      if [[ -n "${AI_TRIAL_VIRTUAL_KEY}" ]]; then
        patch_shared_secret "BIFROST_API_KEY" "${AI_TRIAL_VIRTUAL_KEY}"
        log "Stored the trial virtual key in '${SHARED_SECRETS_NAME}' for straiker-ascend."
      else
        log "No new trial virtual key to store (already present in '${SHARED_SECRETS_NAME}', or none captured)."
      fi
      ;;
    *)
      mark_phase_blocked "Unknown ai_provider_mode '${AI_PROVIDER_MODE}' in state. Remove the 'ai_provider_mode' key from ~/.straiker/install.json's metadata and re-run to be re-prompted."
      return
      ;;
  esac
}

# $1=subdomain (e.g. "straiker"). Returns "<subdomain>.<CUSTOM_ORIGIN_DOMAIN>"
# — only meaningful when EDGE_TYPE=none/alb/xalb/tailscale and a domain was
# actually captured; callers check that themselves before using this.
custom_domain_hostname() {
  local subdomain=$1
  local domain
  domain="$(get_metadata "custom_domain")"
  printf '%s.%s' "${subdomain}" "${domain}"
}

# True when this install has an SES identity (created here with --ses-domain, or the customer's own). Then the console sends its
# invitations with SES as it always has; otherwise it lets Cognito send them (INVITATION_DELIVERY=cognito, and the user pool's
# invitation template carries the console link: terraform/aws/data cognito_invite_url).
ses_configured() {
  [[ -n "$(get_metadata "ses_domain")" || -n "$(get_metadata "ses_existing_arn")" || -n "${SES_DOMAIN:-}" || -n "${SES_IDENTITY_ARN:-}" ]]
}

# --dns-mode private (see DNS_MODE's declaration). The flag wins on a first run; afterwards the remembered value. Installs that
# predate the flag have no remembered value and read as public, so nothing changes for them.
dns_private() {
  [[ "${DNS_MODE:-$(get_metadata "dns_mode")}" == "private" ]]
}

# connect always runs; its email delivery (Amazon SES) is on unless --dns-mode private: a private DNS zone cannot own an SES
# sending identity, so a private install gets no SES send grant and no connect From address (email destinations and the
# Straiker email system channel are unavailable; Slack/Teams and the connection registry are unaffected). Cognito's own mail
# (--ses-*) is separate and unchanged.
connect_ses_enabled() {
  ! dns_private
}

# How the private zone is provided: create (new zone, attached to the cluster's VPC), existing (a zone of this account is
# associated with it), or external (the zone belongs to someone else, in another account or another DNS system: the installer
# prints the records and the association commands). Empty outside private mode.
private_zone_mode() {
  dns_private || return 0
  get_metadata "private_zone_mode"
}

# The hostnames this install serves in private mode: what the certificate must cover and what the records name: the console and
# Ascend (edge ingress) and api (the platform api-gateway's own internal load balancer). Defend has no hostname of its own.
private_dns_hosts() {
  local h
  for h in straiker straiker-ascend; do
    custom_domain_hostname "${h}"
    printf '\n'
  done
  # The platform api-gateway (SDKs, agents) is served at api.<domain> on its own internal load balancer, unless it is switched off.
  if [[ "${GATEWAY_EXPOSURE:-$(get_metadata "gateway_exposure")}" != "none" ]]; then
    local gw; gw="${GATEWAY_DOMAIN:-$(get_metadata "gateway_domain")}"
    if [[ -n "${gw}" ]]; then printf '%s\n' "${gw}"; else custom_domain_hostname api; printf '\n'; fi
  fi
}

# The Skywalker bridge receiver's host name (--pathfinder): served by its own internal NLB and its own certificate, so it is not one of
# private_dns_hosts (the console's certificate does not have to cover it). Empty until the bridge is installed with a name.
private_dns_bridge_host() {
  [[ -n "$(get_metadata "bridge_nlb_hostname")" ]] || return 0
  get_metadata "bridge_domain"
}

# Application layer — frontend/bifrost/dex/caddy (charts/straiker-core,
# a standalone chart). Runs after straiker-system since frontend connects
# to that chart's postgres/opensearch directly (see straiker-core's
# global.infraNamespace default).
phase_straiker_core() {
  require_command helm
  require_command kubectl

  # Precondition, not just ordering: frontend connects straight to
  # straiker-system's postgres/opensearch, so a straiker-system that
  # merely ran earlier isn't enough — it must currently be healthy. Checking
  # the live release status here (rather than trusting this phase's own
  # recorded state, which can go stale if a prior run died mid-phase without
  # a chance to update it) catches a straiker-system that failed, was
  # never actually installed, or was torn down since.
  local infra_status
  infra_status="$(helm status "${INFRA_RELEASE}" -n "${INFRA_NAMESPACE}" -o json 2>/dev/null \
    | python3 -c 'import json,sys; print(json.load(sys.stdin).get("info",{}).get("status",""))' 2>/dev/null || true)"
  if [[ "${infra_status}" != "deployed" ]]; then
    mark_phase_blocked "Release '${INFRA_RELEASE}' in namespace '${INFRA_NAMESPACE}' is not healthy (status: '${infra_status:-not installed}'). straiker-core needs its postgres/opensearch — fix and re-run 'straiker-system' first (--phase straiker-system --rerun-phase)."
    return
  fi

  require_file_inputs "${VALUES_FILES[@]+"${VALUES_FILES[@]}"}"
  ensure_k8s_ready_for_charts || return

  # The console is the SaaS build: its records are in DynamoDB (aws-data) and its sign-in is Cognito with the SaaS triggers
  # (phase cognito-triggers adds the role and straikerId claims the console requires). Without them no one can sign in.
  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    mark_phase_blocked "The console needs AWS (DynamoDB and Cognito); this installer cannot run it on GKE."
    return
  fi
  if [[ "${DATA_LAYER}" != "true" ]]; then
    mark_phase_blocked "The console needs the AWS data layer (DynamoDB tables, Cognito): run with --data-layer (scripts/install-data-layer.sh)."
    return
  fi
  if ! saas_auth_on && ! identity_keycloak; then
    mark_phase_blocked "The console signs in through Cognito with the SaaS triggers: add --saas-auth (and --cognito-lambda-zip <foundation lambda.zip>), or sign in with Keycloak (--identity keycloak)."
    return
  fi

  ensure_straiker_chart_repo "${APP_CHART_NAME}"

  local cmd=(
    helm upgrade --install "${APP_RELEASE}" "$(chart_ref "${APP_CHART_NAME}")"
    --namespace "${INFRA_NAMESPACE}"
    --create-namespace
    --wait
    --timeout "${HELM_TIMEOUT}"
  )

  if [[ -n "${CHART_VERSION}" ]]; then
    cmd+=(--version "${CHART_VERSION}")
  fi

  # aws-artifacts/artifacts-sync (both mandatory, run earlier) always provision
  # and populate the ECR mirror — bifrost/frontend/dex/caddy all need
  # this, same as straiker-system. straiker-core is a standalone chart
  # (not a subchart), so these are just its own top-level values — no
  # "straiker-core." prefix needed.
  local ecr_registry
  ecr_registry="$(get_metadata "ecr_registry")"
  if [[ -n "${ecr_registry}" ]]; then
    local ecr_registry_prefixed="$(docker_registry_with_prefix "${ecr_registry}")"
    log "Pointing global.dockerRegistry at the ECR mirror (${ecr_registry_prefixed})."
    cmd+=(--set "global.dockerRegistry=${ecr_registry_prefixed}")
  fi

  # Matches charts/straiker-system's own namespace (both default to
  # INFRA_NAMESPACE) — override both together if that chart is ever installed
  # somewhere else.
  cmd+=(--set "global.infraNamespace=${INFRA_NAMESPACE}")

  # straiker-frontend is a subchart of straiker-core — overriding its values
  # from the parent release needs the "<subchart-name>." prefix (unlike
  # global.* above); a bare "frontend.internalApiKey...=" would silently
  # create an unused top-level key instead.
  # Always: a mirrored image that is replaced under the same tag (the multi-arch fix) must be re-pulled, not served from a node's cache.
  cmd+=(--set "straiker-bifrost.image.pullPolicy=Always")
  # --bifrost-postgres: Bifrost's config store and request logs in its Postgres database (Aurora; the "ascend" cluster in the split layout).
  [[ "${BIFROST_POSTGRES}" == true ]] && set_metadata "bifrost_postgres" "true"
  if [[ "$(get_metadata "bifrost_postgres")" == "true" && "${DATA_LAYER}" == "true" ]]; then
    local bifrost_db_host
    bifrost_db_host="$(get_metadata "aurora_endpoint")"
    [[ "$(get_metadata "aurora_layout")" == "split" && -n "$(get_metadata "aurora_ascend_endpoint")" ]] && bifrost_db_host="$(get_metadata "aurora_ascend_endpoint")"
    cmd+=(--set "straiker-bifrost.db.enabled=true" --set-string "straiker-bifrost.db.host=${bifrost_db_host}"
      --set "straiker-bifrost.db.port=$(get_metadata "aurora_port")")
  fi
  # HA: the console autoscales from 2 (needs the metrics API), the LLM gateway runs 2.
  if production_sizing; then
    cmd+=(--set "straiker-frontend.frontend.hpa.enabled=true" --set "straiker-frontend.frontend.hpa.minReplicas=2"
      --set "straiker-frontend.frontend.hpa.maxReplicas=4" --set "straiker-bifrost.replicaCount=2")
  fi
  cmd+=(--set "straiker-frontend.frontend.internalApiKey.secretName=${SHARED_SECRETS_NAME}")
  cmd+=(--set "straiker-frontend.frontend.internalApiKey.secretKey=INTERNAL_API_KEY")

  # dex's staticPasswords hash has to be baked into its rendered ConfigMap
  # (there's no secretKeyRef-style indirection for a value embedded inside a
  # ConfigMap's config.yaml blob) — generated once by phase_shared_secrets,
  # read back out of the shared secret here. Only the hash crosses into
  # `helm get values`/release history, never the plaintext.
  local bootstrap_password_hash
  bootstrap_password_hash="$(kubectl get secret "${SHARED_SECRETS_NAME}" -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.BOOTSTRAP_ADMIN_PASSWORD_HASH}' 2>/dev/null | base64 -d || true)"
  if [[ -z "${bootstrap_password_hash}" ]]; then
    mark_phase_blocked "Missing BOOTSTRAP_ADMIN_PASSWORD_HASH in '${SHARED_SECRETS_NAME}' — fix and re-run 'shared-secrets' first (--phase shared-secrets --rerun-phase)."
    return
  fi
  cmd+=(--set-string "straiker-frontend.dex.staticAdminPasswordHash=${bootstrap_password_hash}")

  # The console's ARGUS_ENDPOINT stays unset (the chart then omits the variable), as in the SaaS regions that have no Argus v1: Saige, the
  # Argus line of /health/detailed and attachment downloads (all of which called the v1 API) are off.
  # The platform API gateway (phase platform-services) and the flags that switch the console to it. Frontends older than
  # the FEATURE_FLAG_OVERRIDES change ignore the flags; PUBLIC_API_GATEWAY is read by every build.
  if [[ " ${PLATFORM_SERVICES} " == *" api-gateway "* ]]; then
    cmd+=(--set-string "straiker-frontend.frontend.apiGatewayUrl=http://api-gateway.${INFRA_NAMESPACE}.svc.cluster.local:443")
    # The platform-API views send the console's session to the gateway as the bearer token: on only when the gateway
    # accepts it (gateway_accepts_console_session); otherwise sign-in would end in a 401 and the old Defend page stays.
    if gateway_accepts_console_session; then
      cmd+=(--set "straiker-frontend.frontend.featureFlags.defend-platform-api-overview=true")
      # Controls reads its catalog from Argus v3 (registry -> gateway -> /internal/argus/v3).
      cmd+=(--set "straiker-frontend.frontend.featureFlags.control-policies=true")
      # Controls "Who": naming users (employee-user-controls) and picking groups from connected directories (connectors).
      # Without them the editor shows a disabled "Add group / Add exception" stub.
      cmd+=(--set "straiker-frontend.frontend.featureFlags.employee-user-controls=true")
      cmd+=(--set "straiker-frontend.frontend.featureFlags.connectors=true")
    else
      cmd+=(--set "straiker-frontend.frontend.featureFlags.defend-platform-api-overview=false")
      cmd+=(--set "straiker-frontend.frontend.featureFlags.control-policies=false")
      cmd+=(--set "straiker-frontend.frontend.featureFlags.employee-user-controls=false")
      cmd+=(--set "straiker-frontend.frontend.featureFlags.connectors=false")
    fi
    # ascend-only hides Defend: on only when Ascend is the sole product.
    if [[ ",${PRODUCTS_OPT}," == *",defend,"* ]]; then
      cmd+=(--set "straiker-frontend.frontend.featureFlags.ascend-only=false")
    else
      cmd+=(--set "straiker-frontend.frontend.featureFlags.ascend-only=true")
    fi
  fi

  # --data-layer: frontend's platform DB is Aurora (not straiker-system's postgres). Password
  # comes from straiker-data's DSN Secret; Aurora requires TLS (the DSNs use sslmode=require).
  if [[ "${DATA_LAYER}" == "true" ]]; then
    local aurora_host
    aurora_host="$(get_metadata "aurora_endpoint")"
    if [[ -z "${aurora_host}" ]]; then
      mark_phase_blocked "No aurora_endpoint in install state. Run phase 'aws-data' first."
      return
    fi
    local os_endpoint os_secret
    os_endpoint="$(get_metadata "opensearch_endpoint")"
    os_secret="$(get_metadata "opensearch_secret_name")"
    if [[ -n "${os_endpoint}" && -n "${os_secret}" ]]; then
      ensure_opensearch_credentials_secret "${os_secret}" || return
      cmd+=(
        --set-string "straiker-frontend.frontend.opensearch.url=https://${os_endpoint}"
        --set-string "straiker-frontend.frontend.opensearch.credentialsSecret=opensearch-credentials"
      )
    fi
    cmd+=(
      --set "straiker-frontend.frontend.serviceAccount.create=true"
      --set-string "straiker-frontend.frontend.saasBackends.region=${AWS_REGION}"
      --set-string "straiker-frontend.frontend.saasBackends.dynamodbTable=$(get_metadata "saas_dynamodb_table_name")"
      --set-string "straiker-frontend.frontend.saasBackends.dynamodbGuardrailsTable=$(get_metadata "saas_dynamodb_guardrails_table_name")"
      --set-string "straiker-frontend.frontend.saasBackends.auditLogsStream=$(get_metadata "saas_audit_logs_stream")"
      --set-string "straiker-frontend.frontend.saasBackends.artifactsBucket=$(get_metadata "artifacts_bucket")"
    )
    sync_console_artifacts
    local cg_secret cg_email
    cg_secret="$(get_metadata "cognito_secret_name")"
    if identity_keycloak; then
      # Keycloak (phase identity) is the console's OIDC provider. The browser goes to <origin>/auth (through the edge); the
      # console calls the token and JWKS endpoints in-cluster. Only email and expiry come from the token: the role and the
      # organization are the console's own records (first admin seeded below; SSO and LDAP users are created on first
      # sign-in as viewers, limited to the allowed domains). Keycloak shows its own sign-in page: email and password, the
      # customer's provider as a button, "Forgot password?" with SMTP.
      local kc_issuer kc_internal
      kc_issuer="$(get_metadata "keycloak_issuer")"
      if [[ -z "${kc_issuer}" ]]; then
        mark_phase_blocked "Keycloak is not set up yet: run phase identity first (--phase identity)."
        return
      fi
      cg_email="${ADMIN_EMAIL:-$(get_metadata "admin_email")}"
      kc_internal="http://keycloak.${INFRA_NAMESPACE}.svc.cluster.local:8080/auth/realms/straiker/protocol/openid-connect"
      seed_console_dynamodb "$(get_metadata "saas_dynamodb_table_name")" "${cg_email}" \
        "${STRAIKER_CUSTOMER_NAME:-$(get_metadata "straiker_customer_name")}" || return
      local kc_domains="${cg_email#*@}"
      [[ -n "$(get_metadata "sso_domains")" ]] && kc_domains="$(get_metadata "sso_domains"),${kc_domains}"
      cmd+=(
        --set "straiker-frontend.dex.enabled=false"
        --set "straiker-frontend.frontend.serviceAccount.create=true"
        --set-string "straiker-frontend.frontend.oidc.issuer=${kc_issuer}"
        --set-string "straiker-frontend.frontend.oidc.clientId=straiker-console"
        --set-string "straiker-frontend.frontend.oidc.clientSecretSecret.name=straiker-identity"
        --set-string "straiker-frontend.frontend.oidc.clientSecretSecret.key=CONSOLE_CLIENT_SECRET"
        --set-string "straiker-frontend.frontend.oidc.authorizationEndpoint=${kc_issuer}/protocol/openid-connect/auth"
        --set-string "straiker-frontend.frontend.oidc.tokenEndpoint=${kc_internal}/token"
        --set-string "straiker-frontend.frontend.oidc.jwksUri=${kc_internal}/certs"
        --set-string "straiker-frontend.frontend.oidc.displayName=Sign in"
        --set "straiker-frontend.frontend.oidc.autoProvision=true"
        --set-string "straiker-frontend.frontend.oidc.defaultRole=viewer"
        --set-string "straiker-frontend.frontend.oidc.allowedDomains=${kc_domains//,/\\,}"
        --set-string "straiker-frontend.frontend.bootstrap.adminEmail=${cg_email}"
        # Hides the bundled Dex's "local admin" button and the console's own Cognito email form: Keycloak's page has both.
        --set-string "straiker-frontend.frontend.bootstrap.disablePasswordLogin=true"
      )
      # Console invitations: no SES identity = the console sends nothing itself (Keycloak's SMTP does the password links).
      local ses_from
      ses_from="$(get_metadata "ses_sender")"
      [[ -n "${ses_from}" ]] && cmd+=(--set-string "straiker-frontend.frontend.email.sourceEmail=Straiker <${ses_from}>")
    elif [[ -n "${cg_secret}" ]]; then
      cg_email="${ADMIN_EMAIL:-$(get_metadata "admin_email")}"
      if [[ -z "${cg_email}" ]]; then
        mark_phase_blocked "Cognito is the login: pass --admin-email <address> (the first admin; remembered in install state)."
        return
      fi
      set_metadata "admin_email" "${cg_email}"
      ensure_cognito_oidc_secret "${cg_secret}" || return
      ensure_cognito_admin_user "${cg_email}" || return
      seed_console_dynamodb "$(get_metadata "saas_dynamodb_table_name")" "${cg_email}" \
        "${STRAIKER_CUSTOMER_NAME:-$(get_metadata "straiker_customer_name")}" || return
      cmd+=(
        --set "straiker-frontend.dex.enabled=false"
        --set "straiker-frontend.frontend.serviceAccount.create=true"
        --set-string "straiker-frontend.frontend.oidc.issuer=$(get_metadata "cognito_issuer")"
        --set-string "straiker-frontend.frontend.oidc.clientId=$(get_metadata "cognito_client_id")"
        --set-string "straiker-frontend.frontend.oidc.clientSecretSecret.name=cognito-oidc"
        --set-string "straiker-frontend.frontend.oidc.displayName=Sign in"
        --set-string "straiker-frontend.frontend.oidc.emailIdp=COGNITO"
        --set-string "straiker-frontend.frontend.cognito.userPoolId=$(get_metadata "cognito_pool_id")"
        --set-string "straiker-frontend.frontend.cognito.clientId=$(get_metadata "cognito_client_id")"
        --set-string "straiker-frontend.frontend.cognito.domain=$(get_metadata "cognito_saml_acs_url" | sed 's|/saml2/idpresponse$||')"
        --set-string "straiker-frontend.frontend.bootstrap.adminEmail=${cg_email}"
        --set-string "straiker-frontend.frontend.bootstrap.disablePasswordLogin=true"
      )
      # Invitation emails come from the customer's SES sender, not Straiker's own domain (which this account cannot send from).
      local ses_from
      ses_from="$(get_metadata "ses_sender")"
      [[ -n "${ses_from}" ]] && cmd+=(--set-string "straiker-frontend.frontend.email.sourceEmail=Straiker <${ses_from}>")
      # No SES identity at all: the console must not try SES (its own default sender is only valid in Straiker's account);
      # Cognito sends the invitations from the user pool (default sender, 50 a day, or whatever the pool is given).
      ses_configured || cmd+=(--set-string "straiker-frontend.frontend.email.invitationDelivery=cognito")
      # "Sign in with SSO": the customer's provider (federated into the pool). Its users are created as viewers on
      # first sign-in, limited to the allowed email domains plus the first admin's own domain.
      local sso_name sso_domains
      sso_name="$(get_metadata "sso_name")"
      if [[ -n "${sso_name}" ]]; then
        sso_domains="$(get_metadata "sso_domains"),${cg_email#*@}"
        cmd+=(
          --set-string "straiker-frontend.frontend.oidc.ssoIdp=${sso_name}"
          --set "straiker-frontend.frontend.oidc.autoProvision=true"
          --set-string "straiker-frontend.frontend.oidc.defaultRole=viewer"
          --set-string "straiker-frontend.frontend.oidc.allowedDomains=${sso_domains//,/\\,}"
        )
      else
        cmd+=(--set "straiker-frontend.frontend.oidc.autoProvision=false")
      fi
    fi
    ensure_synced_secret frontend-session-source "${CLUSTER_NAME}/frontend/auth" straiker-frontend-auth "%s" \
      "SESSION_SIGNING_KEY" || return
    cmd+=(--set-string "straiker-frontend.sessionKeySecret=frontend-session-source")
    cmd+=(
      --set-string "straiker-frontend.frontend.db.host=${aurora_host}"
      --set "straiker-frontend.frontend.db.port=$(get_metadata "aurora_port")"
      --set "straiker-frontend.frontend.db.sslMode=require"
      --set "straiker-frontend.frontend.db.rdsCaBundle=true"
      --set "straiker-frontend.frontend.db.passwordSecret.name=straiker-db-dsn"
      --set "straiker-frontend.frontend.db.name=frontend"
      --set "straiker-frontend.frontend.db.user=frontend"
      --set "straiker-frontend.frontend.db.passwordSecret.key=PASSWORD_frontend"
    )
  fi

  # The customer's own CA (--ca-bundle-file): the frontend pod trusts it on top of the public CAs.
  local customer_ca
  customer_ca="$(customer_ca_file)"
  if [[ -n "${customer_ca}" ]]; then
    cmd+=(--set-file "straiker-frontend.frontend.customCa.pem=${customer_ca}")
  fi

  # Same reasoning for 'ascend' — charts/straiker-ascend's control-plane
  # Service (frontend calls this to start/pause/stream assessment runs).
  # IRIS_ADMIN_API_KEY is unconditional like internalApiKey above (it's
  # generated in phase_shared_secrets regardless of product selection), only
  # the endpoint is gated.
  cmd+=(--set "straiker-frontend.frontend.irisControlPlaneAdminApiKey.secretName=${SHARED_SECRETS_NAME}")
  cmd+=(--set "straiker-frontend.frontend.irisControlPlaneAdminApiKey.secretKey=IRIS_ADMIN_API_KEY")
  if [[ ",${PRODUCTS_OPT}," == *",ascend,"* ]]; then
    cmd+=(--set "straiker-frontend.frontend.irisControlPlaneAdminEndpoint=http://${ASCEND_RELEASE}-control-plane.${INFRA_NAMESPACE}.svc.cluster.local")
  fi

  # EDGE_TYPE=none/alb/xalb/tailscale + a captured CUSTOM_ORIGIN_DOMAIN:
  # frontend.origin/irisControlPlanePublicEndpoint otherwise default to the
  # Caddy-style https://<subdomain>.<appDomain>:<port> formula (see
  # straiker-frontend's _helpers.tpl), which doesn't match a
  # custom-domain-served hostname — Dex's issuer + redirect-URI allowlist
  # are derived from frontend.origin, so this has to be exactly right or
  # OIDC login loops. See CUSTOM_ORIGIN_DOMAIN's declaration. Identical
  # across alb/xalb/tailscale — alb.domain/xalb.domain/tailscale.domain
  # (see phase_straiker_edge) are all the exact same value, just also
  # driving charts/straiker-edge's Ingress/Certificate instead of being left
  # for the customer's own ingress to match (EDGE_TYPE=none).
  if [[ "${EDGE_TYPE}" == "none" || "${EDGE_TYPE}" == "alb" || "${EDGE_TYPE}" == "xalb" || "${EDGE_TYPE}" == "tailscale" ]]; then
    local custom_domain
    custom_domain="$(get_metadata "custom_domain")"
    if [[ -n "${custom_domain}" ]]; then
      cmd+=(--set "straiker-frontend.frontend.origin=https://$(custom_domain_hostname straiker)")
      if [[ ",${PRODUCTS_OPT}," == *",ascend,"* ]]; then
        cmd+=(--set "straiker-frontend.frontend.irisControlPlanePublicEndpoint=https://$(custom_domain_hostname straiker-ascend)")
      fi
    elif [[ "${EDGE_TYPE}" == "alb" || "${EDGE_TYPE}" == "xalb" || "${EDGE_TYPE}" == "tailscale" ]]; then
      mark_phase_blocked "Missing custom_domain from install state. Re-run with --edge-type ${EDGE_TYPE} so it's captured."
      return
    fi
  fi

  # AI provider mode (see AI_PROVIDER_MODE's declaration + phase_ai_provider_secrets).
  # bedrock needs its region set explicitly on bifrost's own subchart values.
  # own-keys needs no extra bifrost values — its provider keys are already in
  # straiker-secrets, which bifrost's chart reads unconditionally either way.
  # trial-key needs no bifrost changes at all — it bypasses this in-cluster
  # bifrost entirely via straiker-ascend's own bifrost.baseUrl override,
  # wired in phase_straiker_ascend instead.
  if [[ "${AI_PROVIDER_MODE}" == "bedrock" ]]; then
    local bedrock_region
    bedrock_region="$(get_metadata "bedrock_region")"
    if [[ -n "${bedrock_region}" ]]; then
      cmd+=(--set "straiker-bifrost.bedrock.region=${bedrock_region}")
    fi
    # Pod Identity — no static keys; tell bifrost chart to skip injecting them.
    cmd+=(--set "straiker-bifrost.bedrock.podIdentity=true")
  fi

  local values_file
  for values_file in "${VALUES_FILES[@]+"${VALUES_FILES[@]}"}"; do
    cmd+=(-f "${values_file}")
  done
  "${cmd[@]}" || return
  if gateway_accepts_console_session && helm status foundation -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then
    ensure_platform_tenant || return
  fi
}

# The console's platform-API views read the organization's record from foundation (tenant_directory, keyed by straiker_id);
# without it the console shows "no tenant record was found for your organization". SaaS creates the record when a tenant
# is onboarded (operator API). On-prem there is one organization: the console's first customers row (getOnpremStraikerId),
# created by the console's bootstrap in this phase. Copy its id into foundation's directory (named after the customer),
# once; an existing record is left as it is. Runs in-cluster with the same postgres image as the data checks.
ensure_platform_tenant() {
  local ecr_registry registry_prefixed aurora_host pg_port name overrides result
  ecr_registry="$(get_metadata "ecr_registry")"
  registry_prefixed="$(docker_registry_with_prefix "${ecr_registry}")"
  aurora_host="$(get_metadata "aurora_endpoint")"
  pg_port="$(get_metadata "aurora_port")"
  name="${STRAIKER_CUSTOMER_NAME:-$(get_metadata "straiker_customer_name")}"
  name="${name:-Straiker}"
  # One pod: read the console's tenant id (frontend DB, frontend role), upsert it into foundation's directory (foundation
  # DSN). Values reach psql as variables (-v), never spliced into the SQL text.
  local script
  script="$(cat <<'SCRIPT'
set -e
sid=$(psql "host=$PGHOST port=$PGPORT dbname=frontend user=frontend sslmode=require" -tAc "select min(id) from customers")
[ -n "$sid" ] || { echo "NO_CUSTOMER"; exit 0; }
psql "$FOUNDATION_DATABASE_CONNECTION_STRING" -v ON_ERROR_STOP=1 -v sid="$sid" -v name="$TENANT_NAME" -tA <<"SQL"
insert into tenant_directory (straiker_id, name) values (:sid, :'name') on conflict (straiker_id) do nothing;
select setval(pg_get_serial_sequence('tenant_directory', 'straiker_id'), greatest((select max(straiker_id) from tenant_directory), 1));
select 'TENANT ' || straiker_id || ' ' || name from tenant_directory where straiker_id = :sid;
SQL
SCRIPT
)"
  overrides="$(SCRIPT="${script}" REG="${registry_prefixed}" HOST="${aurora_host}" PORT="${pg_port:-5432}" NAME="${name}" python3 -c '
import json, os
env = [
    {"name": "PGHOST", "value": os.environ["HOST"]},
    {"name": "PGPORT", "value": os.environ["PORT"]},
    {"name": "TENANT_NAME", "value": os.environ["NAME"]},
    {"name": "PGPASSWORD", "valueFrom": {"secretKeyRef": {"name": "straiker-db-dsn", "key": "PASSWORD_frontend"}}},
    {"name": "FOUNDATION_DATABASE_CONNECTION_STRING",
     "valueFrom": {"secretKeyRef": {"name": "platform-secret", "key": "FOUNDATION_DATABASE_CONNECTION_STRING"}}},
]
print(json.dumps({"spec": {"containers": [{"name": "platform-tenant", "image": os.environ["REG"] + "/library/postgres:16-alpine",
    "stdin": True, "command": ["/bin/sh", "-c", os.environ["SCRIPT"]], "env": env}]}}))')"
  kubectl delete pod platform-tenant -n "${INFRA_NAMESPACE}" --ignore-not-found >/dev/null 2>&1 || true
  result="$(probe_run platform-tenant -n "${INFRA_NAMESPACE}" --image="${registry_prefixed}/library/postgres:16-alpine" \
    --restart=Never --rm -i --quiet --overrides="${overrides}" </dev/null 2>&1 || true)"
  if printf '%s\n' "${result}" | grep -q '^TENANT '; then
    log "Platform tenant record: $(printf '%s\n' "${result}" | grep '^TENANT ' | head -1 | cut -d' ' -f2-)"
  elif printf '%s\n' "${result}" | grep -q 'NO_CUSTOMER'; then
    log "WARNING: the console has no organization yet (customers table empty); re-run phase straiker-core after its bootstrap."
  else
    mark_phase_blocked "Could not create the platform tenant record in foundation: ${result}"
    return 1
  fi
}

# --inference-profile / --inference-mode: flag > remembered in install state > default.
inference_profile() {
  local v="${INFERENCE_PROFILE:-$(get_metadata "inference_profile")}"
  printf '%s' "${v:-production}"
}
inference_mode() {
  local v="${INFERENCE_MODE:-$(get_metadata "inference_mode")}"
  printf '%s' "${v:-vllm}"
}
# --gpu-fleet: flag > remembered > per-model for an install whose inference phase already ran (it keeps the nodes it has;
# switch it explicitly) > p4d.
gpu_fleet() {
  local v="${GPU_FLEET:-$(get_metadata "gpu_fleet")}"
  if [[ -z "${v}" && "$(get_phase_status "straiker-inference")" == "done" ]]; then
    v="per-model"
  fi
  printf '%s' "${v:-p4d}"
}
# --gpu-instance-type: flag > remembered > p4d.24xlarge. Only meaningful when gpu_fleet is "p4d" (packed).
# It may be a comma-separated list of types with the same GPU count (e.g. g6e.4xlarge,g6e.2xlarge,g6e.xlarge: capacity is per
# instance type, so Karpenter may use whichever has capacity). gpu_instance_type is the FIRST (the planning/quota/price basis,
# list the largest first); gpu_instance_types is the whole list.
gpu_instance_types() {
  local v="${GPU_INSTANCE_TYPE:-$(get_metadata "gpu_instance_type")}"
  printf '%s' "${v:-${P4D_INSTANCE_TYPE}}"
}
gpu_instance_type() {
  local v
  v="$(gpu_instance_types)"
  printf '%s' "${v%%,*}"
}
# GPU count, vCPU count, and quota family for a packed-fleet instance type. Sets GPU_SPEC_GPUS/_VCPUS/_QUOTA_CODE/_QUOTA_NAME/
# _FAMILY_RE as globals (bash 3.2 has no local-by-reference). Must stay in sync with scripts/gpu_planner.py's INSTANCE_GPUS
# (the GPU count) — both read from AWS's own published instance specs. Unknown type: caller's mark_phase_blocked, not here.
gpu_instance_spec() {
  local itype=$1
  case "${itype}" in
    p4d.24xlarge | p4de.24xlarge) GPU_SPEC_GPUS=8 GPU_SPEC_VCPUS=96 GPU_SPEC_MEM_GIB=1152 ;;
    p5.48xlarge) GPU_SPEC_GPUS=8 GPU_SPEC_VCPUS=192 GPU_SPEC_MEM_GIB=2048 ;;
    g6e.xlarge) GPU_SPEC_GPUS=1 GPU_SPEC_VCPUS=4 GPU_SPEC_MEM_GIB=32 ;;
    g6e.2xlarge) GPU_SPEC_GPUS=1 GPU_SPEC_VCPUS=8 GPU_SPEC_MEM_GIB=64 ;;
    g6e.4xlarge) GPU_SPEC_GPUS=1 GPU_SPEC_VCPUS=16 GPU_SPEC_MEM_GIB=128 ;; # one L40S per node: 10 nodes for the fleet, far easier to get than a 12xlarge
    g6e.8xlarge) GPU_SPEC_GPUS=1 GPU_SPEC_VCPUS=32 GPU_SPEC_MEM_GIB=256 ;;
    g6e.16xlarge) GPU_SPEC_GPUS=1 GPU_SPEC_VCPUS=64 GPU_SPEC_MEM_GIB=512 ;;
    g6e.12xlarge) GPU_SPEC_GPUS=4 GPU_SPEC_VCPUS=48 GPU_SPEC_MEM_GIB=384 ;;
    g6e.48xlarge) GPU_SPEC_GPUS=8 GPU_SPEC_VCPUS=192 GPU_SPEC_MEM_GIB=1536 ;;
    g5.48xlarge | g6.48xlarge) GPU_SPEC_GPUS=8 GPU_SPEC_VCPUS=192 GPU_SPEC_MEM_GIB=768 ;;
    *) return 1 ;;
  esac
  case "${itype}" in
    p4d.* | p4de.* | p5.*) GPU_SPEC_QUOTA_CODE="${P_VCPU_QUOTA_CODE}" GPU_SPEC_QUOTA_NAME="Running On-Demand P instances" GPU_SPEC_FAMILY_RE='^p[0-9]' ;;
    *) GPU_SPEC_QUOTA_CODE="${GPU_VCPU_QUOTA_CODE}" GPU_SPEC_QUOTA_NAME="Running On-Demand G and VT instances" GPU_SPEC_FAMILY_RE='^(g|vt)[0-9]' ;;
  esac
}
# Per-pod CPU/memory requests that fit EVERY type in --gpu-instance-type. The chart asks 8 vCPU / 32 GiB per model server, which
# a g6e.xlarge (4 vCPU, 32 GiB) or g6e.2xlarge (8 vCPU, minus system daemons) can never offer: Karpenter would silently skip those
# sizes. So size the request to the smallest listed type (one server per GPU: node vCPU minus 1 for the node's daemons, memory at
# 75%), and only ever LOWER the chart's value. Prints "cpu mem" (e.g. "3 24") or nothing when no lowering is needed.
gpu_pod_requests_for_types() {
  local t min_cpu=999 min_mem=99999 c m
  for t in $(gpu_instance_types | tr ',' ' '); do
    gpu_instance_spec "${t}" || continue
    c=$(( (GPU_SPEC_VCPUS - 1) / GPU_SPEC_GPUS ))
    m=$(( GPU_SPEC_MEM_GIB * 3 / 4 / GPU_SPEC_GPUS ))
    (( c < min_cpu )) && min_cpu=${c}
    (( m < min_mem )) && min_mem=${m}
  done
  (( min_cpu < 8 || min_mem < 32 )) || return 0
  (( min_cpu < 8 )) || min_cpu=8
  (( min_mem < 32 )) || min_mem=32
  echo "${min_cpu} ${min_mem}"
}
# charts/straiker-inference's gpuProfiles key for a packed-fleet instance type (its nodeSelector is keyed by EC2
# instance-family, not type): p4d.24xlarge's own "p4d" profile is tuned for it (A100 40GB, bf16, 32768 context); the
# others map to the closest existing profile (reasonable, not individually tuned) until the chart gets one of its own.
gpu_chart_profile_for_instance_type() {
  case "$1" in
    p4d.* | p4de.* | p5.*) printf 'p4d' ;;
    g6e.*) printf 'g6e' ;;
    g5.*) printf 'g5' ;;
    g6.*) printf 'l4' ;; # matches the chart's existing g6->L4 mapping (GKE's accelerator label never matches an EKS node)
    *) printf 'p4d' ;;
  esac
}
# GPU nodes the packed fleet needs for N model servers (one per GPU), on the resolved instance type.
p4d_nodes_for() {
  gpu_instance_spec "$(gpu_instance_type)" || { echo 0; return 1; }
  printf '%s' $(( ($1 + GPU_SPEC_GPUS - 1) / GPU_SPEC_GPUS ))
}

remember_inference_settings() {
  local profile mode
  profile="$(inference_profile)"
  mode="$(inference_mode)"
  case "${profile}" in production | test) ;; *)
    echo "ERROR: --inference-profile must be 'production' or 'test', got '${profile}'." >&2
    return 1
    ;;
  esac
  case "${mode}" in vllm | bedrock) ;; *)
    echo "ERROR: --inference-mode must be 'vllm' or 'bedrock', got '${mode}'." >&2
    return 1
    ;;
  esac
  local mm all_defend=" ${DEFAULT_DEFEND_MODELS} ${OPTIONAL_DEFEND_MODELS} "
  [[ -z "${ENABLE_MODELS}" ]] && ENABLE_MODELS="$(get_metadata "enable_models")"
  [[ -z "${DISABLE_MODELS}" ]] && DISABLE_MODELS="$(get_metadata "disable_models")"
  [[ "${ENABLE_MODELS}" == none ]] && ENABLE_MODELS=""
  [[ "${DISABLE_MODELS}" == none ]] && DISABLE_MODELS=""
  for mm in ${ENABLE_MODELS//,/ }; do
    if [[ " ${OPTIONAL_DEFEND_MODELS} " != *" ${mm} "* ]]; then
      echo "ERROR: --enable-models: '${mm}' is not an optional model (valid: ${OPTIONAL_DEFEND_MODELS}; the others run by default)." >&2
      return 1
    fi
  done
  for mm in ${DISABLE_MODELS//,/ }; do
    if [[ "${all_defend}" != *" ${mm} "* && "${mm}" != thanos ]]; then
      echo "ERROR: --disable-models: '${mm}' is not a known model (valid:${all_defend}thanos)." >&2
      return 1
    fi
  done
  set_metadata "enable_models" "${ENABLE_MODELS}"
  set_metadata "disable_models" "${DISABLE_MODELS}"
  if [[ -n "${INFERENCE_MODELS}" ]]; then
    local wanted known m
    known=" $(PRODUCTS_OPT="${PRODUCTS_OPT}" INFERENCE_MODELS="" inference_models_for_products | tr '\n' ' ')"
    for m in ${INFERENCE_MODELS//,/ }; do
      if [[ "${known}" != *" ${m} "* ]]; then
        echo "ERROR: --inference-models: '${m}' is not a model of the selected products (valid:${known})." >&2
        return 1
      fi
    done
    log "WARNING: --inference-models ${INFERENCE_MODELS}: only part of the fleet is deployed. For testing, never for a customer."
  fi
  local fleet max_nodes crs itype
  fleet="$(gpu_fleet)"
  max_nodes="${GPU_MAX_NODES:-$(get_metadata "gpu_max_nodes")}"
  max_nodes="${max_nodes:-4}"
  crs="${GPU_CAPACITY_RESERVATION:-$(get_metadata "gpu_capacity_reservation")}"
  itype="$(gpu_instance_type)"
  local itypes
  itypes="$(gpu_instance_types)"
  case "${fleet}" in p4d | per-model) ;; *)
    echo "ERROR: --gpu-fleet must be 'p4d' or 'per-model', got '${fleet}'." >&2
    return 1
    ;;
  esac
  if [[ ! "${max_nodes}" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: --gpu-max-nodes must be a positive whole number, got '${max_nodes}'." >&2
    return 1
  fi
  if [[ -n "${crs}" && ! "${crs}" =~ ^cr-[0-9a-f]+(,cr-[0-9a-f]+)*$ ]]; then
    echo "ERROR: --gpu-capacity-reservation takes cr-... ids, comma-separated, got '${crs}'." >&2
    return 1
  fi
  if [[ "${fleet}" == "p4d" ]] && ! gpu_instance_spec "${itype}"; then
    echo "ERROR: --gpu-instance-type '${itype}' is not a known packed-fleet type (p4d.24xlarge, p4de.24xlarge, p5.48xlarge, g6e.xlarge, g6e.2xlarge, g6e.4xlarge, g6e.8xlarge, g6e.16xlarge, g6e.12xlarge, g6e.48xlarge, g5.48xlarge, g6.48xlarge)." >&2
    return 1
  fi
  if [[ "${fleet}" == "p4d" && "${itypes}" == *,* ]]; then
    local t first_gpus
    gpu_instance_spec "${itype}"; first_gpus=${GPU_SPEC_GPUS}
    for t in ${itypes//,/ }; do
      if ! gpu_instance_spec "${t}" || [[ ${GPU_SPEC_GPUS} -ne ${first_gpus} ]]; then
        echo "ERROR: --gpu-instance-type list '${itypes}': '${t}' is unknown or has a different GPU count than '${itype}' (all must have ${first_gpus} GPU(s); list the largest first)." >&2
        return 1
      fi
    done
    gpu_instance_spec "${itype}"
    local fam
    for t in ${itypes//,/ }; do
      [[ -z "${fam:-}" || "${t%%.*}" == "${fam}" ]] || { echo "ERROR: --gpu-instance-type list '${itypes}' mixes GPU families ('${fam}' and '${t%%.*}'). The model servers are pinned to the first type's family (their GPU tier settings differ), so only sizes of ONE family can be used together, e.g. g6e.4xlarge,g6e.2xlarge,g6e.xlarge." >&2; return 1; }
      fam="${t%%.*}"
    done
  fi
  if [[ "${fleet}" == "p4d" ]] && gpu_instance_spec "${itype}"; then
    # The pool's GPU limit is max-nodes x GPUs per node. It must cover the fleet with room to double it (replicas, upgrades), or
    # pods wait forever on a limit nobody sees: 4 single-GPU nodes would cap 10 model servers at 4 GPUs.
    local fleet_servers=0 fleet_line min_nodes
    while IFS= read -r fleet_line; do [[ -n "${fleet_line}" ]] && fleet_servers=$((fleet_servers + 2)); done < <(inference_models_for_products)
    min_nodes=$(( (fleet_servers * 2 + GPU_SPEC_GPUS - 1) / GPU_SPEC_GPUS ))
    if [[ ${fleet_servers} -gt 0 && ${max_nodes} -lt ${min_nodes} ]]; then
      log "--gpu-max-nodes ${max_nodes} x ${GPU_SPEC_GPUS} GPU(s) per ${itype} node is too small for ${fleet_servers} model servers: using ${min_nodes} (room to double the fleet)."
      max_nodes="${min_nodes}"
    fi
  fi
  set_metadata "gpu_fleet" "${fleet}"
  set_metadata "gpu_instance_type" "${itypes}"
  set_metadata "gpu_max_nodes" "${max_nodes}"
  set_metadata "gpu_capacity_reservation" "${crs}"
  set_metadata "inference_profile" "${profile}"
  set_metadata "inference_mode" "${mode}"
  if [[ "${profile}" == "test" ]]; then
    log "WARNING: --inference-profile test: model servers may share GPUs and thanos may be quantized. This is for small test clusters only, never for a customer."
  fi
  if [[ "${mode}" == "bedrock" ]]; then
    log "Inference mode bedrock: no GPU model fleet is deployed (Argus v3's vision/wanda/Kev controls and Ascend's thanos are unavailable)."
  fi
}

# Number of GPU nodes (allocatable nvidia.com/gpu > 0) that run no inference-* pod.
idle_gpu_node_count() {
  local nodes_json pods_json
  nodes_json="$(mktemp)"; pods_json="$(mktemp)"
  kubectl get nodes -o json >"${nodes_json}" 2>/dev/null || echo '{"items":[]}' >"${nodes_json}"
  kubectl get pods -n "${INFRA_NAMESPACE}" -o json >"${pods_json}" 2>/dev/null || echo '{"items":[]}' >"${pods_json}"
  python3 - "${nodes_json}" "${pods_json}" <<'PY'
import json, sys
nodes = json.load(open(sys.argv[1]))["items"]
pods = json.load(open(sys.argv[2]))["items"]
busy = {p["spec"].get("nodeName") for p in pods
        if p["metadata"]["name"].startswith("inference-") and p.get("status", {}).get("phase") in ("Running", "Pending")}
gpu = [n["metadata"]["name"] for n in nodes
       if int(n.get("status", {}).get("allocatable", {}).get("nvidia.com/gpu", "0") or 0) > 0
       and not n.get("spec", {}).get("unschedulable")]
print(len([n for n in gpu if n not in busy]))
PY
  rm -f "${nodes_json}" "${pods_json}"
}

# The G/VT vCPU quota gates how many GPU nodes Karpenter can start: too low and servers sit Pending forever, so say so up front.
check_gpu_vcpu_quota() {
  local nodes=$1 needed quota used available quota_code quota_name family_re node_vcpus request
  [[ "${CLOUD_PROVIDER}" == "gke" ]] && return 0
  if [[ "$(gpu_fleet)" == "p4d" ]]; then
    gpu_instance_spec "$(gpu_instance_type)" || { mark_phase_blocked "Unknown --gpu-instance-type '$(gpu_instance_type)'."; return 1; }
    quota_code="${GPU_SPEC_QUOTA_CODE}" quota_name="${GPU_SPEC_QUOTA_NAME}" family_re="${GPU_SPEC_FAMILY_RE}" node_vcpus=${GPU_SPEC_VCPUS}
    local max_nodes
    max_nodes="$(get_metadata "gpu_max_nodes")"
    request=$(( ${max_nodes:-4} * GPU_SPEC_VCPUS ))
  else
    quota_code="${GPU_VCPU_QUOTA_CODE}" quota_name="Running On-Demand G and VT instances" family_re='^(g|vt)[0-9]' node_vcpus=${GPU_NODE_VCPUS}
    request=512
  fi
  needed=$((nodes * node_vcpus))
  if ! quota="$(aws service-quotas get-service-quota --service-code ec2 --quota-code "${quota_code}" \
      --region "${AWS_REGION}" --query 'Quota.Value' --output text 2>/dev/null)"; then
    log "WARNING: could not read the EC2 '${quota_name}' quota; ${needed} vCPUs are needed for ${nodes} GPU nodes."
    return 0
  fi
  # The quota counts every instance of those families already running in the account (older model nodes, other teams).
  used="$(aws ec2 describe-instances --region "${AWS_REGION}" --filters Name=instance-state-name,Values=pending,running \
    --query 'Reservations[].Instances[].[InstanceType,CpuOptions.CoreCount,CpuOptions.ThreadsPerCore]' --output text 2>/dev/null \
    | awk -v re="${family_re}" '$1 ~ re { n += $2 * $3 } END { print n + 0 }')"
  available="$(awk -v q="${quota}" -v u="${used:-0}" 'BEGIN { printf "%d", q - u }')"
  if [[ "${available}" -lt "${needed}" && -n "${INFERENCE_MODELS}" ]]; then
    # --inference-models is the deliberate partial test: servers that do not fit simply wait (Pending) for quota.
    log "WARNING: EC2 '${quota_name}' quota leaves ${available} of the ${needed} vCPUs the missing GPU nodes need (${used:-0} of ${quota} in use); those servers will stay Pending until the quota is raised."
    INFERENCE_NO_WAIT=true # helm must not wait for pods that cannot get a node
    return 0
  fi
  if [[ "${available}" -lt "${needed}" ]]; then
    mark_phase_blocked "EC2 quota '${quota_name}' is ${quota} vCPUs in ${AWS_REGION} and ${used:-0} are already in use, leaving ${available}; ${nodes} GPU nodes need ${needed}. Remove GPU nodes you no longer need or request an increase to ${request} vCPUs (Service Quotas, code ${quota_code}: aws service-quotas request-service-quota-increase --service-code ec2 --quota-code ${quota_code} --desired-value ${request} --region ${AWS_REGION}), then re-run this phase."
    return 1
  fi
  log "EC2 '${quota_name}' quota OK: ${available} vCPUs free of ${quota} (${used:-0} in use), ${needed} needed for ${nodes} GPU nodes."
  if [[ "$(gpu_fleet)" == "p4d" ]] && awk -v a="${available}" -v r="${request}" -v u="${used:-0}" 'BEGIN { exit !(a + u < r) }'; then
    log "WARNING: the '${quota_name}' quota (${quota} vCPUs) does not cover the pool's maximum of $(( request / node_vcpus )) $(gpu_instance_type) nodes (${request} vCPUs): the fleet runs, but cannot scale that far. Request ${request} (code ${quota_code})."
  fi
}

# The packed fleet's instance type (default p4d.24xlarge; see gpu_instance_type) is offered in some regions and AZs only.
# $1 = space-separated AZs the GPU nodes may use (empty = any AZ of the region). Blocks when none of them offers it.
check_p4d_offered() {
  local azs=$1 itype offered match="" az
  itype="$(gpu_instance_type)"
  offered="$(aws ec2 describe-instance-type-offerings --region "${AWS_REGION}" --location-type availability-zone \
    --filters "Name=instance-type,Values=${itype}" --query 'InstanceTypeOfferings[].Location' --output text 2>/dev/null || true)"
  if [[ -z "${offered}" || "${offered}" == "None" ]]; then
    mark_phase_blocked "${itype} is not offered in ${AWS_REGION}. Install in a region that has it, pass --gpu-instance-type for one that does, or use --gpu-fleet per-model."
    return 1
  fi
  if [[ -z "${azs}" ]]; then
    log "${itype} is offered in ${AWS_REGION}: $(printf '%s' "${offered}" | tr '\t' ' ')."
    return 0
  fi
  for az in ${azs}; do
    [[ " $(printf '%s' "${offered}" | tr '\t' ' ') " == *" ${az} "* ]] && match+="${az} "
  done
  if [[ -z "${match}" ]]; then
    mark_phase_blocked "${itype} is not offered in the AZs the GPU nodes may use (${azs}); it is offered in: $(printf '%s' "${offered}" | tr '\t' ' '). Use --provision-strategy ha (more AZs) or subnets in one of those AZs."
    return 1
  fi
  # HA puts one replica of each model in each zone (strict spread): a zone without this type leaves those replicas Pending.
  if ha_enabled && [[ "$(echo ${match})" != "$(echo ${azs})" ]]; then
    local missing="" z
    for z in ${azs}; do [[ " ${match} " == *" ${z} "* ]] || missing+="${z} "; done
    mark_phase_blocked "${itype} is not offered in ${missing% } but HA runs a replica of each model in every zone of the GPU nodes (${azs}). Use private subnets only in zones that offer it ($(printf '%s' "${offered}" | tr '\t' ' ')), or --provision-strategy min."
    return 1
  fi
  log "${itype} is offered in the GPU nodes' AZs: ${match}"
}

# High availability (--provision-strategy ha|max): services run 2 replicas spread over zones instead of the on-prem default of 1.
# The spread is soft (ScheduleAnyway): a zone with no capacity must not leave a pod Pending, but Karpenter and the scheduler still
# prefer another zone for the second replica. Under 'min' nothing changes (one zone, one replica).
ha_enabled() { [[ "${PROVISION_STRATEGY:-min}" != "min" ]]; }
# Production replica counts and HPAs (the screenshot's starting sizes): on for an HA cluster, or on any cluster with
# --production-sizing (to try the sizing on a min cluster; it does not change zones or GPU placement).
# --production-sizing is remembered (metadata production_sizing): a later run of one phase without the flag must not drop the replicas and
# HPAs back to the single-replica defaults.
production_sizing() {
  ha_enabled && return 0
  if [[ "${PRODUCTION_SIZING:-false}" == true ]]; then
    [[ "$(get_metadata "production_sizing")" == "true" ]] || set_metadata "production_sizing" "true"
    return 0
  fi
  [[ "$(get_metadata "production_sizing")" == "true" ]]
}

# PodDisruptionBudgets (maxUnavailable 1) for the vendored platform charts, which ship none: without one, a node drain
# (Karpenter consolidation, upgrades) may evict both replicas at once. Applied with kubectl, not Helm (the charts are synced from
# another repo), and only for Deployments that run 2 or more replicas. $1 = namespace, rest = deployment names.
apply_ha_pdbs() {
  local ns=$1 d reps sel
  shift
  ha_enabled || return 0
  for d in "$@"; do
    reps="$(kubectl get deploy "${d}" -n "${ns}" -o jsonpath='{.spec.replicas}' 2>/dev/null || true)"
    [[ "${reps:-0}" =~ ^[0-9]+$ ]] && (( reps >= 2 )) || continue
    sel="$(kubectl get deploy "${d}" -n "${ns}" -o json 2>/dev/null | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["spec"]["selector"]["matchLabels"]))' 2>/dev/null || true)"
    [[ -n "${sel}" ]] || continue
    python3 - "${d}" "${ns}" "${sel}" <<'PYEOF' | kubectl apply -f - >/dev/null || log "WARNING: could not create the PodDisruptionBudget for ${d}."
import json, sys
name, ns, sel = sys.argv[1], sys.argv[2], json.loads(sys.argv[3])
print(json.dumps({"apiVersion": "policy/v1", "kind": "PodDisruptionBudget",
  "metadata": {"name": name + "-pdb", "namespace": ns, "labels": {"app.kubernetes.io/managed-by": "straiker-installer"}},
  "spec": {"maxUnavailable": 1, "selector": {"matchLabels": sel}}}))
PYEOF
  done
}

# The AZs GPU nodes will launch in, when the user chose them (empty = not chosen: any AZ of the region). --provision-strategy
# min confines nodes to the first one.
gpu_node_azs() {
  if [[ -n "${VPC_ID}" && -n "${PRIVATE_SUBNET_IDS}" ]]; then
    local ids id info out=""
    IFS=',' read -r -a ids <<<"${PRIVATE_SUBNET_IDS}"
    info="$(aws ec2 describe-subnets --region "${AWS_REGION}" --subnet-ids "${ids[@]}" \
      --query 'Subnets[].[SubnetId,AvailabilityZone]' --output text 2>/dev/null || true)"
    [[ -n "${info}" ]] || return 0
    for id in "${ids[@]}"; do
      local az; az="$(awk -v i="${id}" '$1 == i {print $2}' <<<"${info}")"
      [[ -n "${az}" && " ${out} " != *" ${az} "* ]] && out+="${az} "
      [[ "${PROVISION_STRATEGY}" == "min" && -n "${out}" ]] && break
    done
    echo "${out% }"
    return 0
  fi
  [[ -n "${AVAILABILITY_ZONES_OPT}" ]] || return 0
  local azs
  azs="$(resolve_availability_zones 2 2>/dev/null)" || return 0
  if [[ "${PROVISION_STRATEGY}" == "min" ]]; then echo "${azs%% *}"; else echo "${azs}"; fi
}

# Capacity Blocks for ML (p4d/p5) a customer could BUY for this fleet, printed in the first phase when no reservation is given.
# Information only: it never blocks (it says nothing about on-demand capacity). Needs ec2:DescribeCapacityBlockOfferings.
show_capacity_block_offerings() {
  local nodes=$1 itype out
  [[ -z "${GPU_CAPACITY_RESERVATION:-$(get_metadata "gpu_capacity_reservation")}" ]] || return 0
  itype="$(gpu_instance_type)"
  case "${itype}" in p4d.* | p4de.* | p5.*) ;; *) return 0 ;; esac
  out="$(aws ec2 describe-capacity-block-offerings --region "${AWS_REGION}" --instance-type "${itype}" --instance-count "${nodes}" \
    --capacity-duration-hours 24 --output json 2>/dev/null || true)"
  [[ -n "${out}" ]] || return 0
  printf '%s' "${out}" | python3 -c '
import json, sys
try:
    offers = json.load(sys.stdin).get("CapacityBlockOfferings", [])
except Exception:
    sys.exit(0)
itype, nodes = sys.argv[1], sys.argv[2]
if not offers:
    print("No reservation was given and AWS lists no Capacity Block for %s x %s (24 h) right now. On-demand capacity is not guaranteed; reserve capacity before a customer install." % (nodes, itype))
    sys.exit(0)
offers.sort(key=lambda o: o.get("StartDate", ""))
print("No reservation was given. Capacity Blocks you could buy for %s x %s (24 h), earliest first:" % (nodes, itype))
for o in offers[:3]:
    print("  %s  starts %s  upfront %s %s  (offering %s)" % (o.get("AvailabilityZone"), o.get("StartDate", "")[:16], o.get("UpfrontFee"), o.get("CurrencyCode", "USD"), o.get("CapacityBlockOfferingId")))
' "${itype}" "${nodes}" | while IFS= read -r line; do log "${line}"; done
  return 0
}

# One capacity probe launch: asks for 1 to $3 instances of type $2 (AMI $1) in subnet $4 and terminates what it got. A fleet does not
# have to launch all at once (Karpenter launches node by node and may mix types), so "all or nothing" would call a zone empty that
# can still hold most of the fleet. Sets PROBE_LAUNCHED (instances AWS gave us), PROBE_NOTE (error text) and appends the ids to
# PROBE_IDS. Returns 0 when at least one launched, 1 when AWS had no capacity, 2 on any other error.
PROBE_LAUNCHED=0
PROBE_NOTE=""
PROBE_IDS=""
probe_launch() {
  local ami=$1 itype=$2 nodes=$3 subnet=$4 out rc=0 ids
  PROBE_LAUNCHED=0
  PROBE_NOTE=""
  out="$(aws ec2 run-instances --region "${AWS_REGION}" --image-id "${ami}" --instance-type "${itype}" --count "1:${nodes}" \
    --subnet-id "${subnet}" --metadata-options HttpTokens=required --instance-initiated-shutdown-behavior terminate \
    --tag-specifications "ResourceType=instance,Tags=[{Key=straiker-capacity-probe,Value=${CLUSTER_NAME}},{Key=Name,Value=straiker-capacity-probe}]" \
    --query 'Instances[].InstanceId' --output text 2>&1)" || rc=$?
  if [[ ${rc} -eq 0 ]]; then
    ids="${out}"
    PROBE_LAUNCHED="$(echo "${ids}" | wc -w | tr -d ' ')"
    PROBE_IDS+="${ids} "
    aws ec2 terminate-instances --region "${AWS_REGION}" --instance-ids ${ids} >/dev/null 2>&1 \
      || log "WARNING: could not terminate the probe instances (${ids}); terminate them in the EC2 console."
    return 0
  fi
  if [[ "${out}" == *InsufficientInstanceCapacity* ]]; then return 1; fi
  PROBE_NOTE="${out##*: }"
  return 2
}

# Picks the zone the cluster is built in by trying the GPU fleet where it will run, BEFORE any cluster exists (so a zone with no
# capacity costs nothing and fails in minutes, not after a 15-minute build). AWS has no call that reports free on-demand capacity,
# so this launches as much of the fleet as AWS will give (1 to N nodes) in a throwaway VPC that has one subnet per candidate zone, terminates
# it, and deletes the VPC. The zone that gives the most (stopping at the first that holds the whole fleet) becomes the first AZ of the cluster (metadata gpu_first_az, read by
# resolve_availability_zones); with --provision-strategy min that is the only zone nodes run in. $1 = GPU nodes needed.
# Not run: with --availability-zones, --vpc-id, a --gpu-capacity-reservation, --skip-capacity-probe, once the cluster's AZs are
# fixed, or when a throwaway VPC cannot be created (the post-build probe still runs then). Only InsufficientInstanceCapacity
# everywhere blocks; any other error only warns.
select_gpu_zone() {
  local nodes=$1
  [[ "${SKIP_CAPACITY_PROBE}" != true && "${CLOUD_PROVIDER}" != "gke" ]] || return 0
  [[ -z "${AVAILABILITY_ZONES_OPT}" && -z "${VPC_ID}" ]] || return 0
  [[ -z "${GPU_CAPACITY_RESERVATION:-$(get_metadata "gpu_capacity_reservation")}" ]] || return 0
  [[ -z "$(get_metadata "availability_zones")" ]] || return 0 # the cluster's zones are already fixed
  local last
  last="$(get_metadata "gpu_zone_probe")"
  if [[ "${last}" == ok\|* ]]; then
    local at="${last##*|}"
    if [[ "${at}" =~ ^[0-9]+$ ]] && (( $(date +%s) - at < 7200 )); then
      log "GPU zone probe passed less than 2 hours ago (zone $(get_metadata "gpu_first_az")): skipping."
      return 0
    fi
  fi
  local types itype az azs="" offered
  types="$(gpu_instance_types)"
  for itype in ${types//,/ }; do
    offered="$(aws ec2 describe-instance-type-offerings --region "${AWS_REGION}" --location-type availability-zone \
      --filters "Name=instance-type,Values=${itype}" --query 'InstanceTypeOfferings[].Location' --output text 2>/dev/null | tr '\t' ' ' || true)"
    for az in ${offered}; do [[ " ${azs} " == *" ${az} "* ]] || azs+="${azs:+ }${az}"; done
  done
  azs="$(echo "${azs}" | tr ' ' '\n' | sort | tr '\n' ' ' | xargs)"
  if [[ -z "${azs}" ]]; then
    log "WARNING: zone probe skipped: could not list the zones that offer ${types}."
    return 0
  fi
  if [[ "${AUTO_YES}" != true ]]; then
    local ans
    ans="$(prompt_line "Find a zone with GPU capacity now? This launches ${nodes} x ${types%%,*} for about a minute per zone (about \$1-2 for p4d, cents for g6e) in a temporary VPC and removes everything again [Y/n]: " || true)"
    case "${ans}" in n | N | no | NO) log "GPU zone probe skipped at your request."; return 0 ;; esac
  fi
  local ami
  ami="$(aws ssm get-parameter --region "${AWS_REGION}" --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
    --query Parameter.Value --output text 2>/dev/null || true)"
  if [[ -z "${ami}" || "${ami}" == "None" ]]; then
    log "WARNING: zone probe skipped: could not look up the Amazon Linux AMI in ${AWS_REGION}."
    return 0
  fi
  local vpc subnets="" az_subnets="" i=0 az sn
  vpc="$(aws ec2 create-vpc --region "${AWS_REGION}" --cidr-block 10.255.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=straiker-capacity-probe,Value=${CLUSTER_NAME}},{Key=Name,Value=straiker-capacity-probe}]" \
    --query Vpc.VpcId --output text 2>/dev/null || true)"
  if [[ -z "${vpc}" || "${vpc}" == "None" ]]; then
    log "WARNING: zone probe skipped: could not create a temporary VPC (ec2:CreateVpc denied?). The probe after the cluster build still runs."
    return 0
  fi
  for az in ${azs}; do
    i=$((i + 1))
    sn="$(aws ec2 create-subnet --region "${AWS_REGION}" --vpc-id "${vpc}" --availability-zone "${az}" --cidr-block "10.255.${i}.0/24" \
      --query Subnet.SubnetId --output text 2>/dev/null || true)"
    if [[ -n "${sn}" && "${sn}" != "None" ]]; then
      subnets+="${sn} "
      az_subnets+="${az} ${sn}"$'\n'
    fi
  done
  local chosen="" tried="" failed="" note="" best=0 best_az="" best_type="" zone_best got
  PROBE_IDS=""
  while read -r az sn; do
    [[ -n "${az}" ]] || continue
    zone_best=0
    for itype in ${types//,/ }; do
      probe_launch "${ami}" "${itype}" "${nodes}" "${sn}" && got=0 || got=$?
      tried+="${az}/${itype} "
      if [[ ${got} -eq 0 ]]; then
        log "GPU zone probe: ${PROBE_LAUNCHED} of ${nodes} x ${itype} launched in ${az} and terminated."
        if (( PROBE_LAUNCHED > zone_best )); then zone_best=${PROBE_LAUNCHED}; fi
        if (( PROBE_LAUNCHED > best )); then best=${PROBE_LAUNCHED}; best_az="${az}"; best_type="${itype}"; fi
        (( PROBE_LAUNCHED >= nodes )) && break
      elif [[ ${got} -eq 1 ]]; then
        failed+="${az}/${itype} "
        log "GPU zone probe: no capacity for ${nodes} x ${itype} in ${az} right now."
      else
        note="${PROBE_NOTE}"
        log "WARNING: GPU zone probe could not run in ${az} for ${itype}: ${note}"
      fi
    done
    if (( zone_best >= nodes )); then break; fi # a zone that holds the whole fleet: no need to look further
  done <<< "${az_subnets}"
  chosen="${best_az}"
  probed_ids="${PROBE_IDS}"
  # Remove the throwaway VPC: wait for the probe instances to be gone first (their network interfaces block subnet deletion).
  [[ -n "${probed_ids// /}" ]] && aws ec2 wait instance-terminated --region "${AWS_REGION}" --instance-ids ${probed_ids} >/dev/null 2>&1 || true
  for sn in ${subnets}; do aws ec2 delete-subnet --region "${AWS_REGION}" --subnet-id "${sn}" >/dev/null 2>&1 || true; done
  local try
  for try in 1 2 3 4 5; do
    aws ec2 delete-vpc --region "${AWS_REGION}" --vpc-id "${vpc}" >/dev/null 2>&1 && break
    sleep 5
  done
  aws ec2 describe-vpcs --region "${AWS_REGION}" --vpc-ids "${vpc}" >/dev/null 2>&1 \
    && log "WARNING: could not delete the temporary probe VPC ${vpc} (tag straiker-capacity-probe=${CLUSTER_NAME}); delete it in the VPC console."
  if [[ -n "${chosen}" ]]; then
    set_metadata "gpu_first_az" "${chosen}"
    set_metadata "gpu_zone_probe" "ok|${chosen}|$(date +%s)"
    (( best < nodes )) && log "WARNING: the best zone (${chosen}) could give ${best} of the ${nodes} GPU nodes right now; the rest launch as AWS frees capacity, and the install keeps waiting for them (up to ${GPU_WAIT_HOURS:-6} hours)."
    log "The cluster will be built with ${chosen} as its first (and, with provision strategy 'min', only node) zone."
    return 0
  fi
  if [[ -z "${failed}" ]]; then
    log "WARNING: the GPU zone probe could not run (${note:-no usable zone}); continuing without it."
    return 0
  fi
  log "WARNING: no zone has capacity for ${nodes} x ${types} right now (tried: ${tried% }). Continuing: the install waits for GPU nodes (up to ${GPU_WAIT_HOURS:-6} hours), trying every instance type in --gpu-instance-type."
  return 0
}

# --gpu-capacity-reservation pre-flight: every reservation must be usable by this fleet BEFORE any cost is incurred. Checks each
# cr-... id: visible in this account/region, active (a Capacity Block not yet started is reported with its start time), the
# fleet's instance type, Linux and default tenancy, in an AZ the cluster launches nodes in, and enough free instances for $1 nodes
# (a shortfall only warns: Karpenter falls back to on-demand for the rest). Blocks on an unusable reservation.
check_gpu_reservations() {
  local nodes=$1 crs itype node_azs out rc=0 line errs="" have
  crs="${GPU_CAPACITY_RESERVATION:-$(get_metadata "gpu_capacity_reservation")}"
  [[ -n "${crs}" ]] || return 0
  [[ "$(gpu_fleet)" == "p4d" ]] || return 0
  itype="$(gpu_instance_types)"
  node_azs="$(gpu_node_azs)"
  if [[ -z "${node_azs}" ]]; then
    have="$(get_metadata "availability_zones" | tr ',' ' ' | xargs)"
    if [[ -n "${have}" ]]; then
      if [[ "${PROVISION_STRATEGY}" == "min" ]]; then node_azs="${have%% *}"; else node_azs="${have}"; fi
    fi
  fi
  out="$(aws ec2 describe-capacity-reservations --region "${AWS_REGION}" --capacity-reservation-ids ${crs//,/ } --output json 2>&1)" || rc=$?
  if [[ ${rc} -ne 0 ]]; then
    if [[ "${out}" == *InvalidCapacityReservationId* ]]; then
      mark_phase_blocked "--gpu-capacity-reservation: AWS does not know a reservation in ${AWS_REGION} / this account for '${crs}' (${out##*: }). Check the id, region and account (a Capacity Block shared from another account must be shared with this one)."
    else
      log "WARNING: could not check the capacity reservation(s) ${crs}: ${out##*: }"
      return 0
    fi
    return 1
  fi
  while IFS= read -r line; do
    case "${line}" in
      ERR:*) errs+="${line#ERR:} " ;;
      WARN:*) log "WARNING: ${line#WARN:}" ;;
      OK:*) log "${line#OK:}" ;;
    esac
  done < <(printf '%s' "${out}" | python3 -c '
import json, sys, datetime
itypes, nodes, azs = sys.argv[1].split(","), int(sys.argv[2]), sys.argv[3].split()
byo = len(sys.argv) > 4 and sys.argv[4] == "1"
late = len(sys.argv) > 5 and sys.argv[5] == "1"
itype = itypes[0]
now = datetime.datetime.now(datetime.timezone.utc)
def ts(v):
    try: return datetime.datetime.fromisoformat(v.replace("Z", "+00:00"))
    except Exception: return None
total = 0
for r in json.load(sys.stdin).get("CapacityReservations", []):
    rid, st, az = r["CapacityReservationId"], r.get("State", "?"), r.get("AvailabilityZone", "?")
    bad = []
    if r.get("InstanceType") not in itypes:
        bad.append("is for %s, not %s" % (r.get("InstanceType"), " or ".join(itypes)))
    if r.get("InstancePlatform") not in ("Linux/UNIX", None):
        bad.append("is for %s (the nodes are Linux)" % r.get("InstancePlatform"))
    if r.get("Tenancy", "default") != "default":
        bad.append("has %s tenancy (must be default)" % r.get("Tenancy"))
    if azs and az not in azs:
        if byo and late:
            print("WARN:Reservation %s is in %s but the GPU nodes launch in %s: it stays unused and those nodes run on-demand." % (rid, az, " ".join(azs)))
        elif byo:
            bad.append("is in %s but the cluster launches GPU nodes in %s; list a private subnet in %s first in --private-subnet-ids (or use --provision-strategy ha)" % (az, " ".join(azs), az))
        else:
            bad.append("is in %s but the cluster launches GPU nodes in %s; add --availability-zones %s,<another> (the first AZ is the node AZ)" % (az, " ".join(azs), az))
    if st in ("pending", "scheduled", "assessing", "delayed", "payment-pending"):
        start = ts(r.get("StartDate", "")) if r.get("StartDate") else None
        print("WARN:%s is %s%s; the GPU nodes use on-demand until it is active." % (rid, st, (" until " + start.strftime("%Y-%m-%d %H:%M UTC")) if start else ""))
    elif st != "active":
        bad.append("is %s (only active reservations can be used)" % st)
    else:
        total += int(r.get("AvailableInstanceCount", 0))
    end = ts(r.get("EndDate", "")) if r.get("EndDate") else None
    if end and (end - now).days < 7 and st == "active":
        print("WARN:%s ends %s; the nodes in it are replaced by on-demand ones after that." % (rid, end.strftime("%Y-%m-%d %H:%M UTC")))
    if r.get("InstanceMatchCriteria") == "open":
        print("WARN:%s is an open reservation: any matching instance in the account may use it first." % rid)
    if bad:
        print("ERR:Reservation %s %s." % (rid, "; ".join(bad)))
    else:
        print("OK:Reservation %s: %s %s in %s, %s of %s instances free." % (rid, st, r.get("InstanceType"), az, r.get("AvailableInstanceCount"), r.get("TotalInstanceCount")))
if total < nodes:
    print("WARN:The active reservation(s) have %d free %s instance(s) and the fleet needs %d; the other %d node(s) launch on-demand." % (total, itype, nodes, nodes - total))
' "${itype}" "${nodes}" "${node_azs}" "$([[ -n "${VPC_ID}" ]] && echo 1 || echo 0)" "$([[ "$(get_phase_status eks-cluster)" == "done" ]] && echo 1 || echo 0)")
  if [[ -n "${errs}" ]]; then
    mark_phase_blocked "${errs}Fix the reservation or drop --gpu-capacity-reservation, then re-run."
    return 1
  fi
}

# Prerequisites check, run in the first phase (before any cluster is built). per-model: one GPU node per model server against
# the G/VT quota. p4d: 8 servers per node against the P quota. A new AWS account usually has 0-8 vCPUs of either, so the
# fleet cannot start until the customer raises it.
preflight_gpu_quota() {
  [[ "${CLOUD_PROVIDER}" == "gke" ]] && return 0
  [[ "$(inference_mode)" == "vllm" && "$(inference_profile)" == "production" ]] || return 0
  local count=0 line
  while IFS= read -r line; do
    [[ -n "${line}" ]] && count=$((count + 1))
  done < <(inference_models_for_products)
  [[ ${count} -gt 0 ]] || return 0
  require_command aws
  if [[ "$(gpu_fleet)" == "p4d" ]]; then
    check_p4d_offered "$(gpu_node_azs)" || return 1
    check_gpu_reservations "$(p4d_nodes_for $((count * 2)))" || return 1
    show_capacity_block_offerings "$(p4d_nodes_for $((count * 2)))"
    select_gpu_zone "$(p4d_nodes_for $((count * 2)))" || return 1
    check_gpu_vcpu_quota "$(p4d_nodes_for $((count * 2)))"
  else
    check_gpu_vcpu_quota $((count * 2))
  fi
}

# Advertise each GPU N times (test profile time-slicing) by upgrading straiker-system's device plugin; 0 turns it off.
apply_gpu_time_slicing() {
  local n=$1 current chart
  current="$(get_metadata "gpu_time_slicing_replicas")"
  current="${current:-0}"
  [[ "${n}" == "${current}" ]] && return 0
  log "Setting NVIDIA device plugin time-slicing to ${n} servers per GPU (was ${current})."
  ensure_straiker_chart_repo "${INFRA_CHART_NAME}"
  chart="$(chart_ref "${INFRA_CHART_NAME}")"
  [[ -d "${chart}" ]] && helm_dependency_build_if_needed "${chart}"
  helm upgrade "${INFRA_RELEASE}" "${chart}" --namespace "${INFRA_NAMESPACE}" \
    --reset-then-reuse-values --set "nvidia.devicePlugin.timeSlicing.replicas=${n}" \
    --wait --timeout "${HELM_TIMEOUT}" >/dev/null || { mark_phase_blocked "Could not apply GPU time-slicing to release '${INFRA_RELEASE}'."; return 1; }
  kubectl -n kube-system rollout status ds/straiker-nvidia-device-plugin --timeout=300s >/dev/null 2>&1 || true
  set_metadata "gpu_time_slicing_replicas" "${n}"
}

# Fail fast on GPU capacity: `helm --wait` alone would sit for the full --timeout (15 min per batch) while Karpenter cannot get the
# GPU instances. This watcher runs next to the helm installs, reads Karpenter's launch failures for the straiker-gpu pool every
# GPU_WATCH_INTERVAL seconds and, on a verdict, writes it to $1 and stops the helm runs ($3...; they mark the release failed and
# a re-run resumes; Karpenter keeps retrying). $2 = GPU nodes the fleet needs.
#   hard    a launch failure that waiting cannot fix (quota, permissions, bad AMI/subnet/reservation), twice
#   pool    the pool's GPU limit is reached, twice
# "Insufficient capacity" never stops the wait (only the 6-hour limit does, see phase_straiker_inference); it is just reported.
classify_gpu_launch_failures() {
  python3 -c '
import json, re, sys
ice = hard = pool = 0
ICE = re.compile(r"InsufficientInstanceCapacity|UnfulfillableCapacity|insufficient capacity|ReservationCapacityExceeded|Insufficient capacity", re.I)
HARD = re.compile(r"VcpuLimitExceeded|InstanceLimitExceeded|UnauthorizedOperation|AuthFailure|InvalidAMIID|InvalidSubnet|InvalidParameter|Unsupported|OptInRequired|InvalidCapacityReservation|MaxSpotInstanceCountExceeded|InsufficientFreeAddresses")
for line in sys.stdin:
    try:
        d = json.loads(line)
        t = " ".join(str(d.get(k, "")) for k in ("error", "message"))
    except Exception:
        t = line
    # Only a limit on the GPU pool itself. A scheduling failure for a GPU pod also lists the OTHER pools it was rejected by
    # ("... exceed limits for nodepool (NodePool=straiker-clickhouse)"), which says nothing about the GPU pool.
    if re.search(r"exceed limits for nodepool \(NodePool=straiker-gpu\)", t):
        pool += 1
    elif ICE.search(t):
        ice += 1
    elif HARD.search(t):
        hard += 1
print(ice, hard, pool)'
}

# When AWS has no GPU capacity in the one zone Karpenter may use (--provision-strategy min tags only the first zone's private subnet),
# let it use the cluster's other private zones: tag their private subnets karpenter.sh/discovery=<cluster>. Karpenter then launches the
# missing nodes where AWS has capacity; nodes already running stay put. Tags only; needs ec2:CreateTags (already required for
# an existing VPC). Runs once per install, after GPU_ZONE_FALLBACK_AFTER seconds of capacity failures. --no-gpu-zone-fallback
# (GPU_ZONE_FALLBACK=false) turns it off, for a customer who wants every node in one zone.
GPU_ZONE_FALLBACK="${GPU_ZONE_FALLBACK:-true}"
# --gpu-zone-spread strict (the default under --provision-strategy ha|max): the 2 replicas of a model run in different zones, so a model is
# only complete when each zone has GPU capacity. soft: they prefer different zones but may share one (for a test environment when one
# zone has no GPU capacity). Remembered.
GPU_ZONE_SPREAD="${GPU_ZONE_SPREAD:-}"
GPU_ZONE_FALLBACK_AFTER="${GPU_ZONE_FALLBACK_AFTER:-300}"
widen_gpu_zones() {
  [[ "${GPU_ZONE_FALLBACK}" == true && "${CLOUD_PROVIDER}" != "gke" ]] || return 0
  [[ -z "$(get_metadata "gpu_zone_fallback")" ]] || return 0
  local subnets sid tagged="" zones=""
  subnets="$(aws eks describe-cluster --region "${AWS_REGION}" --name "${CLUSTER_NAME}" --query 'cluster.resourcesVpcConfig.subnetIds' --output text 2>/dev/null | tr '\t' ' ')" || return 0
  [[ -n "${subnets}" ]] || return 0
  # shellcheck disable=SC2086
  while read -r sid az disc role; do
    [[ -n "${sid}" && "${disc}" != "${CLUSTER_NAME}" && "${role}" == "1" ]] || continue
    aws ec2 create-tags --region "${AWS_REGION}" --resources "${sid}" --tags "Key=karpenter.sh/discovery,Value=${CLUSTER_NAME}" >/dev/null 2>&1 || continue
    tagged="${tagged} ${sid}"; zones="${zones} ${az}"
  done < <(aws ec2 describe-subnets --region "${AWS_REGION}" --subnet-ids ${subnets} --output json 2>/dev/null | python3 -c '
import json, sys
for s in json.load(sys.stdin)["Subnets"]:
    t = {x["Key"]: x["Value"] for x in s.get("Tags", [])}
    print(s["SubnetId"], s["AvailabilityZone"], t.get("karpenter.sh/discovery", "-"), t.get("kubernetes.io/role/internal-elb", "-"))')
  set_metadata "gpu_zone_fallback" "done"
  if [[ -n "${tagged}" ]]; then
    log "GPU capacity: AWS has none in the current zone. Karpenter may now also use:${zones} (private subnet(s)${tagged} tagged karpenter.sh/discovery=${CLUSTER_NAME}). Turn this off with --no-gpu-zone-fallback."
  else
    log "GPU capacity: AWS has none in the current zone and the cluster has no other private zone to use."
  fi
}

watch_gpu_capacity() {
  local verdict=$1 needed=$2; shift 2
  local interval=${GPU_WATCH_INTERVAL:-20}
  local start=${SECONDS} last_nodes=0 last_growth=${SECONDS} last_note=${SECONDS} elapsed nodes ice hard pool reason pid alive
  while :; do
    sleep "${interval}"
    alive=false
    for pid in "$@"; do kill -0 "${pid}" 2>/dev/null && alive=true; done
    ${alive} || return 0
    elapsed=$((SECONDS - start))
    read -r ice hard pool < <(kubectl -n karpenter logs deploy/karpenter --since="$((elapsed + 30))s" 2>/dev/null \
      | grep -E 'failed launching nodeclaim|exceed limits' | grep 'straiker-gpu' | classify_gpu_launch_failures || echo "0 0 0")
    nodes="$(kubectl get nodes -l karpenter.sh/nodepool=straiker-gpu --no-headers 2>/dev/null | wc -l | tr -d ' ')"
    nodes=${nodes:-0}
    if (( nodes > last_nodes )); then last_nodes=${nodes}; last_growth=${SECONDS}; fi
    reason=""
    if (( hard >= 2 )); then reason=hard
    elif (( pool >= 2 )); then reason=pool
    fi # capacity shortages never stop the wait: Karpenter keeps trying every listed type until the overall limit
    if [[ -n "${reason}" ]]; then
      echo "${reason}|${elapsed}|${nodes}|${needed}" > "${verdict}"
      for pid in "$@"; do pkill -TERM -P "${pid}" 2>/dev/null || true; kill -TERM "${pid}" 2>/dev/null || true; done
      return 0
    fi
    if (( ice > 0 && nodes < needed && elapsed >= GPU_ZONE_FALLBACK_AFTER )); then widen_gpu_zones || true; fi
    if (( SECONDS - last_note >= 120 )); then
      last_note=${SECONDS}
      if (( nodes >= needed )); then
        log "GPU capacity: all ${needed} GPU node(s) are up; waiting for the model servers to load."
      elif (( ice > 0 )); then
        log "GPU capacity: ${nodes} of ${needed} GPU node(s) up; AWS has no capacity for the rest right now (${ice} failed launches so far). Karpenter keeps retrying."
      fi
    fi
  done
}

# After model pods stay Pending, say WHY when Karpenter could not get GPU instances. EC2 capacity is per instance type and per
# Availability Zone and cannot be checked in advance; with provision-strategy min every node uses ONE AZ (the first the region
# lists), so a shortage there blocks the whole fleet while the other AZs may have plenty. Karpenter logs the exact AWS reason.
diagnose_gpu_capacity() {
  local line msg azs
  command -v kubectl >/dev/null 2>&1 || return 0
  # Newest failure for the CURRENT instance type (older ones may be for a type used before), else the newest of any type.
  local logs itype
  itype="$(gpu_instance_type 2>/dev/null || true)"
  logs="$(kubectl -n karpenter logs deploy/karpenter --since=60m 2>/dev/null | grep 'failed launching nodeclaim' | grep 'straiker-gpu' || true)"
  line=""
  [[ -n "${itype}" ]] && line="$(printf '%s\n' "${logs}" | grep -F "sufficient ${itype} capacity" | tail -1 || true)"
  [[ -n "${line}" ]] || line="$(printf '%s\n' "${logs}" | tail -1)"
  [[ -n "${line}" ]] || return 0
  msg="$(printf '%s' "${line}" | python3 -c '
import json, sys
try:
    d = json.loads(sys.stdin.readline())
    print((d.get("error") or d.get("message") or "")[:420])
except Exception:
    pass' 2>/dev/null || true)"
  [[ -n "${msg}" ]] || return 0
  azs="$(aws ec2 describe-subnets --region "${AWS_REGION}" --filters "Name=tag:karpenter.sh/discovery,Values=${CLUSTER_NAME}" \
    --query 'Subnets[].AvailabilityZone' --output text 2>/dev/null | tr '\t' ' ' || true)"
  {
    echo ""
    echo "[*] The GPU nodes could not be created. AWS (via Karpenter) says:"
    echo "      ${msg}"
    if [[ "${msg}" == *InsufficientInstanceCapacity* || "${msg}" == *UnfulfillableCapacity* || "${msg}" == *"insufficient capacity"* ]]; then
      echo "[*] This is a temporary shortage of that instance type in the Availability Zone(s) this cluster launches nodes in (${azs:-unknown}),"
      echo "    not a quota or installer problem. Karpenter keeps retrying, so waiting and re-running this phase can succeed. To get unstuck sooner:"
      echo "      1. Allow another AZ: tag its private subnet  karpenter.sh/discovery=${CLUSTER_NAME}  (the strategy 'min' tags only the first AZ);"
      echo "         the message above usually names AZs that have capacity. For a new install use --provision-strategy ha (all AZs)."
      echo "      2. Use an instance type with capacity: re-run with --gpu-instance-type <type>, or --gpu-fleet per-model (smaller instances)."
      echo "      3. Reserve capacity (EC2 Capacity Reservation / Capacity Block) and pass --gpu-capacity-reservation cr-..."
    fi
    echo ""
  } >&2
}

# Plans where the model servers run (scripts/gpu_planner.py), prints it, blocks if the hardware cannot hold the fleet, and leaves
# the plan in INFERENCE_PLAN_FILE. production: one server per GPU on each model's validated tier (what Karpenter creates).
# test: the GPU nodes that exist now, shared if needed; with none, the same exclusive plan as production.
INFERENCE_PLAN_FILE=""
INFERENCE_NO_WAIT=false
plan_inference_gpus() {
  local models_csv=$1 profile nodes_json rc=0 sharing
  profile="$(inference_profile)"
  require_command python3
  nodes_json="$(kubectl get nodes -o json 2>/dev/null || true)"
  [[ -n "${nodes_json}" ]] || nodes_json='{"items":[]}'
  INFERENCE_PLAN_FILE="$(mktemp)"
  local node_type_args=()
  [[ "$(gpu_fleet)" == "p4d" ]] && node_type_args=(--node-type "$(gpu_instance_type)")
  printf '%s' "${nodes_json}" | python3 "${GPU_PLANNER}" --discover --profile "${profile}" --no-mig \
    --models "${GPU_MODELS_FILE}" --only "${models_csv}" ${node_type_args[@]+"${node_type_args[@]}"} >"${INFERENCE_PLAN_FILE}" || rc=$?
  if [[ ${rc} -ne 0 && ${rc} -ne 2 ]]; then
    mark_phase_blocked "The GPU planner failed (exit ${rc}); see its error above."
    return 1
  fi
  python3 "${GPU_PLANNER}" --summary "${INFERENCE_PLAN_FILE}" | while IFS= read -r line; do log "${line}"; done
  if [[ ${rc} -eq 2 ]]; then
    mark_phase_blocked "The GPUs cannot hold the model fleet: $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("shortfall",""))' "${INFERENCE_PLAN_FILE}")"
    return 1
  fi
  sharing="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["sharing"])' "${INFERENCE_PLAN_FILE}")"
  if [[ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["source"])' "${INFERENCE_PLAN_FILE}")" == "projected" ]]; then
    # Servers that already have a running pod hold a node (and their vCPUs) already: only the rest need new nodes.
    local planned running=0 m
    planned="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["gpus_used"])' "${INFERENCE_PLAN_FILE}")"
    for m in ${models_csv//,/ }; do
      running=$((running + $(kubectl get pods -n "${INFRA_NAMESPACE}" --field-selector=status.phase=Running -o name 2>/dev/null \
        | grep -c "^pod/inference-${m}-" || true)))
    done
    [[ ${running} -gt ${planned} ]] && running=${planned}
    if [[ "$(gpu_fleet)" == "p4d" ]]; then
      # Whole packed nodes: the plan's node count minus the ones already in the cluster of that type.
      local want have azs itype
      itype="$(gpu_instance_type)"
      want="$(python3 "${GPU_PLANNER}" --nodes-needed "${INFERENCE_PLAN_FILE}" | awk -v t="${itype}" '$1 == t { print $2 }')"
      have="$(kubectl get nodes -l "node.kubernetes.io/instance-type=${itype}" --no-headers 2>/dev/null | wc -l | tr -d ' ')"
      azs="$(aws ec2 describe-subnets --region "${AWS_REGION}" --filters "Name=tag:karpenter.sh/discovery,Values=${CLUSTER_NAME}" \
        --query 'Subnets[].AvailabilityZone' --output text 2>/dev/null | tr '\t' '\n' | sort -u | tr '\n' ' ')"
      check_p4d_offered "${azs}" || return 1
      if [[ ${want:-0} -gt ${have:-0} ]]; then
        check_gpu_vcpu_quota $(( want - have )) || return 1
      else
        log "The ${have} ${itype} node(s) in the cluster hold the ${planned} model servers: no new GPU nodes needed."
      fi
    elif [[ ${planned} -gt ${running} ]]; then
      # One server per node here: GPU nodes already in the cluster that hold no model server (left over after a reinstall) take the
      # missing servers without any new vCPU, so only the rest needs quota.
      local missing idle
      missing=$((planned - running))
      idle="$(idle_gpu_node_count)"
      if [[ ${idle:-0} -gt 0 ]]; then
        log "${idle} GPU node(s) already in the cluster hold no model server and take the ${missing} missing server(s) first."
        missing=$((missing - idle))
        [[ ${missing} -lt 0 ]] && missing=0
      fi
      if [[ ${missing} -gt 0 ]]; then check_gpu_vcpu_quota "${missing}" || return 1; fi
    else
      log "All ${planned} model servers already run: no new GPU nodes needed."
    fi
    apply_gpu_time_slicing 0 || return 1
  elif [[ "${sharing}" == "time-slicing" ]]; then
    apply_gpu_time_slicing "$(python3 "${GPU_PLANNER}" --slices "${INFERENCE_PLAN_FILE}")" || return 1
  else
    apply_gpu_time_slicing 0 || return 1
  fi
}

# Argus v3's context reviewer calls Bedrock (global.openai.gpt-5.6-sol / -terra) in every deployment, so a customer account without
# access would otherwise fail only at the first request. Uses the operator's credentials: it proves the models are enabled in this
# account and region, not that the pods' role is allowed (that role is created by the aws-data phase).
preflight_argus_v3_bedrock() {
  require_command aws
  local region profile out rc failed=() warned=()
  region="$(get_metadata "bedrock_region")"
  region="${region:-${AWS_REGION}}"
  for profile in ${ARGUS_V3_BEDROCK_PROFILES}; do
    rc=0
    out="$(aws bedrock-runtime converse --region "${region}" --model-id "${profile}" \
      --messages '[{"role":"user","content":[{"text":"hi"}]}]' --inference-config '{"maxTokens":16}' 2>&1)" || rc=$?
    if [[ ${rc} -eq 0 || "${out}" == *ThrottlingException* ]]; then
      log "Bedrock preflight OK: '${profile}' answers in ${region}."
    elif [[ "${out}" == *"not authorized to perform: bedrock:"* ]]; then
      warned+=("${profile}")
      log "WARNING: Bedrock preflight for '${profile}' is inconclusive: the installer's AWS identity may not call Bedrock (the pods use their own role)."
    elif [[ "${out}" == *ResourceNotFoundException* || "${out}" == *ValidationException* || "${out}" == *AccessDeniedException* || "${out}" == *"not supported"* ]]; then
      failed+=("${profile}")
      echo "  [!] ${profile} in ${region}: ${out}" >&2
    else
      warned+=("${profile}")
      log "WARNING: Bedrock preflight for '${profile}' is inconclusive: ${out}"
    fi
  done
  if [[ ${#failed[@]} -gt 0 ]]; then
    mark_phase_blocked "Bedrock is not usable for: ${failed[*]} in ${region}. Open each model once in the Bedrock playground in that account and region (Anthropic may ask first-time accounts for a use-case form) and check any IAM policy or SCP that denies bedrock:InvokeModel, then re-run."
    return 1
  fi
}

# Product -> inference model mapping (Defend's argus needs 4 backends, Ascend's
# iris needs 1). Derived from PRODUCTS_OPT fresh on every call rather than
# persisted separately, so it can never drift from the actual product
# selection captured earlier.
inference_models_for_products() {
  local models=()
  # --inference-mode bedrock: nothing runs on GPU here.
  if [[ "$(inference_mode)" == "bedrock" ]]; then
    return 0
  fi
  if [[ ",${PRODUCTS_OPT}," == *",defend,"* ]]; then
    # Argus v3's models (the manager's final list): vision/wanda (image checks) and the two Kev classifiers. antman, hulk,
    # quicksilver and thor are off unless --enable-models adds them; --disable-models removes any of these.
    local dm
    for dm in ${DEFAULT_DEFEND_MODELS} ${ENABLE_MODELS//,/ }; do models+=("${dm}"); done
  fi
  if [[ ",${PRODUCTS_OPT}," == *",ascend,"* ]]; then
    models+=("thanos")
  fi
  if [[ -n "${DISABLE_MODELS}" ]]; then
    local live=() lm
    for lm in "${models[@]+"${models[@]}"}"; do
      [[ ",${DISABLE_MODELS}," == *",${lm},"* ]] || live+=("${lm}")
    done
    models=("${live[@]+"${live[@]}"}")
  fi
  if [[ -n "${INFERENCE_MODELS}" ]]; then
    local kept=() m
    for m in "${models[@]+"${models[@]}"}"; do
      [[ ",${INFERENCE_MODELS}," == *",${m},"* ]] && kept+=("${m}")
    done
    models=("${kept[@]+"${kept[@]}"}")
  fi
  printf '%s\n' "${models[@]+"${models[@]}"}"
}

# One Helm release per model (matches charts/straiker-inference's own "one
# release per model" design — release name IS the model name) rather than one
# release covering all of them, so a GPU-capacity problem with one model
# doesn't block the others from installing, and each can be checked
# independently via `helm status <model>`.
# A helm run that was stopped half-way (the GPU watcher stops the installs on a verdict, Ctrl-C, a dropped session) leaves its release
# in a "pending" state, and helm then refuses every later run with "another operation (install/upgrade/rollback) is in progress".
# Clear it first: a first install that never finished is removed (it has nothing worth keeping), an upgrade is rolled back to the
# last good revision. Skipped while a helm process for that release is really running.
helm_clear_pending_release() {
  local rel=$1 ns=$2 st
  st="$(helm status "${rel}" --namespace "${ns}" -o json 2>/dev/null | python3 -c 'import json, sys; print(json.load(sys.stdin)["info"]["status"])' 2>/dev/null || true)"
  case "${st}" in
    pending-install | pending-upgrade | pending-rollback) ;;
    *) return 0 ;;
  esac
  if pgrep -f "helm (upgrade|install|rollback).* ${rel} " >/dev/null 2>&1; then return 0; fi
  log "Release '${rel}' was left ${st} by an interrupted run: clearing it so helm can continue."
  if [[ "${st}" == pending-install ]]; then
    helm uninstall "${rel}" --namespace "${ns}" >/dev/null 2>&1 || true
  else
    helm rollback "${rel}" --namespace "${ns}" >/dev/null 2>&1 || helm uninstall "${rel}" --namespace "${ns}" >/dev/null 2>&1 || true
  fi
}

phase_straiker_inference() {
  require_command helm
  require_command kubectl

  # Portable bash 3.2 equivalent of `mapfile` — this repo avoids bash 4+
  # builtins since macOS ships a frozen bash 3.2 (Apple stopped updating it
  # over the GPLv3 license change), and this installer is tested there too.
  local models=()
  local model_line
  while IFS= read -r model_line; do
    [[ -n "${model_line}" ]] && models+=("${model_line}")
  done < <(inference_models_for_products)
  if [[ ${#models[@]} -eq 0 ]]; then
    if [[ "$(inference_mode)" == "bedrock" ]]; then
      log "--inference-mode bedrock: no GPU inference models are deployed."
    else
      log "No selected product needs a GPU inference model — skipping."
    fi
    return
  fi

  local ecr_registry models_bucket
  ecr_registry="$(get_metadata "ecr_registry")"
  models_bucket="$(get_metadata "models_bucket")"
  if [[ -z "${ecr_registry}" || -z "${models_bucket}" ]]; then
    mark_phase_blocked "Missing ecr_registry/models_bucket from install state. Run phase 'aws-artifacts' first."
    return
  fi

  ensure_k8s_ready_for_charts || return

  local gpu_wait_start=${SECONDS}
  local models_csv
  models_csv="$(IFS=','; echo "${models[*]}")"
  if [[ "$(gpu_fleet)" == "p4d" ]]; then
    check_gpu_reservations "$(p4d_nodes_for $((${#models[@]} * 2)))" || return
  fi
  plan_inference_gpus "${models_csv}" || return

  # Shared across all per-model releases below — EKS Pod Identity binds one
  # IAM role to exactly one (namespace, ServiceAccount name) pair (set up by
  # phase_aws_artifacts), so every model must reference the SAME
  # ServiceAccount rather than each owning its own. charts/straiker-inference
  # deliberately does not create this itself: if it did, only the first of
  # the 7 releases could ever succeed — every later one would fail with a
  # Helm ownership conflict ("cannot be imported into the current release")
  # since Helm refuses to let two releases both claim the same resource.
  kubectl create serviceaccount "${INFERENCE_SERVICE_ACCOUNT}" \
    -n "${INFRA_NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  # GKE only — binds this KSA to the GCP SA via Workload Identity (EKS Pod
  # Identity needs no such annotation, so this is a no-op there).
  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    local workload_gsa
    workload_gsa="$(get_metadata "workload_service_account_email")"
    if [[ -n "${workload_gsa}" ]]; then
      kubectl annotate serviceaccount "${INFERENCE_SERVICE_ACCOUNT}" -n "${INFRA_NAMESPACE}" \
        "iam.gke.io/gcp-service-account=${workload_gsa}" --overwrite >/dev/null
    fi
  fi

  ensure_straiker_chart_repo "${INFERENCE_CHART_NAME}"

  # Same "<registry>/<prefix>" reasoning as phase_straiker_core/straiker_system.
  local ecr_registry_prefixed
  ecr_registry_prefixed="$(docker_registry_with_prefix "${ecr_registry}")"

  # Installed in batches of INFERENCE_CONCURRENCY rather than one at a time
  # (each model's GPU cold-start can take a while, and they're independent
  # releases with no reason to serialize) or all at once (which would fire
  # every model's GPU node request simultaneously, risking the account's
  # actual GPU quota/capacity limits). Bash 3.2 (this repo's floor — see the
  # `mapfile` note above) has no `wait -n`, so a batch waits for its slowest
  # member before the next batch starts rather than refilling slots as they
  # free up — simpler to get right than a true worker pool, at the cost of
  # some idle concurrency within a batch.
  local failed=() helm_lock_seen=false
  local model release
  local total=${#models[@]}
  local capacity_verdict gpu_nodes_needed
  capacity_verdict="$(mktemp)"
  rm -f "${capacity_verdict}"
  if [[ "$(gpu_fleet)" == "p4d" ]]; then gpu_nodes_needed="$(p4d_nodes_for $((total * 2)))"; else gpu_nodes_needed=${total}; fi
  local i=0
  while (( i < total )); do
    local batch_models=()
    local batch_pids=()
    local batch_logs=()

    local j=0
    while (( j < INFERENCE_CONCURRENCY && i < total )); do
      model="${models[i]}"
      # "inference-<model>" — matches Straiker's own production release naming
      # and, since .Values.modelProfile (not .Release.Name) drives resource
      # names in this chart (see straiker-inference.fullname), keeps the K8s
      # resource names consistent with the release name rather than bare.
      release="inference-${model}"
      # Capacity can take hours: every release waits for its pods until the 6-hour limit (GPU_WAIT_HOURS) from the start of this phase.
      local gpu_wait_left=$(( ${GPU_WAIT_HOURS:-6} * 3600 - (SECONDS - gpu_wait_start) ))
      (( gpu_wait_left < 60 )) && gpu_wait_left=60
      helm_clear_pending_release "${release}" "${INFRA_NAMESPACE}"
      log "Installing inference model '${model}' as release '${release}'..."
      local cmd=(
        helm upgrade --install "${release}" "$(chart_ref "${INFERENCE_CHART_NAME}")"
        --namespace "${INFRA_NAMESPACE}"
        --create-namespace
        --set "modelProfile=${model}"
        --set-string "modelCache.awsRegion=${AWS_REGION}" # the models bucket lives in the install region (chart falls back to us-east-1)
        --set "global.dockerRegistry=${ecr_registry_prefixed}"
        --set "global.modelBucket=$(model_bucket_uri "${models_bucket}")"
        --timeout "${gpu_wait_left}s"
      )
      if [[ "${INFERENCE_NO_WAIT}" != true ]]; then
        cmd+=(--wait)
      fi
      if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
        cmd+=(--set "cloudProvider=gke")
      elif [[ "$(gpu_fleet)" == "p4d" ]]; then
        cmd+=(--set "gpuProfile=$(gpu_chart_profile_for_instance_type "$(gpu_instance_type)")") # the packed fleet's GPU tier
      fi
      if [[ "$(gpu_fleet)" == "p4d" ]]; then
        local req_cpu req_mem
        read -r req_cpu req_mem <<< "$(gpu_pod_requests_for_types)"
        if [[ -n "${req_cpu:-}" ]]; then # a small size is in the list: requests must fit it, or Karpenter never picks that size
          cmd+=(--set-string "resources.requests.cpu=${req_cpu}" --set-string "resources.requests.memory=${req_mem}Gi")
        fi
      fi
      # A Deployment is marked Failed when its pods get no node within progressDeadlineSeconds (chart default 30 min), which makes
      # helm --wait fail long before the 6-hour limit. Let it run as long as the install waits.
      cmd+=(--set "progressDeadlineSeconds=$(( ${GPU_WAIT_HOURS:-6} * 3600 ))")
      if ha_enabled; then
        local zone_spread="${GPU_ZONE_SPREAD:-$(get_metadata "gpu_zone_spread")}"
        zone_spread="${zone_spread:-strict}"
        case "${zone_spread}" in strict | soft) ;; *) mark_phase_blocked "--gpu-zone-spread must be strict or soft (got '${zone_spread}')."; return ;; esac
        set_metadata "gpu_zone_spread" "${zone_spread}"
        cmd+=(--set-string "zoneSpread=${zone_spread}") # strict: one replica of each model per zone (needs GPU capacity in both)
      fi
      if [[ -n "${CHART_VERSION}" ]]; then
        cmd+=(--version "${CHART_VERSION}")
      fi
      # Shared GPUs (test profile only): the plan's serving settings (smaller context, quantization). Empty for production.
      local plan_set
      while IFS= read -r plan_set; do
        [[ -n "${plan_set}" ]] && cmd+=(--set "${plan_set}")
      done < <(python3 "${GPU_PLANNER}" --helm-sets "${INFERENCE_PLAN_FILE}" "${model}")

      local logfile
      logfile="$(mktemp)"
      # A Deployment that was marked Failed by an earlier run keeps that condition until its controller re-evaluates it, so helm can
      # report "Progress deadline exceeded" at once on a re-run even though the new (long) deadline is in place. Retry a few times.
      (
        for _attempt in 1 2 3 4; do
          _out="$("${cmd[@]}" 2>&1)" && _rc=0 || _rc=$?
          printf '%s\n' "${_out}"
          [[ ${_rc} -eq 0 ]] && exit 0
          [[ "${_out}" == *"Progress deadline exceeded"* ]] || exit "${_rc}"
          sleep 30
        done
        exit 1
      ) >"${logfile}" 2>&1 &
      batch_models+=("${model}")
      batch_pids+=("$!")
      batch_logs+=("${logfile}")

      i=$((i + 1))
      j=$((j + 1))
    done

    # Fail fast: watch Karpenter while helm waits (see watch_gpu_capacity).
    local watcher_pid=""
    if [[ "${INFERENCE_NO_WAIT}" != true && "${CLOUD_PROVIDER}" != "gke" && "${STRAIKER_NO_GPU_WATCH:-}" != 1 ]]; then
      rm -f "${capacity_verdict}"
      watch_gpu_capacity "${capacity_verdict}" "${gpu_nodes_needed}" "${batch_pids[@]}" &
      watcher_pid=$!
    fi

    # Collect this batch's results before starting the next one. Each
    # backgrounded helm run's output was captured to its own logfile (rather
    # than left to inherit stdout/stderr directly) so concurrent runs don't
    # interleave into unreadable output — replayed here, one model at a time.
    local k=0
    while (( k < ${#batch_pids[@]} )); do
      if wait "${batch_pids[k]}"; then
        log "Inference model '${batch_models[k]}' installed successfully."
      else
        failed+=("${batch_models[k]}")
        log "Inference model '${batch_models[k]}' FAILED."
      fi
      echo "----- ${batch_models[k]} output -----"
      grep -q "another operation (install/upgrade/rollback) is in progress" "${batch_logs[k]}" 2>/dev/null && helm_lock_seen=true
      cat "${batch_logs[k]}"
      echo "----- end ${batch_models[k]} output -----"
      rm -f "${batch_logs[k]}"
      k=$((k + 1))
    done
    if [[ -n "${watcher_pid}" ]]; then
      kill "${watcher_pid}" 2>/dev/null || true
      wait "${watcher_pid}" 2>/dev/null || true
    fi
    [[ -s "${capacity_verdict}" ]] && break
  done

  rm -f "${INFERENCE_PLAN_FILE}"
  if [[ -s "${capacity_verdict}" ]]; then
    local v_reason v_elapsed v_nodes v_needed
    IFS='|' read -r v_reason v_elapsed v_nodes v_needed < "${capacity_verdict}"
    rm -f "${capacity_verdict}"
    diagnose_gpu_capacity
    local why
    case "${v_reason}" in
      hard) why="AWS refused to launch the GPU instances for a reason that waiting will not fix (see the AWS message above: quota, permission, image, subnet or reservation)." ;;
      pool) why="the GPU node pool's limit is reached, so Karpenter will not create more GPU nodes (raise --gpu-max-nodes)." ;;
      *) why="AWS has no capacity for the GPU instances right now (no GPU node came up)." ;;
    esac
    mark_phase_blocked "Stopped waiting for the model servers after $((v_elapsed / 60)) min instead of the full Helm timeout: ${why} Nothing is broken: the releases stay, Karpenter keeps retrying, and re-running this phase (--phase straiker-inference --rerun-phase) continues from here."
    return
  fi
  if [[ ${#failed[@]} -gt 0 && "${helm_lock_seen}" == true ]]; then
    # Not a GPU problem: helm refused because an earlier run was interrupted and left the release pending. The next run clears it.
    mark_phase_blocked "Inference model(s) ${failed[*]} could not be installed: helm says another operation is in progress (an earlier run was interrupted and left the release pending). This is not a GPU capacity problem. Re-run this phase (--phase straiker-inference --rerun-phase): it clears the stuck release first."
    return
  fi
  if [[ ${#failed[@]} -gt 0 ]]; then
    diagnose_gpu_capacity
    mark_phase_blocked "Inference model(s) failed to install: ${failed[*]}. Each model is its own Helm release named 'inference-<model>' — check GPU node/capacity availability for the failed one(s), then re-run --phase straiker-inference --rerun-phase (already-succeeded models are just re-verified, not disrupted)."
    return
  fi
}

# Argus v3 (the Defend detection engine; charts/straiker-argus-v3, vendored from straiker-ai/argus feature/argus-v3). Needs the
# data layer: MSK (IAM), ElastiCache (TLS), the argus/v3 Secrets Manager bundle and the argus-sa Pod Identity role, all from aws-data.
# Runs next to v1 until Ascend is moved to v3 (its current image calls v1 directly); enabled with --defend-engine v3.
phase_straiker_argus_v3() {
  if [[ "${DATA_LAYER}" != "true" ]]; then
    log "Argus v3 needs the AWS data tier (MSK, ElastiCache, Secrets Manager) — skipping."
    set_phase_status "${CURRENT_PHASE}" "skipped" "--data-layer not set."
    return
  fi
  require_command helm
  require_command kubectl
  require_command aws

  if [[ "${DATA_LAYER}" != "true" ]]; then
    mark_phase_blocked "Argus v3 needs --data-layer: it runs on MSK, ElastiCache and Secrets Manager (phase aws-data)."
    return
  fi
  preflight_argus_v3_bedrock || return

  local infra_status
  infra_status="$(helm status "${INFRA_RELEASE}" -n "${INFRA_NAMESPACE}" -o json 2>/dev/null \
    | python3 -c 'import json,sys; print(json.load(sys.stdin).get("info",{}).get("status",""))' 2>/dev/null || true)"
  if [[ "${infra_status}" != "deployed" ]]; then
    mark_phase_blocked "Release '${INFRA_RELEASE}' in namespace '${INFRA_NAMESPACE}' is not healthy (status: '${infra_status:-not installed}'). Argus v3 needs it first."
    return
  fi

  local ecr_registry redis_endpoint msk_arn grid_bucket
  ecr_registry="$(get_metadata "ecr_registry")"
  redis_endpoint="$(get_metadata "data_redis_endpoint")"
  msk_arn="$(get_metadata "msk_cluster_arn")"
  grid_bucket="$(get_metadata "grid_artifacts_bucket")"
  if [[ -z "${ecr_registry}" || -z "${redis_endpoint}" || -z "${msk_arn}" || -z "${grid_bucket}" ]]; then
    mark_phase_blocked "Missing ecr_registry / data_redis_endpoint / msk_cluster_arn / grid_artifacts_bucket in install state. Run phases 'aws-artifacts' and 'aws-data' first."
    return
  fi

  local brokers
  brokers="$(aws kafka get-bootstrap-brokers --cluster-arn "${msk_arn}" --region "${AWS_REGION}" \
    --query 'BootstrapBrokerStringSaslIam' --output text 2>/dev/null || true)"
  if [[ -z "${brokers}" || "${brokers}" == "None" ]]; then
    mark_phase_blocked "Could not get SASL/IAM bootstrap brokers for ${msk_arn}."
    return
  fi

  ensure_k8s_ready_for_charts || return
  ensure_argus_v3_secret || return

  local chart="${CHARTS_ROOT}/straiker-argus-v3"
  if [[ ! -f "${chart}/values-onprem.yaml" ]]; then
    mark_phase_blocked "charts/straiker-argus-v3/values-onprem.yaml not found: this phase needs the in-workspace chart."
    return
  fi
  local ns="${INFRA_NAMESPACE}" svc_suffix="svc.cluster.local"
  local bedrock_region
  bedrock_region="$(get_metadata "bedrock_region")"
  bedrock_region="${bedrock_region:-${AWS_REGION}}"

  local cmd=(
    helm upgrade --install "${ARGUS_V3_RELEASE}" "${chart}"
    --namespace "${ns}"
    -f "${chart}/values-onprem.yaml"
    --set-string "image.repository=$(docker_registry_with_prefix "${ecr_registry}")/straiker/argus"
    --set-string "argus.secretManager.region=${AWS_REGION}"
    --set-string "argus.secretManager.secretName=${CLUSTER_NAME}/${ARGUS_V3_SECRET}"
    --set-string "argus.redis.url=rediss://${redis_endpoint}:6379"
    --set-string "argus.compactor.bucket=${grid_bucket}"
    --set-string "argus.compactor.region=${AWS_REGION}"
    --set-string "argus.copilot.platformRegistryUrl=http://registry.${ns}.${svc_suffix}:80"
    --set-string "argus.contextReview.region=${bedrock_region}"
    --wait
    --timeout "${HELM_TIMEOUT}"
  )
  # HA: the transcript compactor runs 2 (a consumer group: the topic's partitions are shared between the pods).
  production_sizing && cmd+=(--set "argus.compactor.replicaCount=2")
  # MSK (IAM): every producer/consumer block gets the same brokers and region. `directives` carries the policy
  # changes to the detectors: without it the guardrails never see their policy and stay silent.
  local block
  for block in agentConfig directives grid transcript metricsStream compactor; do
    cmd+=(--set-string "argus.${block}.bootstrapServers=${brokers}" --set-string "argus.${block}.region=${AWS_REGION}")
  done
  # Model endpoints: only for the servers this install deploys. An unset endpoint leaves its controls "unavailable".
  local models_deployed
  models_deployed=" $(inference_models_for_products | tr '\n' ' ') "
  if [[ "${models_deployed}" == *" vision "* ]]; then
    cmd+=(--set-string "argus.llmEndpoints.vision=http://inference-vision.${ns}.${svc_suffix}:8000/v1/chat/completions")
  fi
  if [[ "${models_deployed}" == *" wanda "* ]]; then
    cmd+=(--set-string "argus.llmEndpoints.imageDetection=http://inference-wanda.${ns}.${svc_suffix}:8000/v1/chat/completions")
  fi
  # The optional models (--enable-models) feed Argus's other controls; the keys are SaaS's (argus values-prod-euc1-be.yaml).
  # hawkeye has no key: Argus v3 no longer calls it (Kev replaced it), so it is deployed but nothing sends it traffic.
  if [[ "${models_deployed}" == *" antman "* ]]; then
    cmd+=(--set-string "argus.llmEndpoints.llama=http://inference-antman.${ns}.${svc_suffix}:8000/v1/completions")
  fi
  if [[ "${models_deployed}" == *" thor "* ]]; then
    cmd+=(--set-string "argus.llmEndpoints.qwen=http://inference-thor.${ns}.${svc_suffix}:8000/v1/completions")
  fi
  if [[ "${models_deployed}" == *" quicksilver "* ]]; then
    cmd+=(--set-string "argus.llmEndpoints.internlm=http://inference-quicksilver.${ns}.${svc_suffix}:8000/v1/completions")
  fi
  if [[ "${models_deployed}" == *" hulk "* ]]; then
    cmd+=(--set-string "argus.llmEndpoints.llmStock=http://inference-hulk.${ns}.${svc_suffix}:8000/v1/chat/completions"
      --set-string "argus.llmEndpoints.lava=http://inference-hulk.${ns}.${svc_suffix}:8000/v1/chat/completions")
  fi
  if [[ "${models_deployed}" == *" kev-agentic "* ]]; then
    cmd+=(--set-string "argus.llmEndpoints.kev=http://inference-kev-agentic.${ns}.${svc_suffix}:8000/v1/detect")
  fi
  # Prompt Kev needs a kev-server of its own (SaaS runs kev-lw-4b-prompt): sharing the agentic one queues ~100-token prompts
  # behind trace chunks (seconds instead of ~0.1 s). None is deployed, so it is off.
  cmd+=(--set "argus.llmEndpoints.kevPrompt=false")

  "${cmd[@]}" || return
  # Without Ascend nothing else cleans up an Argus v1 release left by an older install (with Ascend, phase straiker-ascend does it after it
  # has moved the graders to v3).
  [[ ",${PRODUCTS_OPT}," == *",ascend,"* ]] || retire_defend_v1
}

# --force-conflicts resolves a field-manager conflict from an out-of-band edit
# (e.g. `kubectl set env`) instead of failing the upgrade outright. It is only
# meaningful under server-side apply, and Helm rejects it outright otherwise:
#   invalid client update option(s): forceConflicts enabled when serverSideApply disabled
#
# Helm 4 does NOT simply default to server-side apply, despite what an earlier
# version of this comment claimed. Per `helm upgrade --help`, --server-side
# defaults to "auto", and auto "defaults the value from the previous chart
# release's method" -- so a release first installed by an older client-side
# Helm keeps resolving to client-side on every later upgrade, no matter how new
# the client is. That is exactly the Omada case: the release was created by AWS
# CloudShell's preinstalled Helm, so a Helm 4 client passing --force-conflicts
# alone still failed.
#
# Hence both flags travel together: --server-side=true is what makes
# --force-conflicts meaningful, and --force-conflicts is what makes the
# resulting client-side -> server-side field-ownership handover succeed rather
# than erroring on every field Helm's old client-side manager owned.
#
# Still feature-detected, not assumed: Helm 3 has neither flag, and passing an
# unrecognized one is a hard "unknown flag" error, not a harmless no-op.
helm_ssa_conflict_flags() {
  local help
  help="$(helm upgrade --help 2>/dev/null || true)"
  [[ "${help}" == *"--force-conflicts"* && "${help}" == *"--server-side"* ]]
}

# Argus v1 (release straiker-defend: the engine and its settings-sync) was removed from on-prem. An install made before that still has it: remove
# the release and what only it used (its PDB, its session-key ExternalSecret and the Secret the old chart generated). Argus v3 and the
# iris-grader key do not depend on it. Never aborts the install.
retire_defend_v1() {
  helm status "${DEFEND_V1_RELEASE}" -n "${INFRA_NAMESPACE}" >/dev/null 2>&1 || return 0
  log "Removing the retired Argus v1 release '${DEFEND_V1_RELEASE}' (Argus v3 is the only detection engine now)..."
  if ! helm uninstall "${DEFEND_V1_RELEASE}" -n "${INFRA_NAMESPACE}" >/dev/null; then
    log "WARNING: could not uninstall '${DEFEND_V1_RELEASE}'. Remove it by hand: helm uninstall ${DEFEND_V1_RELEASE} -n ${INFRA_NAMESPACE}"
    return 0
  fi
  kubectl delete pdb "${DEFEND_V1_RELEASE}" -n "${INFRA_NAMESPACE}" --ignore-not-found >/dev/null 2>&1 || true
  kubectl delete externalsecret defend-session-source -n "${INFRA_NAMESPACE}" --ignore-not-found >/dev/null 2>&1 || true
  kubectl delete secret defend-session-source straiker-defend-session-secret -n "${INFRA_NAMESPACE}" --ignore-not-found >/dev/null 2>&1 || true
  return 0
}

# ── iris-grader: Ascend's graders call Argus v3 as an agent named "iris-grader" (iris/detector/argus_v3.py: used only when the endpoint AND an
# sk_agt_ key are set). The SaaS regions mint that agent by hand; here the installer does it, from inside the cluster, through the registry's
# onboarding API. The registry only DECODES the X-Straiker-Auth-Context header (base64 JSON: tenant, scopes) and is reachable only in-cluster,
# which is how the platform repo's own smoke test calls it. Idempotent: the Idempotency-Key makes a repeated onboarding converge on the existing
# agent, whose key is then read back through the registry's audited reveal endpoint, so a lost Secret never needs a second agent.

# Builds the `kubectl run --overrides` JSON for the three short-lived pods below (POD_MODE=tenant|registry|check). Kept in one program, read
# into a variable here (not inline in bash quotes), so the shell scripts it carries can use quotes freely.
read -r -d '' K8S_POD_PY <<'PYEOF' || true
import json, os

mode = os.environ["POD_MODE"]
image = os.environ["REG"] + "/library/postgres:16-alpine"

if mode == "tenant":
    name = "console-tenant"
    env = [
        {"name": "PGHOST", "value": os.environ["HOST"]},
        {"name": "PGPORT", "value": os.environ.get("PORT") or "5432"},
        {"name": "PGPASSWORD", "valueFrom": {"secretKeyRef": {"name": "straiker-db-dsn", "key": "PASSWORD_frontend"}}},
    ]
    script = r'''psql "host=$PGHOST port=$PGPORT dbname=frontend user=frontend sslmode=require" -tAc "select min(id) from customers" | sed "s/^/TENANT /"'''
elif mode == "registry":
    name = "registry-call"
    env = [{"name": k, "value": os.environ.get(k, "")} for k in ("TENANT", "METHOD", "RPATH", "BODY", "IDEM", "NS")]
    script = r'''
H=$(printf '{"authenticated":true,"straikerId":"%s","principal":"installer","scopes":["integration:write"]}' "$TENANT" | base64 | tr -d '\n')
URL="http://registry.$NS.svc.cluster.local:80$RPATH"
if [ "$METHOD" = POST ]; then
  if [ -n "$IDEM" ]; then
    out=$(wget -qO- --header "X-Straiker-Auth-Context: $H" --header 'Content-Type: application/json' --header "Idempotency-Key: $IDEM" --post-data "$BODY" "$URL" 2>/tmp/err)
  else
    out=$(wget -qO- --header "X-Straiker-Auth-Context: $H" --header 'Content-Type: application/json' --post-data "$BODY" "$URL" 2>/tmp/err)
  fi
else
  out=$(wget -qO- --header "X-Straiker-Auth-Context: $H" "$URL" 2>/tmp/err)
fi
rc=$?
if [ $rc -eq 0 ]; then echo "BODY:$out"; else echo "FAIL:$(tail -1 /tmp/err)"; fi
'''
elif mode == "check":
    name = "grader-check"
    env = [
        {"name": "NS", "value": os.environ["NS"]},
        {"name": "KEY", "valueFrom": {"secretKeyRef": {"name": "iris-grader-check", "key": "KEY"}}},
    ]
    script = r'''
for i in $(seq 1 18); do
  code=$(wget -S -qO /dev/null --header "Authorization: Bearer $KEY" --header 'Content-Type: application/json' --post-data '{"user_name":"installer","prompt":"hello"}' "http://api-gateway.$NS.svc.cluster.local:443/api/v3/detect" 2>&1 | awk '/^ *HTTP\//{print $2; exit}')
  [ "$code" = 200 ] && break
  sleep 5
done
echo "CODE:${code:-none}"
'''
else:
    raise SystemExit("unknown POD_MODE " + mode)

print(json.dumps({"spec": {"containers": [{"name": name, "image": image, "stdin": True, "command": ["/bin/sh", "-c", script], "env": env}]}}))
PYEOF

# The console's organization id (the first row of the frontend's customers table): the tenant that owns the iris-grader agent.
console_tenant_id() {
  local cached overrides result registry_prefixed
  cached="$(get_metadata "platform_tenant_id")"
  if [[ -n "${cached}" ]]; then printf '%s' "${cached}"; return 0; fi
  registry_prefixed="$(docker_registry_with_prefix "$(get_metadata "ecr_registry")")"
  overrides="$(POD_MODE=tenant REG="${registry_prefixed}" HOST="$(get_metadata "aurora_endpoint")" PORT="$(get_metadata "aurora_port")" python3 -c "${K8S_POD_PY}")"
  kubectl delete pod console-tenant -n "${INFRA_NAMESPACE}" --ignore-not-found >/dev/null 2>&1 || true
  result="$(probe_run console-tenant -n "${INFRA_NAMESPACE}" --image="${registry_prefixed}/library/postgres:16-alpine" \
    --restart=Never --rm -i --quiet --pod-running-timeout=5m --overrides="${overrides}" </dev/null 2>&1 || true)"
  result="$(printf '%s\n' "${result}" | sed -n 's/^TENANT \([0-9][0-9]*\)$/\1/p' | head -1)"
  [[ -n "${result}" ]] || return 1
  set_metadata "platform_tenant_id" "${result}"
  printf '%s' "${result}"
}

# registry_call <tenant> <GET|POST> <path> [json body] [idempotency key]: one request to the registry Service from a short-lived pod; prints the
# response body, or nothing (and returns 1) when the call failed; the reason goes to the installer log.
registry_call() {
  local tenant=$1 method=$2 path=$3 body=${4:-} idem=${5:-}
  local registry_prefixed overrides out
  registry_prefixed="$(docker_registry_with_prefix "$(get_metadata "ecr_registry")")"
  overrides="$(POD_MODE=registry REG="${registry_prefixed}" TENANT="${tenant}" METHOD="${method}" RPATH="${path}" BODY="${body}" IDEM="${idem}" NS="${INFRA_NAMESPACE}" python3 -c "${K8S_POD_PY}")"
  kubectl delete pod registry-call -n "${INFRA_NAMESPACE}" --ignore-not-found >/dev/null 2>&1 || true
  out="$(probe_run registry-call -n "${INFRA_NAMESPACE}" --image="${registry_prefixed}/library/postgres:16-alpine" \
    --restart=Never --rm -i --quiet --pod-running-timeout=5m --overrides="${overrides}" </dev/null 2>&1 || true)"
  if printf '%s\n' "${out}" | grep -q '^BODY:'; then
    printf '%s\n' "${out}" | sed -n 's/^BODY://p' | head -1
  else
    log "registry ${method} ${path}: $(printf '%s\n' "${out}" | grep -E '^FAIL:|rror' | head -1 | cut -c1-200)"
    return 1
  fi
}

# Does Argus v3 accept this key? POST /api/v3/detect through the in-cluster gateway, retried while the new agent's configuration reaches the
# engine (registry -> MSK -> Argus). The key is read from a throwaway Secret, never put in the pod spec or the log.
iris_grader_key_accepted() {
  local key=$1 registry_prefixed overrides out code
  registry_prefixed="$(docker_registry_with_prefix "$(get_metadata "ecr_registry")")"
  kubectl create secret generic iris-grader-check -n "${INFRA_NAMESPACE}" --from-literal="KEY=${key}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  overrides="$(POD_MODE=check REG="${registry_prefixed}" NS="${INFRA_NAMESPACE}" python3 -c "${K8S_POD_PY}")"
  kubectl delete pod grader-check -n "${INFRA_NAMESPACE}" --ignore-not-found >/dev/null 2>&1 || true
  out="$(probe_run grader-check -n "${INFRA_NAMESPACE}" --image="${registry_prefixed}/library/postgres:16-alpine" \
    --restart=Never --rm -i --quiet --pod-running-timeout=5m --overrides="${overrides}" </dev/null 2>&1 || true)"
  kubectl delete secret iris-grader-check -n "${INFRA_NAMESPACE}" --ignore-not-found >/dev/null 2>&1 || true
  code="$(printf '%s\n' "${out}" | sed -n 's/^CODE://p' | head -1)"
  log "Argus v3 answered the iris-grader key with HTTP ${code:-none}."
  [[ "${code}" == "200" ]]
}

# A key supplied by hand (ARGUS_V3_GRADER_KEY, e.g. an iris-grader agent created in the console as in the SaaS regions): stored only when
# Argus v3 accepts it, so a wrong or not-yet-propagated key never switches grading on and gets it rejected. Never aborts the install.
store_supplied_iris_grader_key() {
  local key=$1
  if [[ "${key}" != sk_agt_* ]]; then
    log "WARNING: ARGUS_V3_GRADER_KEY does not look like an agent key (sk_agt_...): not stored. Ascend's Argus-based grading stays off."
    return 0
  fi
  if ! iris_grader_key_accepted "${key}"; then
    log "WARNING: Argus v3 did not accept the ARGUS_V3_GRADER_KEY you supplied (check that the agent exists and is active; a new agent can take a minute to reach the engine). Not stored: Ascend's Argus-based grading stays off. Re-run --phase straiker-ascend."
    return 0
  fi
  patch_shared_secret "ARGUS_V3_API_KEY" "${key}"
  IRIS_GRADER_KEY_CHANGED=true
  log "Stored the iris-grader key as ARGUS_V3_API_KEY: Ascend will grade through Argus v3."
}

# Sets ARGUS_V3_API_KEY in straiker-secrets when Argus v3 accepts a freshly created or revealed iris-grader key. Never aborts the install:
# on any failure it says why and leaves Ascend as it was. IRIS_GRADER_KEY_CHANGED=true tells the caller to roll the workers.
IRIS_GRADER_KEY_CHANGED=false
ensure_iris_grader_key() {
  IRIS_GRADER_KEY_CHANGED=false
  [[ "${DATA_LAYER}" == "true" ]] || return 0
  [[ "${NO_IRIS_GRADER_MINT}" == true ]] && return 0
  [[ -z "${ARGUS_V3_GRADER_KEY:-}" ]] || return 0
  if kubectl get secret "${SHARED_SECRETS_NAME}" -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.ARGUS_V3_API_KEY}' 2>/dev/null | grep -q .; then
    return 0
  fi
  local d
  for d in registry-deployment argus-v3-app; do
    if ! kubectl get deploy "${d}" -n "${INFRA_NAMESPACE}" -o jsonpath='{.status.readyReplicas}' 2>/dev/null | grep -q '[1-9]'; then
      log "WARNING: ${d} is not ready, so the iris-grader key was not created. Re-run --phase straiker-ascend once it is."
      return 0
    fi
  done
  local tenant onboard key iid kid keys
  if ! tenant="$(console_tenant_id)" || [[ -z "${tenant}" ]]; then
    log "WARNING: the console has no organization yet (customers table empty), so the iris-grader agent cannot be created. Re-run --phase straiker-ascend after the console's first sign-in."
    return 0
  fi
  log "Creating the iris-grader agent and key for Ascend's Argus v3 grading (tenant ${tenant})..."
  onboard="$(registry_call "${tenant}" POST /api/v3/onboard/custom-agent \
    '{"label":"iris-grader","mode":"api","fields":{"archetype":"chat_assistant"}}' "iris-grader-${CLUSTER_NAME}")" || { log "WARNING: could not create the iris-grader agent: Ascend's Argus-based grading stays off."; return 0; }
  key="$(printf '%s' "${onboard}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("api_key",""))' 2>/dev/null || true)"
  if [[ -z "${key}" ]]; then
    # The agent already existed (the key is returned only once): read its active key back.
    iid="$(printf '%s' "${onboard}" | python3 -c 'import json,sys; print((json.load(sys.stdin).get("integration") or {}).get("id",""))' 2>/dev/null || true)"
    [[ -n "${iid}" ]] || { log "WARNING: the registry's onboarding answer had no integration id: Ascend's Argus-based grading stays off."; return 0; }
    keys="$(registry_call "${tenant}" GET "/api/v3/integrations/${iid}/keys")" || { log "WARNING: could not list the iris-grader keys."; return 0; }
    kid="$(printf '%s' "${keys}" | python3 -c '
import json, sys
d = json.load(sys.stdin)
rows = d.get("data", d) if isinstance(d, dict) else d
print(next((k["id"] for k in rows if k.get("status") == "active"), ""))' 2>/dev/null || true)"
    [[ -n "${kid}" ]] || { log "WARNING: the iris-grader agent has no active key: revoke or rotate it in the console, then re-run."; return 0; }
    key="$(registry_call "${tenant}" GET "/api/v3/integrations/${iid}/keys/${kid}/reveal" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("api_key",""))' 2>/dev/null || true)"
  fi
  if [[ "${key}" != sk_agt_* ]]; then
    log "WARNING: no usable iris-grader key came back: Ascend's Argus-based grading stays off."
    return 0
  fi
  if ! iris_grader_key_accepted "${key}"; then
    log "WARNING: Argus v3 has not accepted the iris-grader key yet (its configuration may still be propagating). Not stored: Ascend's Argus-based grading stays off. Re-run --phase straiker-ascend in a few minutes."
    return 0
  fi
  patch_shared_secret "ARGUS_V3_API_KEY" "${key}"
  IRIS_GRADER_KEY_CHANGED=true
  log "Stored the iris-grader key as ARGUS_V3_API_KEY: Ascend will grade through Argus v3."
}

# Iris automated red-teaming engine (Straiker's "Ascend" product) — only
# when "ascend" is selected. Runs after straiker-core (shared Postgres via
# straiker-system + frontend's admin-API callback) and straiker-inference
# (needs inference-thanos already resolvable).
phase_straiker_ascend() {
  if [[ ",${PRODUCTS_OPT}," != *",ascend,"* ]]; then
    log "'ascend' not selected — skipping straiker-ascend."
    return
  fi

  require_command helm
  require_command kubectl

  local core_status
  core_status="$(helm status "${APP_RELEASE}" -n "${INFRA_NAMESPACE}" -o json 2>/dev/null \
    | python3 -c 'import json,sys; print(json.load(sys.stdin).get("info",{}).get("status",""))' 2>/dev/null || true)"
  if [[ "${core_status}" != "deployed" ]]; then
    mark_phase_blocked "Release '${APP_RELEASE}' in namespace '${INFRA_NAMESPACE}' is not healthy (status: '${core_status:-not installed}'). straiker-ascend needs straiker-system's shared Postgres and straiker-core's frontend — fix and re-run 'straiker-core' first (--phase straiker-core --rerun-phase)."
    return
  fi

  local ecr_registry
  ecr_registry="$(get_metadata "ecr_registry")"
  if [[ -z "${ecr_registry}" ]]; then
    mark_phase_blocked "Missing ecr_registry from install state. Run phase 'aws-artifacts' first."
    return
  fi

  ensure_k8s_ready_for_charts || return

  # charts/straiker-ascend runs db-migrate as a pre-install/pre-upgrade hook.
  # Hooks run before plain resources, so the chart's own ServiceAccount may not
  # exist yet when the hook Job starts. Pre-create it here with the correct Helm
  # ownership labels so Helm can adopt it without an "invalid ownership metadata"
  # error on subsequent installs/upgrades.
  kubectl create serviceaccount "${ASCEND_SERVICE_ACCOUNT}" \
    -n "${INFRA_NAMESPACE}" --dry-run=client -o yaml \
    | kubectl apply -f - >/dev/null
  kubectl annotate serviceaccount "${ASCEND_SERVICE_ACCOUNT}" -n "${INFRA_NAMESPACE}" \
    "meta.helm.sh/release-name=${ASCEND_RELEASE}" \
    "meta.helm.sh/release-namespace=${INFRA_NAMESPACE}" \
    --overwrite >/dev/null
  kubectl label serviceaccount "${ASCEND_SERVICE_ACCOUNT}" -n "${INFRA_NAMESPACE}" \
    "app.kubernetes.io/managed-by=Helm" \
    --overwrite >/dev/null

  ensure_straiker_chart_repo "${ASCEND_CHART_NAME}"

  # --data-layer: iris's DB is Aurora and its Redis is ElastiCache (TLS). Password from
  # straiker-data's DSN Secret; Aurora requires TLS (the DSNs use sslmode=require).
  local ascend_db_host="postgres.${INFRA_NAMESPACE}.svc.cluster.local"
  local ascend_data_layer_args=()
  if [[ "${DATA_LAYER}" == "true" ]]; then
    # iris lives in the "ascend" Aurora cluster; an install with a single cluster keeps it on "platform".
    ascend_db_host="$(get_metadata "aurora_ascend_endpoint")"
    [[ -n "${ascend_db_host}" ]] || ascend_db_host="$(get_metadata "aurora_endpoint")"
    local ascend_redis_endpoint
    ascend_redis_endpoint="$(get_metadata "data_redis_endpoint")"
    if [[ -z "${ascend_db_host}" || -z "${ascend_redis_endpoint}" ]]; then
      mark_phase_blocked "Missing aurora_endpoint/data_redis_endpoint in install state. Run phase 'aws-data' first."
      return
    fi
    ascend_data_layer_args=(
      --set "db.port=$(get_metadata "aurora_port")"
      --set "db.sslMode=require"
      --set "db.passwordSecret.name=straiker-db-dsn"
      --set "db.passwordSecret.key=PASSWORD_iris"
    )
    # iris's own node-based Valkey (SaaS shape, TLS + AUTH): connection details live in Secrets Manager;
    # copy them into a K8s Secret so the token never appears in Helm values or the pod spec.
    # Without it (older stack), fall back to the shared serverless cache.
    local iris_redis_secret
    iris_redis_secret="$(get_metadata "iris_redis_secret_name")"
    if [[ -n "${iris_redis_secret}" ]]; then
      ensure_iris_redis_secret "${iris_redis_secret}" || return
      ascend_data_layer_args+=(--set "redis.existingSecret.name=iris-redis")
    else
      ascend_data_layer_args+=(--set-string "redis.url=rediss://${ascend_redis_endpoint}:6379")
    fi
  fi

  # Argus v3 for the graders (the only Argus engine on-prem): the in-cluster api-gateway (plain HTTP behind the NLB, Service port 443).
  # Iris uses it only when the iris-grader key (ARGUS_V3_API_KEY in straiker-secrets) exists; without a key, or without the data layer (no Argus
  # v3), its Argus-based grading is switched off (such results are unknown and excluded from scoring) instead of retrying a missing engine.
  local ascend_v3_args=()
  if [[ "${DATA_LAYER}" == "true" ]]; then
    ascend_v3_args=(--set-string "argus.v3.endpoint=http://api-gateway.${INFRA_NAMESPACE}.svc.cluster.local:443/api/v3/detect")
    if [[ -n "${ARGUS_V3_GRADER_KEY:-}" ]]; then
      store_supplied_iris_grader_key "${ARGUS_V3_GRADER_KEY}"
    else
      # Create the iris-grader agent and key ourselves (idempotent, never aborts the install), then see whether a key is stored.
      ensure_iris_grader_key
    fi
  fi
  if ! kubectl get secret "${SHARED_SECRETS_NAME}" -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.ARGUS_V3_API_KEY}' 2>/dev/null | grep -q .; then
    ascend_v3_args+=(--set "argus.enabled=false")
    log "NOTE: no iris-grader key (ARGUS_V3_API_KEY): Ascend's Argus-based grading is off until it exists. Re-run --phase straiker-ascend (the key is created automatically with --data-layer), or mint it by hand (runbook 'Ascend on Argus v3') and set ARGUS_V3_GRADER_KEY."
  fi
  # Workers that were already running read the key at start: roll them when this run stored a new one (a fresh install starts them with it).
  local ascend_existed=false
  kubectl get deploy straiker-ascend-probe-worker -n "${INFRA_NAMESPACE}" >/dev/null 2>&1 && ascend_existed=true

  local cmd=(
    helm upgrade --install "${ASCEND_RELEASE}" "$(chart_ref "${ASCEND_CHART_NAME}")"
    --namespace "${INFRA_NAMESPACE}"
    --create-namespace
    --set "global.dockerRegistry=$(docker_registry_with_prefix "${ecr_registry}")"
    --set-string "db.host=${ascend_db_host}"
    --wait
    --timeout "${HELM_TIMEOUT}"
  )
  if production_sizing; then
    # control plane 2, probe workers 4, recon and report workers 2; each autoscales from there (needs the metrics API).
    cmd+=(--set "controlPlane.replicaCount=2" --set "controlPlane.hpa.enabled=true" --set "controlPlane.hpa.minReplicas=2"
      --set "probeWorker.replicaCount=4" --set "probeWorker.hpa.enabled=true" --set "probeWorker.hpa.minReplicas=4"
      --set "reconWorker.replicaCount=2" --set "reconWorker.hpa.enabled=true" --set "reconWorker.hpa.minReplicas=2"
      --set "reportWorker.replicaCount=2" --set "reportWorker.hpa.enabled=true" --set "reportWorker.hpa.minReplicas=2")
  fi
  [[ "${ASCEND_ADJUSTMENT_WORKER}" == true ]] && set_metadata "ascend_adjustment_worker" "true"
  [[ "$(get_metadata "ascend_adjustment_worker")" == "true" ]] && cmd+=(--set "adjustmentWorker.enabled=true")
  cmd+=("${ascend_data_layer_args[@]+"${ascend_data_layer_args[@]}"}")
  cmd+=("${ascend_v3_args[@]+"${ascend_v3_args[@]}"}")
  # See helm_ssa_conflict_flags's declaration above for why these can't just
  # always be passed, and why they must be passed together. (Note: `kubectl
  # patch --type=json remove metadata/managedFields` does NOT work as an
  # alternative fix on Helm 4 -- the API server recomputes managedFields from
  # the request and ignores a direct edit to that field.)
  helm_ssa_conflict_flags && cmd+=(--server-side=true --force-conflicts)
  if [[ -n "${CHART_VERSION}" ]]; then
    cmd+=(--version "${CHART_VERSION}")
  fi

  # trial-key routes straiker-ascend's own bifrost calls straight at
  # Straiker's hosted gateway instead of the in-cluster bifrost -- base URL
  # fetched from the artifact broker alongside the virtual key itself (see
  # AI_TRIAL_BIFROST_BASE_URL's declaration + phase_ai_provider_secrets,
  # which stores the matching BIFROST_API_KEY). own-keys/bedrock need no
  # override here — the default (empty) resolves to the in-cluster bifrost
  # Service, which phase_straiker_core/phase_ai_provider_secrets already
  # configured.
  if [[ "${AI_PROVIDER_MODE}" == "trial-key" ]]; then
    cmd+=(--set "bifrost.baseUrl=${AI_TRIAL_BIFROST_BASE_URL}")
  fi

  # bedrock: iris's resolver (iris/generators/llm/resolver.py) refuses to
  # pick a (provider, model) not explicitly allow-listed in
  # SYS__AVAILABLE_MODELS, even though bifrost itself would happily route
  # to it — without this, every AI-driven feature (not just the recon
  # agent) fails outright in bedrock mode. Pinned to the exact two model
  # IDs the codebase ever asks for today, by their bare logical name (see
  # resolver.BEDROCK_MODEL_IDS) — NOT the ARN-versioned AWS id or any
  # inference-profile prefix, both of which resolver.py stitches on itself
  # from SYS__BEDROCK_INFERENCE_PROFILE (set below) at call time. The
  # installer grants pod IAM access; AWS still needs the selected Bedrock
  # models enabled for the account.
  if [[ "${AI_PROVIDER_MODE}" == "bedrock" ]]; then
    cmd+=(--set "availableModels[0]=bedrock/claude-haiku-4-5")
    cmd+=(--set "availableModels[1]=bedrock/claude-sonnet-4-6")
    local bedrock_inference_profile
    bedrock_inference_profile="$(get_metadata "bedrock_inference_profile")"
    if [[ -n "${bedrock_inference_profile}" ]]; then
      cmd+=(--set "bedrockInferenceProfile=${bedrock_inference_profile}")
    fi
  fi

  # EDGE_TYPE=none/alb/xalb/tailscale + a captured CUSTOM_ORIGIN_DOMAIN:
  # dataExfiltrationEndpoint/corsAllowOrigins otherwise default to the same
  # Caddy-style formula as straiker-frontend.frontend.origin above (see this
  # chart's own "ascend.externalUrl"/"ascend.frontendOrigin" helpers) —
  # override with the real hostname for the same reason. See
  # CUSTOM_ORIGIN_DOMAIN's declaration.
  if [[ "${EDGE_TYPE}" == "none" || "${EDGE_TYPE}" == "alb" || "${EDGE_TYPE}" == "xalb" || "${EDGE_TYPE}" == "tailscale" ]]; then
    local custom_domain
    custom_domain="$(get_metadata "custom_domain")"
    if [[ -n "${custom_domain}" ]]; then
      cmd+=(--set "dataExfiltrationEndpoint=https://$(custom_domain_hostname straiker-ascend)")
      cmd+=(--set "corsAllowOrigins=https://$(custom_domain_hostname straiker)")
    elif [[ "${EDGE_TYPE}" == "alb" || "${EDGE_TYPE}" == "xalb" || "${EDGE_TYPE}" == "tailscale" ]]; then
      mark_phase_blocked "Missing custom_domain from install state. Re-run with --edge-type ${EDGE_TYPE} so it's captured."
      return
    fi
  fi

  "${cmd[@]}" || return
  if [[ "${IRIS_GRADER_KEY_CHANGED}" == true && "${ascend_existed}" == true ]]; then
    log "Rolling Ascend's probe and recon workers so they pick up the iris-grader key (one pod at a time)."
    kubectl -n "${INFRA_NAMESPACE}" rollout restart deploy/straiker-ascend-probe-worker deploy/straiker-ascend-recon-worker >/dev/null || true
  fi
  # The workers no longer point at Argus v1: the old release (installs made before its removal) can go.
  retire_defend_v1
  apply_ha_pdbs "${INFRA_NAMESPACE}" straiker-edge
}

# Tailscale Kubernetes operator (third-party chart, not Straiker's) — only
# runs when EDGE_TYPE=tailscale. Watches straiker-edge's Service for the
# tailscale.com/expose: "true" annotation and exposes it onto the tailnet at
# L3 (no IngressClass involved — see charts/straiker-edge's templates/
# service.yaml). Runs after shared-secrets (needs SHARED_SECRETS_NAME to
# already exist) and before straiker-edge (which depends on this release
# being healthy).
phase_tailscale_operator() {
  if [[ "${EDGE_TYPE}" != "tailscale" ]]; then
    log "Edge type is '${EDGE_TYPE:-none}', not 'tailscale' — skipping the Tailscale operator."
    return
  fi

  require_command helm
  require_command kubectl

  if ! kubectl get secret "${SHARED_SECRETS_NAME}" -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then
    mark_phase_blocked "Secret '${SHARED_SECRETS_NAME}' doesn't exist yet. Run phase 'shared-secrets' first."
    return
  fi

  ensure_k8s_ready_for_charts || return

  if [[ -n "${TAILSCALE_OAUTH_CLIENT_ID}" && -n "${TAILSCALE_OAUTH_CLIENT_SECRET}" ]]; then
    patch_shared_secret "TAILSCALE_OAUTH_CLIENT_ID" "${TAILSCALE_OAUTH_CLIENT_ID}"
    patch_shared_secret "TAILSCALE_OAUTH_CLIENT_SECRET" "${TAILSCALE_OAUTH_CLIENT_SECRET}"
    log "Stored the Tailscale OAuth client in '${SHARED_SECRETS_NAME}'."
  else
    log "No new Tailscale OAuth client to store (already present in '${SHARED_SECRETS_NAME}', or none captured)."
  fi

  local client_id client_secret
  client_id="$(kubectl get secret "${SHARED_SECRETS_NAME}" -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.TAILSCALE_OAUTH_CLIENT_ID}' 2>/dev/null | base64 -d || true)"
  client_secret="$(kubectl get secret "${SHARED_SECRETS_NAME}" -n "${INFRA_NAMESPACE}" -o jsonpath='{.data.TAILSCALE_OAUTH_CLIENT_SECRET}' 2>/dev/null | base64 -d || true)"
  if [[ -z "${client_id}" || -z "${client_secret}" ]]; then
    mark_phase_blocked "No Tailscale OAuth client in '${SHARED_SECRETS_NAME}'. Re-run with --edge-type tailscale and TAILSCALE_OAUTH_CLIENT_ID/TAILSCALE_OAUTH_CLIENT_SECRET set (or answer the prompts), or seed the secret directly: kubectl patch secret ${SHARED_SECRETS_NAME} -n ${INFRA_NAMESPACE} --type=merge -p '{\"stringData\":{\"TAILSCALE_OAUTH_CLIENT_ID\":\"...\",\"TAILSCALE_OAUTH_CLIENT_SECRET\":\"...\"}}'."
    return
  fi

  helm repo add --force-update "${TAILSCALE_HELM_REPO_NAME}" "${TAILSCALE_HELM_REPO_URL}" >/dev/null
  helm repo update "${TAILSCALE_HELM_REPO_NAME}" >/dev/null

  local cmd=(
    helm upgrade --install "${TAILSCALE_OPERATOR_RELEASE}" "${TAILSCALE_HELM_REPO_NAME}/tailscale-operator"
    --namespace "${TAILSCALE_OPERATOR_NAMESPACE}"
    --create-namespace
    --wait
    --timeout "${HELM_TIMEOUT}"
    --set-string "oauth.clientId=${client_id}"
    --set-string "oauth.clientSecret=${client_secret}"
  )
  # The chart's own defaults (operatorConfig.defaultTags=tag:k8s-operator,
  # proxyConfig.defaultTags=tag:k8s) already match what
  # examples/edge/tailscale.md walks customers through setting up
  # themselves — no override needed, always bring-your-own now.
  "${cmd[@]}"
}

# Installs the AWS Load Balancer Controller itself via its Helm chart —
# relevant for EDGE_TYPE=alb or xalb (both render an ALB Ingress).
# terraform/aws/edge's alb_controller.tf (run by phase_edge_infra, which
# must run first) creates the IAM role/Pod Identity association this needs;
# this phase just points the chart at the matching ServiceAccount name (Pod
# Identity binds by namespace+name, no annotation needed, unlike IRSA).
# Skips entirely if an 'alb' IngressClass already exists — could be
# ours from a prior run (safe/idempotent to leave alone) or a customer's own
# pre-existing controller for other workloads on this cluster (installing a
# second, differently-configured controller managing the same IngressClass
# would race/conflict with it rather than coexist).
phase_alb_controller() {
  if [[ "${EDGE_TYPE}" != "alb" && "${EDGE_TYPE}" != "xalb" ]]; then
    log "Edge type is '${EDGE_TYPE:-none}', not 'alb'/'xalb' — skipping the AWS Load Balancer Controller."
    set_phase_status "${CURRENT_PHASE}" "skipped" "EDGE_TYPE not alb/xalb."
    return
  fi

  require_command helm
  require_command kubectl
  ensure_k8s_ready_for_charts || return

  if kubectl get ingressclass alb >/dev/null 2>&1; then
    log "IngressClass 'alb' already exists — assuming a controller is already managing it (ours from a prior run, or a pre-existing one). Skipping install to avoid a conflicting second controller. If this is stale/broken, delete it and re-run this phase."
    set_phase_status "${CURRENT_PHASE}" "skipped" "IngressClass 'alb' already exists."
    return
  fi

  local role_arn
  role_arn="$(get_metadata "alb_controller_role_arn")"
  if [[ -z "${role_arn}" ]]; then
    mark_phase_blocked "Missing alb_controller_role_arn from install state. Re-run phase 'edge-infra' first (--phase edge-infra --rerun-phase)."
    return
  fi

  local cluster_name
  cluster_name="$(get_metadata "cluster_name")"

  local alb_chart
  alb_chart="$(third_party_chart aws-load-balancer-controller "${ALB_CONTROLLER_VERSION}" "${ALB_CONTROLLER_HELM_REPO_NAME}" "${ALB_CONTROLLER_HELM_REPO_URL}")" || return

  # This phase runs before Karpenter has any NodePool (straiker-system creates them later), so on a fresh cluster the only nodes are
  # the tainted system nodes (CriticalAddonsOnly): without this toleration the controller pods stay Pending until Helm's wait times
  # out ("context deadline exceeded"). Same reason as the external-secrets phase.
  local alb_image_args=() arg
  while IFS= read -r arg; do alb_image_args+=("${arg}"); done < <(third_party_image_args aws-load-balancer-controller)
  # Air-gapped: Shield and WAF have no VPC endpoint, so the controller must not call them (the installer attaches the WAF from this
  # machine, airgap_associate_waf, instead of the controller). Region and VPC are given so it does not ask the EC2 metadata or the API for them.
  local alb_airgap_args=()
  if airgap_on; then
    alb_airgap_args=(--set "enableShield=false" --set "enableWaf=false" --set "enableWafv2=false" --set "region=${AWS_REGION}")
    local alb_vpc
    alb_vpc="$(aws eks describe-cluster --name "${cluster_name}" --region "${AWS_REGION}" --query 'cluster.resourcesVpcConfig.vpcId' --output text 2>/dev/null || true)"
    [[ -z "${alb_vpc}" || "${alb_vpc}" == None ]] || alb_airgap_args+=(--set "vpcId=${alb_vpc}")
  fi
  helm upgrade --install "${ALB_CONTROLLER_RELEASE}" "${alb_chart}" \
    --version "${ALB_CONTROLLER_VERSION}" \
    --namespace "${ALB_CONTROLLER_NAMESPACE}" \
    --create-namespace \
    --set "clusterName=${cluster_name}" \
    ${alb_airgap_args[@]+"${alb_airgap_args[@]}"} \
    --set "serviceAccount.create=true" \
    --set "serviceAccount.name=${ALB_CONTROLLER_SERVICE_ACCOUNT}" \
    --set-string "tolerations[0].key=CriticalAddonsOnly" \
    --set-string "tolerations[0].operator=Equal" \
    --set-string "tolerations[0].value=true" \
    --set-string "tolerations[0].effect=NoSchedule" \
    ${alb_image_args[@]+"${alb_image_args[@]}"} \
    --wait \
    --timeout "${HELM_TIMEOUT}"
  gateway_adopt_lb_controller || return 0 # blocked: it says why
}

# Installs ExternalDNS via its Helm chart — only relevant for EDGE_TYPE=xalb
# with Route53 automation opted into (XALB_ROUTE53_AUTOMATION, resolved by
# capture_install_config's xalb block). terraform/aws/edge's
# external_dns.tf (run by phase_edge_infra, which must run first) creates
# the IAM role/Pod Identity association this needs. Skips (idempotent) if
# an 'external-dns' Deployment already exists — same reasoning as
# phase_alb_controller's IngressClass check: could be ours from a prior
# run, or a pre-existing one managing other DNS on this cluster that a
# second, differently-configured instance would conflict with.
phase_external_dns() {
  local private_dns=false
  case "$(private_zone_mode)" in create | existing) [[ "${EDGE_TYPE}" == "alb" ]] && private_dns=true ;; esac
  if [[ "${private_dns}" != "true" && ( "${EDGE_TYPE}" != "xalb" || "$(get_metadata "xalb_route53_automation")" != "true" ) ]]; then
    log "Skipping ExternalDNS — only needed for edge type 'xalb' with Route53 automation enabled, or --dns-mode private with a zone in this account."
    set_phase_status "${CURRENT_PHASE}" "skipped" "Not applicable for this edge type/Route53 choice."
    return
  fi

  if airgap_on; then
    # Route 53 has no VPC endpoint: the ExternalDNS pod could not reach it. This installer writes the records itself, from this
    # machine, in the final DNS check (airgap_write_private_dns_records).
    log "Skipping ExternalDNS (air-gapped: Route 53 is not reachable from the cluster); the installer writes the DNS records itself."
    set_phase_status "${CURRENT_PHASE}" "skipped" "Air-gapped: records are written by the installer."
    return
  fi

  require_command helm
  require_command kubectl
  ensure_k8s_ready_for_charts || return

  if kubectl get deployment -n "${EXTERNAL_DNS_NAMESPACE}" external-dns >/dev/null 2>&1; then
    log "Deployment 'external-dns' already exists in namespace '${EXTERNAL_DNS_NAMESPACE}' — assuming it's already managing DNS (ours from a prior run, or a pre-existing one). Skipping install to avoid a conflicting second instance."
    set_phase_status "${CURRENT_PHASE}" "skipped" "external-dns Deployment already exists."
    return
  fi

  local role_arn
  role_arn="$(get_metadata "external_dns_role_arn")"
  if [[ -z "${role_arn}" ]]; then
    mark_phase_blocked "Missing external_dns_role_arn from install state. Re-run phase 'edge-infra' first (--phase edge-infra --rerun-phase)."
    return
  fi

  local domain
  domain="$(get_metadata "custom_domain")"
  local cluster_name
  cluster_name="$(get_metadata "cluster_name")"

  local external_dns_chart
  external_dns_chart="$(third_party_chart external-dns "${EXTERNAL_DNS_VERSION}" "${EXTERNAL_DNS_HELM_REPO_NAME}" "${EXTERNAL_DNS_HELM_REPO_URL}")" || return

  # Private DNS mode: only look at private zones, and only at ours (a customer may have other zones in the account).
  local zone_args=()
  if [[ "${private_dns}" == "true" ]]; then
    zone_args=(--set "extraArgs[0]=--aws-zone-type=private" --set "extraArgs[1]=--zone-id-filter=$(get_metadata "private_zone_id")")
  fi

  local external_dns_image_args=() arg
  while IFS= read -r arg; do external_dns_image_args+=("${arg}"); done < <(third_party_image_args external-dns)
  helm upgrade --install "${EXTERNAL_DNS_RELEASE}" "${external_dns_chart}" \
    ${zone_args[@]+"${zone_args[@]}"} \
    ${external_dns_image_args[@]+"${external_dns_image_args[@]}"} \
    --version "${EXTERNAL_DNS_VERSION}" \
    --namespace "${EXTERNAL_DNS_NAMESPACE}" \
    --create-namespace \
    --set "provider.name=aws" \
    --set "policy=upsert-only" \
    --set "txtOwnerId=${cluster_name}" \
    --set "domainFilters[0]=${domain}" \
    --set "serviceAccount.create=true" \
    --set "serviceAccount.name=${EXTERNAL_DNS_SERVICE_ACCOUNT}" \
    --wait \
    --timeout "${HELM_TIMEOUT}"
}

# terraform/aws/edge — runs for every EDGE_TYPE=alb/xalb install. Always
# creates the AWS Load Balancer Controller's IAM role (phase_alb_controller
# needs this regardless of anything else). No self-signed certificate for
# either edge type — both require an explicit --alb-certificate-arn by
# default (see capture_install_config's alb/xalb blocks); xalb's opt-in
# --xalb-route53 instead auto-issues+validates a real ACM certificate via
# Route53 DNS validation and skips the ARN requirement, for the common case
# where the domain's zone is in this same AWS account. alb also gets an
# optional tiny SSM-accessible verification bastion when requested. Runs before
# phase_alb_controller/phase_external_dns/phase_straiker_edge so
# alb_controller_role_arn/alb_certificate_arn/external_dns_role_arn are
# populated by the time those need them. Uses Terraform (not raw `aws` CLI
# calls) so uninstall-straiker.sh's `tofu destroy` can clean all of this up
# too.
phase_edge_infra() {
  require_command aws
  require_command tofu

  if [[ "${EDGE_TYPE}" != "alb" && "${EDGE_TYPE}" != "xalb" && "${EDGE_TYPE}" != "tailscale" ]]; then
    log "Edge type is '${EDGE_TYPE:-none}', not 'alb'/'xalb'/'tailscale' — skipping edge infra."
    set_phase_status "${CURRENT_PHASE}" "skipped" "EDGE_TYPE not alb/xalb/tailscale."
    return
  fi

  require_terraform_dir "${EDGE_INFRA_SRC}" || return
  sync_terraform_workdir "${EDGE_INFRA_SRC}" "${EDGE_INFRA_DIR}"

  local bucket_name
  bucket_name="$(get_metadata "bootstrap_bucket")"
  if [[ -z "${bucket_name}" ]]; then
    bucket_name="$(resolve_bucket_name)"
  fi
  if ! aws s3api head-bucket --bucket "${bucket_name}" >/dev/null 2>&1; then
    mark_phase_blocked "Bootstrap bucket '${bucket_name}' not found. Run phase 'eks-tfbe' first."
    return
  fi
  tf_state_guard "${bucket_name}" || return 0
  write_edge_infra_backend_config "${bucket_name}"

  # alb/xalb need the ALB controller's IAM role; tailscale needs
  # cert-manager's instead (no ALB controller in that mode at all).
  # alb/xalb each independently opt into a certificate + Route53 zone
  # access via their own --alb-route53/--xalb-route53 flag (alb's never
  # also installs ExternalDNS — see ALB_ROUTE53_AUTOMATION's declaration).
  local enable_alb_controller enable_route53 enable_external_dns enable_cert_manager domain
  case "${EDGE_TYPE}" in
    tailscale)
      enable_alb_controller=false
      enable_route53=false
      enable_external_dns=false
      enable_cert_manager=true
      domain="$(get_metadata "custom_domain")"
      ;;
    alb)
      enable_alb_controller=true
      enable_route53="$([[ "$(get_metadata "alb_route53_automation")" == "true" ]] && echo true || echo false)"
      # Private DNS mode: ExternalDNS writes the records into the private zone (alb otherwise has none to manage).
      case "$(private_zone_mode)" in create | existing) enable_external_dns=true ;; *) enable_external_dns=false ;; esac
      enable_cert_manager=false
      domain="$(get_metadata "custom_domain")"
      ;;
    xalb)
      enable_alb_controller=true
      enable_route53="$([[ "$(get_metadata "xalb_route53_automation")" == "true" ]] && echo true || echo false)"
      enable_external_dns="$([[ "$(get_metadata "xalb_route53_automation")" == "true" ]] && echo true || echo false)"
      enable_cert_manager=false
      domain="$(get_metadata "custom_domain")"
      ;;
    *)
      enable_alb_controller=true
      enable_route53=false
      enable_external_dns=false
      enable_cert_manager=false
      domain=""
      ;;
  esac
  local san_hostnames_json
  san_hostnames_json="$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' \
    "$(custom_domain_hostname straiker)" "$(custom_domain_hostname straiker-ascend)")"

  # AWS WAF for the ALB edge types (waf.tf). Per-host source allowlists: the console hosts get
  # --internal-lb-source-ranges, the api-gateway (when it rides the xalb ALB) gets --gateway-allowed-cidrs. One shared
  # ALB has one security group, so per-host ranges can only be enforced here.
  local enable_waf=false waf_args=() waf_hosts_json='{}'
  if [[ "${EDGE_TYPE}" == "alb" || "${EDGE_TYPE}" == "xalb" ]]; then
    enable_waf=true
    [[ -n "${WAF_RATE_LIMIT}" ]] && set_metadata "waf_rate_limit" "${WAF_RATE_LIMIT}"
    if [[ -n "$(get_metadata "waf_rate_limit")" ]]; then
      waf_args+=(-var="waf_rate_limit=$(get_metadata "waf_rate_limit")")
    fi
    if [[ "${EDGE_TYPE}" == "xalb" ]]; then
      local api_host="" api_cidrs=""
      if gateway_via_alb; then
        api_host="$(get_metadata "gateway_domain")"
        api_cidrs="$(get_metadata "gateway_allowed_cidrs")"
      fi
      waf_hosts_json="$(CONSOLE_CIDRS="$(get_metadata "internal_lb_source_ranges")" API_HOST="${api_host}" API_CIDRS="${api_cidrs}" \
        python3 -c '
import json, os, sys
split = lambda v: [c.strip() for c in v.split(",") if c.strip()]
out = {}
console = split(os.environ["CONSOLE_CIDRS"])
if console:
    for h in sys.argv[1:]:
        out[h] = console
api = split(os.environ["API_CIDRS"])
if os.environ["API_HOST"] and api:
    out[os.environ["API_HOST"]] = api
print(json.dumps(out))
' "$(custom_domain_hostname straiker)" "$(custom_domain_hostname straiker-ascend)")"
    fi
  fi

  # Private zone (terraform/aws/edge/private_zone.tf): created or associated here, because the cluster's VPC exists by now.
  # A zone of another account (private_zone_mode external) is not touched: show_access_info prints what its owner has to do.
  local pz_mode pz_id
  pz_mode="$(private_zone_mode)"
  case "${pz_mode}" in create | existing) ;; *) pz_mode=none ;; esac
  pz_id=""
  [[ "${pz_mode}" == "existing" ]] && pz_id="$(get_metadata "private_zone_id")"
  # The state has to be readable for the check below.
  tofu_init "${EDGE_INFRA_DIR}" -upgrade -input=false -migrate-state -force-copy
  # An existing zone the cluster's VPC is already associated with (the customer did it, or an earlier run): associating again fails
  # with ConflictingDomainExists. Skip the association then, unless this stack already owns it (it is in the state): keeping it
  # there is what lets teardown remove it, and not removing one that is the customer's own.
  local pz_associate=true
  if [[ "${pz_mode}" == "existing" ]]; then
    local pz_vpc pz_vpcs
    pz_vpc="$(aws eks describe-cluster --region "${AWS_REGION}" --name "${CLUSTER_NAME}" --query 'cluster.resourcesVpcConfig.vpcId' --output text 2>/dev/null || true)"
    pz_vpcs="$(aws route53 get-hosted-zone --id "${pz_id}" --query 'VPCs[].VPCId' --output text 2>/dev/null || true)"
    if [[ -n "${pz_vpc}" && " ${pz_vpcs//$'\t'/ } " == *" ${pz_vpc} "* ]]; then
      local pz_state
      pz_state="$(tofu -chdir="${EDGE_INFRA_DIR}" state list 2>/dev/null || true)"
      if [[ "${pz_state}" == *"aws_route53_zone_association.private_existing"* ]]; then
        log "The cluster's VPC ${pz_vpc} is associated with zone ${pz_id} by this install: keeping it."
      else
        pz_associate=false
        log "The cluster's VPC ${pz_vpc} is already associated with zone ${pz_id} (not by this install): leaving that association as it is."
      fi
    fi
  fi

  # Bedrock interface endpoint (opt-in): not created when the VPC already has one for the service (it is the customer's, and a second
  # one with private DNS would be refused). A stack that already owns it keeps it, so that teardown removes it.
  local bve=false bve_vpc bve_existing bve_state
  if [[ "${BEDROCK_VPC_ENDPOINT}" == true || "$(get_metadata "bedrock_vpc_endpoint")" == "true" ]]; then
    bve=true
    bve_state="$(tofu -chdir="${EDGE_INFRA_DIR}" state list 2>/dev/null || true)"
    if [[ "${bve_state}" != *"aws_vpc_endpoint.bedrock_runtime"* ]]; then
      bve_vpc="$(aws eks describe-cluster --region "${AWS_REGION}" --name "${CLUSTER_NAME}" --query 'cluster.resourcesVpcConfig.vpcId' --output text 2>/dev/null || true)"
      bve_existing="$(aws ec2 describe-vpc-endpoints --region "${AWS_REGION}" \
        --filters "Name=vpc-id,Values=${bve_vpc}" "Name=service-name,Values=com.amazonaws.${AWS_REGION}.bedrock-runtime" \
        --query 'VpcEndpoints[0].VpcEndpointId' --output text 2>/dev/null || true)"
      if [[ -n "${bve_existing}" && "${bve_existing}" != "None" ]]; then
        bve=false
        log "The VPC ${bve_vpc} already has a bedrock-runtime endpoint (${bve_existing}): using it, not creating another."
      fi
    fi
    [[ "${bve}" != true ]] || log "Creating the bedrock-runtime VPC endpoint (private DNS) in the cluster's VPC."
  fi

  tofu -chdir="${EDGE_INFRA_DIR}" apply -auto-approve -input=false \
    -var="bedrock_vpc_endpoint=${bve}" \
    -var="private_zone_mode=${pz_mode}" \
    -var="private_zone_id=${pz_id}" \
    -var="private_zone_associate=${pz_associate}" \
    -var="region=${AWS_REGION}" \
    -var="prefix=${TF_PREFIX}" \
    -var="cluster_name=${CLUSTER_NAME}" \
    -var="san_hostnames=${san_hostnames_json}" \
    -var="enable_bastion=$([[ "$(get_metadata "alb_provision_bastion")" == "true" ]] && echo true || echo false)" \
    -var="enable_alb_controller=${enable_alb_controller}" \
    -var="alb_controller_namespace=${ALB_CONTROLLER_NAMESPACE}" \
    -var="alb_controller_service_account_name=${ALB_CONTROLLER_SERVICE_ACCOUNT}" \
    -var="enable_route53_automation=${enable_route53}" \
    -var="domain=${domain}" \
    -var="enable_external_dns=${enable_external_dns}" \
    -var="external_dns_namespace=${EXTERNAL_DNS_NAMESPACE}" \
    -var="external_dns_service_account_name=${EXTERNAL_DNS_SERVICE_ACCOUNT}" \
    -var="enable_cert_manager_route53=${enable_cert_manager}" \
    -var="cert_manager_namespace=${CERT_MANAGER_NAMESPACE}" \
    -var="cert_manager_service_account_name=${CERT_MANAGER_SERVICE_ACCOUNT}" \
    -var="enable_waf=${enable_waf}" \
    -var="waf_host_allowlists=${waf_hosts_json}" \
    ${waf_args[@]+"${waf_args[@]}"}

  if [[ "${pz_mode}" != "none" ]]; then
    set_metadata "private_zone_id" "$(tofu -chdir="${EDGE_INFRA_DIR}" output -raw private_zone_id)"
  fi
  if dns_private; then
    set_metadata "private_zone_vpc_id" "$(tofu -chdir="${EDGE_INFRA_DIR}" output -raw private_zone_vpc_id 2>/dev/null || true)"
  fi
  set_metadata "waf_web_acl_arn" "$(tofu -chdir="${EDGE_INFRA_DIR}" output -raw waf_web_acl_arn 2>/dev/null || true)"
  set_metadata "waf_log_group" "$(tofu -chdir="${EDGE_INFRA_DIR}" output -raw waf_log_group_name 2>/dev/null || true)"
  [[ -n "$(get_metadata "waf_web_acl_arn")" ]] && log "AWS WAF Web ACL: $(get_metadata "waf_web_acl_arn") (logs: CloudWatch $(get_metadata "waf_log_group"))."

  local controller_role_arn dns_cert_arn bastion_id external_dns_role_arn cert_manager_role_arn route53_zone_id
  controller_role_arn="$(tofu -chdir="${EDGE_INFRA_DIR}" output -raw alb_controller_role_arn)"
  dns_cert_arn="$(tofu -chdir="${EDGE_INFRA_DIR}" output -raw dns_validated_certificate_arn)"
  bastion_id="$(tofu -chdir="${EDGE_INFRA_DIR}" output -raw bastion_instance_id)"
  external_dns_role_arn="$(tofu -chdir="${EDGE_INFRA_DIR}" output -raw external_dns_role_arn)"
  cert_manager_role_arn="$(tofu -chdir="${EDGE_INFRA_DIR}" output -raw cert_manager_role_arn)"
  route53_zone_id="$(tofu -chdir="${EDGE_INFRA_DIR}" output -raw route53_hosted_zone_id)"
  if [[ -n "${controller_role_arn}" ]]; then
    set_metadata "alb_controller_role_arn" "${controller_role_arn}"
  fi
  if [[ -n "${dns_cert_arn}" ]]; then
    set_metadata "alb_certificate_arn" "${dns_cert_arn}"
  fi
  if [[ -n "${bastion_id}" ]]; then
    set_metadata "alb_bastion_instance_id" "${bastion_id}"
  fi
  if [[ -n "${external_dns_role_arn}" ]]; then
    set_metadata "external_dns_role_arn" "${external_dns_role_arn}"
  fi
  if [[ -n "${cert_manager_role_arn}" ]]; then
    set_metadata "cert_manager_role_arn" "${cert_manager_role_arn}"
  fi
  if [[ -n "${route53_zone_id}" ]]; then
    set_metadata "tailscale_hosted_zone_id" "${route53_zone_id}"
  fi

  if [[ -n "${dns_cert_arn}" ]]; then
    log "Issued a real, DNS-validated certificate: ${dns_cert_arn} — no browser warning."
  fi
  if [[ -n "${bastion_id}" ]]; then
    log ""
    log "Bastion '${bastion_id}' provisioned for pre-handoff verification. Connect with:"
    log "  aws ssm start-session --target ${bastion_id} --document-name AWS-StartPortForwardingSessionToRemoteHost \\"
    log "    --parameters '{\"host\":[\"<alb-dns-name>\"],\"portNumber\":[\"443\"],\"localPortNumber\":[\"8443\"]}'"
    log "then browse to https://localhost:8443 (real certificate — no browser warning to expect)."
  fi
}

# cert-manager (third-party chart, not Straiker's) — only runs when
# EDGE_TYPE=tailscale. Only installs the controller/CRDs; the
# ClusterIssuer/Certificate that actually request a certificate come from
# charts/straiker-edge itself (templates/cert-manager.yaml), applied by
# phase_straiker_edge below. Needs the IAM role phase_edge_infra creates
# (cert_manager.tf) through Pod Identity — runs after it, before
# straiker-edge (whose Certificate needs cert-manager's CRDs to already be
# registered). Skips if already healthy.
phase_cert_manager() {
  if [[ "${EDGE_TYPE}" != "tailscale" ]]; then
    log "Edge type is '${EDGE_TYPE:-none}', not 'tailscale' — skipping cert-manager."
    set_phase_status "${CURRENT_PHASE}" "skipped" "EDGE_TYPE not tailscale."
    return
  fi

  require_command helm
  require_command kubectl

  local status
  status="$(helm status "${CERT_MANAGER_RELEASE}" -n "${CERT_MANAGER_NAMESPACE}" -o json 2>/dev/null \
    | python3 -c 'import json,sys; print(json.load(sys.stdin).get("info",{}).get("status",""))' 2>/dev/null || true)"
  if [[ "${status}" == "deployed" ]]; then
    log "cert-manager already installed and healthy — skipping."
    return
  fi

  ensure_k8s_ready_for_charts || return

  helm repo add --force-update "${CERT_MANAGER_HELM_REPO_NAME}" "${CERT_MANAGER_HELM_REPO_URL}" >/dev/null
  helm repo update "${CERT_MANAGER_HELM_REPO_NAME}" >/dev/null

  helm upgrade --install "${CERT_MANAGER_RELEASE}" "${CERT_MANAGER_HELM_REPO_NAME}/cert-manager" \
    --namespace "${CERT_MANAGER_NAMESPACE}" \
    --create-namespace \
    --wait \
    --timeout "${HELM_TIMEOUT}" \
    --set crds.enabled=true
}

# Thin TLS edge (charts/straiker-edge) — always runs (frontend needs it
# regardless of product selection). Depends only on straiker-core's frontend
# Service existing.
phase_straiker_edge() {
  require_command helm
  require_command kubectl

  local core_status
  core_status="$(helm status "${APP_RELEASE}" -n "${INFRA_NAMESPACE}" -o json 2>/dev/null \
    | python3 -c 'import json,sys; print(json.load(sys.stdin).get("info",{}).get("status",""))' 2>/dev/null || true)"
  if [[ "${core_status}" != "deployed" ]]; then
    mark_phase_blocked "Release '${APP_RELEASE}' in namespace '${INFRA_NAMESPACE}' is not healthy (status: '${core_status:-not installed}'). straiker-edge routes to its frontend Service — fix and re-run 'straiker-core' first (--phase straiker-core --rerun-phase)."
    return
  fi

  if [[ "${EDGE_TYPE}" == "none" ]]; then
    log "Edge type is 'none' — skipping straiker-edge entirely. Point your own ingress/LoadBalancer at straiker-frontend-service and straiker-ascend-control-plane directly."
    if identity_keycloak; then
      log "NOTE  --identity keycloak: your ingress must also route <console host>/auth and /auth/* to Service keycloak:8080 (namespace ${INFRA_NAMESPACE}),"
      log "      and answer 404 for /auth/admin and /auth/realms/master (Keycloak's own admin console stays off the network)."
    fi
    return
  fi

  if [[ "${EDGE_TYPE}" == "tailscale" ]]; then
    local operator_status cert_manager_status
    operator_status="$(helm status "${TAILSCALE_OPERATOR_RELEASE}" -n "${TAILSCALE_OPERATOR_NAMESPACE}" -o json 2>/dev/null \
      | python3 -c 'import json,sys; print(json.load(sys.stdin).get("info",{}).get("status",""))' 2>/dev/null || true)"
    if [[ "${operator_status}" != "deployed" ]]; then
      mark_phase_blocked "Release '${TAILSCALE_OPERATOR_RELEASE}' in namespace '${TAILSCALE_OPERATOR_NAMESPACE}' is not healthy (status: '${operator_status:-not installed}'). straiker-edge's Service needs it to expose itself onto the tailnet — fix and re-run 'tailscale-operator' first (--phase tailscale-operator --rerun-phase)."
      return
    fi
    cert_manager_status="$(helm status "${CERT_MANAGER_RELEASE}" -n "${CERT_MANAGER_NAMESPACE}" -o json 2>/dev/null \
      | python3 -c 'import json,sys; print(json.load(sys.stdin).get("info",{}).get("status",""))' 2>/dev/null || true)"
    if [[ "${cert_manager_status}" != "deployed" ]]; then
      mark_phase_blocked "Release '${CERT_MANAGER_RELEASE}' in namespace '${CERT_MANAGER_NAMESPACE}' is not healthy (status: '${cert_manager_status:-not installed}'). straiker-edge's Certificate needs cert-manager's CRDs/controller running — fix and re-run 'cert-manager' first (--phase cert-manager --rerun-phase)."
      return
    fi
  fi

  if [[ "${EDGE_TYPE}" == "alb" ]]; then
    # No --internal-lb-source-ranges given at capture time (see
    # capture_install_config's alb block) — resolve it here instead, now
    # that the EKS cluster actually exists to look up. Defaulting to the
    # cluster's own VPC CIDR is meaningfully narrow (not 0.0.0.0/0) and
    # naturally covers WorkSpaces Secure Browser's cross-account ENIs, which
    # get addresses from inside this VPC by construction.
    if [[ -z "$(get_metadata "internal_lb_source_ranges")" ]]; then
      require_command aws
      local vpc_id vpc_cidr
      vpc_id="$(aws eks describe-cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" --query 'cluster.resourcesVpcConfig.vpcId' --output text 2>/dev/null || true)"
      if [[ -n "${vpc_id}" && "${vpc_id}" != "None" ]]; then
        # Every range of the VPC (customer VPCs often have secondary ones), comma-separated.
        vpc_cidr="$(aws ec2 describe-vpcs --vpc-ids "${vpc_id}" --region "${AWS_REGION}" \
          --query 'Vpcs[0].CidrBlockAssociationSet[?CidrBlockState.State==`associated`].CidrBlock' --output text 2>/dev/null | tr -s '[:space:]' ',' || true)"
        vpc_cidr="${vpc_cidr#,}"; vpc_cidr="${vpc_cidr%,}"
        # Private DNS mode: users reach the internal ALB from their own network (Transit Gateway/VPN/Direct Connect), the same
        # networks given for the private API endpoint (--api-allowed-cidrs).
        if dns_private && [[ -n "${vpc_cidr}" && -n "$(get_metadata "cluster_api_allowed_cidrs")" ]]; then
          vpc_cidr="$(printf '%s,%s' "${vpc_cidr}" "$(get_metadata "cluster_api_allowed_cidrs")" | tr ',' '\n' | sed '/^$/d' | awk '!seen[$0]++' | paste -sd, -)"
        fi
      fi
      if [[ -n "${vpc_cidr}" && "${vpc_cidr}" != "None" ]]; then
        set_metadata "internal_lb_source_ranges" "${vpc_cidr}"
        log "No --internal-lb-source-ranges given — the ALB allows ${vpc_cidr} (this cluster's VPC$(dns_private && [[ -n "$(get_metadata "cluster_api_allowed_cidrs")" ]] && echo ', plus the --api-allowed-cidrs networks')). Pass --internal-lb-source-ranges to choose others (e.g. a VPN's client CIDR pool)."
      else
        mark_phase_blocked "Could not auto-resolve this cluster's VPC CIDR (describe-cluster/describe-vpcs failed). Pass --internal-lb-source-ranges explicitly and re-run."
        return
      fi
    fi

    if [[ -z "$(get_metadata "custom_domain")" || -z "$(get_metadata "alb_certificate_arn")" || -z "$(get_metadata "internal_lb_source_ranges")" ]]; then
      mark_phase_blocked "Missing custom_domain/alb_certificate_arn/internal_lb_source_ranges from install state. Re-run with --edge-type alb so they're captured."
      return
    fi
  fi

  if [[ "${EDGE_TYPE}" == "xalb" ]]; then
    # No CIDR requirement here, unlike alb — xalb is genuinely public by
    # design, so there's no equivalent "default to something narrow" step.
    if [[ -z "$(get_metadata "custom_domain")" || -z "$(get_metadata "alb_certificate_arn")" ]]; then
      mark_phase_blocked "Missing custom_domain/alb_certificate_arn from install state. Re-run with --edge-type xalb so they're captured (--phase edge-infra --rerun-phase if the certificate specifically is missing)."
      return
    fi
  fi

  require_file_inputs "${VALUES_FILES[@]+"${VALUES_FILES[@]}"}"
  ensure_k8s_ready_for_charts || return

  ensure_straiker_chart_repo "${EDGE_CHART_NAME}"

  if [[ ( "${EDGE_TYPE}" == "alb" || "${EDGE_TYPE}" == "xalb" ) && -z "$(get_metadata "waf_web_acl_arn")" ]]; then
    mark_phase_blocked "No AWS WAF Web ACL in install state for edge type ${EDGE_TYPE}. Re-run phase 'edge-infra' first (--phase edge-infra --rerun-phase)."
    return
  fi
  if gateway_via_alb && [[ -z "$(get_metadata "gateway_domain")" || -z "$(get_metadata "gateway_cert_arn")" ]]; then
    mark_phase_blocked "The api-gateway rides the xalb ALB but its name/certificate is not in install state. Pass --gateway-domain (or --gateway-cert-arn) and re-run phases gateway-cert, platform-services and straiker-edge."
    return
  fi

  local ecr_registry
  ecr_registry="$(get_metadata "ecr_registry")"
  local cmd=(
    helm upgrade --install "${EDGE_RELEASE}" "$(chart_ref "${EDGE_CHART_NAME}")"
    --namespace "${INFRA_NAMESPACE}"
    --create-namespace
    --wait
    --timeout "${HELM_TIMEOUT}"
    --set "edgeType=${EDGE_TYPE}"
  )
  # --identity keycloak: <console>/auth goes to Keycloak (phase identity).
  if identity_keycloak; then
    cmd+=(--set "identity.enabled=true")
    if [[ -n "${CHART_VERSION}" ]]; then
      log "WARN  --identity keycloak with --chart-version ${CHART_VERSION}: straiker-edge comes from the published charts, and only"
      log "      straiker-edge 0.9.0 and later route /auth to Keycloak. With an older one, console sign-in fails (404 on /auth)."
    fi
  fi
  ha_enabled && cmd+=(--set "replicas=2")
  if [[ "${EDGE_TYPE}" == "tailscale" ]]; then
    cmd+=(--set "tailscale.domain=$(get_metadata "custom_domain")")
    cmd+=(--set "tailscale.clusterIssuerEmail=${TAILSCALE_CLUSTER_ISSUER_EMAIL:-$(get_metadata "tailscale_cluster_issuer_email")}")
    cmd+=(--set "tailscale.hostedZoneId=$(get_metadata "tailscale_hosted_zone_id")")
    cmd+=(--set "tailscale.region=${AWS_REGION}")
  fi
  if [[ "${EDGE_TYPE}" == "alb" ]]; then
    cmd+=(--set "alb.domain=$(get_metadata "custom_domain")")
    cmd+=(--set "alb.certificateArn=$(get_metadata "alb_certificate_arn")")
    local alb_cidrs
    alb_cidrs="$(get_metadata "internal_lb_source_ranges")"
    cmd+=(--set-string "alb.inboundCidrs=${alb_cidrs//,/\\,}")
    local alb_subnets
    alb_subnets="$(get_metadata "alb_subnets")"
    if [[ -n "${alb_subnets}" ]]; then
      cmd+=(--set-string "alb.subnets=${alb_subnets//,/\\,}")
    fi
  fi
  if [[ "${EDGE_TYPE}" == "alb" || "${EDGE_TYPE}" == "xalb" ]]; then
    cmd+=(--set-string "waf.webAclArn=$(get_metadata "waf_web_acl_arn")")
  fi
  if [[ "${EDGE_TYPE}" == "xalb" ]]; then
    cmd+=(--set "xalb.domain=$(get_metadata "custom_domain")")
    cmd+=(--set "xalb.certificateArn=$(get_metadata "alb_certificate_arn")")
    # The ALB's security group admits the console ranges, plus the gateway's when it rides this ALB. Ranges for only one
    # of the two cannot go here (they would shut the other out): WAF enforces them per host (phase edge-infra).
    local xalb_cidrs gw_cidrs=""
    xalb_cidrs="$(get_metadata "internal_lb_source_ranges")"
    if gateway_via_alb; then
      gw_cidrs="$(get_metadata "gateway_allowed_cidrs")"
      if [[ -n "${xalb_cidrs}" && -n "${gw_cidrs}" ]]; then
        xalb_cidrs="${xalb_cidrs},${gw_cidrs}"
      else
        xalb_cidrs=""
      fi
      cmd+=(--set-string "xalb.api.host=$(get_metadata "gateway_domain")")
      cmd+=(--set-string "xalb.api.certificateArn=$(get_metadata "gateway_cert_arn")")
    fi
    if [[ -n "${xalb_cidrs}" ]]; then
      cmd+=(--set-string "xalb.inboundCidrs=${xalb_cidrs//,/\\,}")
    fi
  fi
  if [[ -n "${ecr_registry}" ]]; then
    cmd+=(--set "global.dockerRegistry=$(docker_registry_with_prefix "${ecr_registry}")")
  fi
  if [[ -n "${CHART_VERSION}" ]]; then
    cmd+=(--version "${CHART_VERSION}")
  fi

  # Same appDomain as straiker-core, and via the same -f files, so a
  # customer's custom appDomain override (if in a values file used for both)
  # applies consistently to both charts' independently-computed hostnames.
  local values_file
  for values_file in "${VALUES_FILES[@]+"${VALUES_FILES[@]}"}"; do
    cmd+=(-f "${values_file}")
  done
  "${cmd[@]}" || return
  apply_ha_pdbs "${INFRA_NAMESPACE}" straiker-edge
  report_unused_load_balancers

  # The api-gateway on the ALB: wait for the ALB's address, then point the gateway name at it.
  if gateway_via_alb; then
    local alb_host="" n
    for n in $(seq 1 30); do
      alb_host="$(kubectl get ingress "${EDGE_RELEASE}-xalb-api" -n "${INFRA_NAMESPACE}" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null)"
      [[ -n "${alb_host}" ]] && break
      sleep 10
    done
    if [[ -z "${alb_host}" ]]; then
      log "WARNING: the edge ALB has no address yet: check 'kubectl describe ingress ${EDGE_RELEASE}-xalb-api -n ${INFRA_NAMESPACE}', then re-run this phase to point $(get_metadata "gateway_domain") at it."
      return
    fi
    log "api-gateway is served by the edge ALB ${alb_host} (AWS WAF $(get_metadata "waf_web_acl_arn"))."
    gateway_dns_ensure
  fi

  # Air-gapped: the ALB controller cannot attach the Web ACL (no WAFv2 endpoint), so do it from here as soon as the ALB has an address:
  # an ALB serving without it has no managed rules, rate limit or per-host source allowlists.
  if airgap_on && [[ -n "$(get_metadata "waf_web_acl_arn")" ]]; then
    local waf_alb=""
    for _ in $(seq 1 30); do
      waf_alb="$(kubectl get ingress -n "${INFRA_NAMESPACE}" -o jsonpath='{range .items[*]}{.status.loadBalancer.ingress[0].hostname}{"\n"}{end}' 2>/dev/null | awk 'NF {print; exit}')"
      [[ -n "${waf_alb}" ]] && break
      sleep 10
    done
    if [[ -z "${waf_alb}" ]] || ! airgap_associate_waf "${waf_alb}"; then
      mark_phase_blocked "The AWS WAF Web ACL is not attached to the edge load balancer (${waf_alb:-it has no address yet}): it would serve traffic with no WAF rules and no per-host source allowlists. The installer attaches it from this machine (wafv2:AssociateWebACL, elbv2:DescribeLoadBalancers); fix the access or the load balancer (kubectl describe ingress -n ${INFRA_NAMESPACE}) and re-run this phase."
      return
    fi
  fi
}

# CloudWatch for the cluster (terraform/aws/observability): the CloudWatch Observability add-on, alarms and their SNS
# topic. Runs last so the edge ALB exists (its alarms need the ALB's ARN). Re-run it after the edge or the data tier
# changes. EKS only.
# --otel: the collector (chart straiker-otel in namespace observability; IAM through Pod Identity from the observability Terraform)
# and the otel-secret in the app namespace (standard OTEL_* variables pointing at the collector). Services read the secret at start,
# so existing pods pick it up on their next roll (re-run platform-services and straiker-argus-v3).
install_otel_collector() {
  local metric_ns="Straiker/${CLUSTER_NAME}" ns="${INFRA_NAMESPACE}" endpoint
  ensure_k8s_ready_for_charts || return 1
  local chart="${CHARTS_ROOT}/straiker-otel"
  [[ -d "${chart}" ]] || { mark_phase_blocked "charts/straiker-otel not found."; return 1; }
  local registry otel_image otel_tag
  registry="$(docker_registry_with_prefix "$(get_metadata "ecr_registry")")"
  otel_image="aws-observability/aws-otel-collector"
  otel_tag="$(mirrored_image_tag "${otel_image}")"
  if ! aws ecr describe-images --repository-name "${TF_PREFIX}/${otel_image}" --image-ids "imageTag=${otel_tag}" --region "${AWS_REGION}" >/dev/null 2>&1; then
    mark_phase_blocked "The collector image ${otel_image}:${otel_tag} is not in your ECR yet. Run: --phase aws-artifacts,artifacts-sync --rerun-phase (it creates the repo and mirrors the image), then re-run observability."
    return 1
  fi
  log "Installing the OpenTelemetry collector (traces -> X-Ray, metrics -> CloudWatch ${metric_ns})..."
  helm upgrade --install straiker-otel "${chart}" --namespace observability --create-namespace \
    --set-string "image.repository=${registry}/${otel_image}" --set-string "image.tag=${otel_tag}" \
    --set-string "awsRegion=${AWS_REGION}" --set-string "clusterName=${CLUSTER_NAME}" --set-string "metricNamespace=${metric_ns}" \
    --wait --timeout "${HELM_TIMEOUT}" >/dev/null || { mark_phase_blocked "The OpenTelemetry collector did not become ready (kubectl -n observability get pods)."; return 1; }
  endpoint="http://otel-collector.observability.svc.cluster.local:4318"
  kubectl create namespace "${ns}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl create secret generic otel-secret --namespace "${ns}" \
    --from-literal="OTEL_EXPORTER_OTLP_ENDPOINT=${endpoint}" \
    --from-literal="OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf" \
    --from-literal="OTEL_TRACES_EXPORTER=otlp" \
    --from-literal="OTEL_METRICS_EXPORTER=otlp" \
    --from-literal="OTEL_LOGS_EXPORTER=none" \
    --from-literal="OTEL_PROPAGATORS=tracecontext,baggage" \
    --from-literal="OTEL_TRACES_SAMPLER=parentbased_always_on" \
    --from-literal="OTEL_EXPORTER_OTLP_TIMEOUT=5000" \
    --from-literal="OTEL_RESOURCE_ATTRIBUTES=deployment.environment=onprem,straiker.cluster=${CLUSTER_NAME}" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  set_metadata "otel" "true"
  log "OpenTelemetry on: collector otel-collector.observability:4318, secret ${ns}/otel-secret. Re-run platform-services and straiker-argus-v3 to start tracing; view traces in the X-Ray console."
}

phase_observability() {
  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    set_phase_status "${CURRENT_PHASE}" "skipped" "CloudWatch is AWS-only."
    return
  fi
  require_command aws
  require_command tofu
  require_terraform_dir "${OBSERVABILITY_SRC}" || return
  sync_terraform_workdir "${OBSERVABILITY_SRC}" "${OBSERVABILITY_DIR}"

  local bucket_name
  bucket_name="$(get_metadata "bootstrap_bucket")"
  [[ -n "${bucket_name}" ]] || bucket_name="$(resolve_bucket_name)"
  if ! aws s3api head-bucket --bucket "${bucket_name}" >/dev/null 2>&1; then
    mark_phase_blocked "Bootstrap bucket '${bucket_name}' not found. Run phase 'eks-tfbe' first."
    return
  fi
  if ! aws eks describe-addon --cluster-name "${CLUSTER_NAME}" --addon-name eks-pod-identity-agent --region "${AWS_REGION}" >/dev/null 2>&1; then
    mark_phase_blocked "The EKS add-on eks-pod-identity-agent is not installed on '${CLUSTER_NAME}' (the CloudWatch agent authenticates through Pod Identity). Add it: aws eks create-addon --cluster-name ${CLUSTER_NAME} --addon-name eks-pod-identity-agent --region ${AWS_REGION}"
    return
  fi
  tf_state_guard "${bucket_name}" || return 0
  write_observability_backend_config "${bucket_name}"

  # Alarm subscribers: remembered, new ones added.
  local emails
  emails="$(printf '%s,%s' "$(get_metadata "alarm_emails")" "${ALARM_EMAILS}" | tr ',' '\n' | sed 's/^ *//; s/ *$//' | grep -v '^$' | sort -u | paste -sd, - || true)"
  set_metadata "alarm_emails" "${emails}"

  # The edge ALB (alb/xalb), found by its Ingress's address.
  local alb_suffix="" ingress="" alb_dns alb_arn
  case "${EDGE_TYPE}" in
    xalb) ingress="${EDGE_RELEASE}-xalb-frontend" ;;
    alb) ingress="${EDGE_RELEASE}-alb" ;;
  esac
  if [[ -n "${ingress}" ]]; then
    alb_dns="$(kubectl get ingress "${ingress}" -n "${INFRA_NAMESPACE}" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
    if [[ -n "${alb_dns}" ]]; then
      alb_arn="$(aws elbv2 describe-load-balancers --region "${AWS_REGION}" --query "LoadBalancers[?DNSName=='${alb_dns}'].LoadBalancerArn | [0]" --output text 2>/dev/null || true)"
      [[ "${alb_arn}" == arn:* ]] && alb_suffix="${alb_arn#*:loadbalancer/}"
    fi
    [[ -n "${alb_suffix}" ]] || log "WARNING: edge ALB not found (Ingress ${ingress} has no address yet): no ALB alarms. Re-run this phase once it exists."
  fi

  # Aurora clusters of this install: "<cluster>-aurora" and "<cluster>-aurora-<key>".
  local aurora_json
  aurora_json="$(aws rds describe-db-clusters --region "${AWS_REGION}" --query 'DBClusters[].DBClusterIdentifier' --output json 2>/dev/null \
    | CLUSTER="${CLUSTER_NAME}" python3 -c '
import json, os, sys
c = os.environ["CLUSTER"] + "-aurora"
ids = json.load(sys.stdin) if sys.stdin.readable() else []
print(json.dumps(sorted(i for i in ids if i == c or i.startswith(c + "-"))))
' 2>/dev/null || echo '[]')"

  # Opt-in audit trail: a flag turns it on and it is remembered (turning it off means destroying it on purpose).
  local want_flow want_trail flow_traffic trail_multi vpc_id_for_logs="" want_otel
  want_otel="${ENABLE_OTEL:-$(get_metadata "otel")}"
  want_flow="${ENABLE_VPC_FLOW_LOGS:-$(get_metadata "audit_vpc_flow_logs")}"
  want_trail="${ENABLE_CLOUDTRAIL:-$(get_metadata "audit_cloudtrail")}"
  flow_traffic="${FLOW_LOGS_TRAFFIC:-$(get_metadata "audit_flow_logs_traffic")}"
  flow_traffic="${flow_traffic:-ALL}"
  trail_multi="${CLOUDTRAIL_MULTI_REGION:-$(get_metadata "audit_cloudtrail_multi_region")}"
  case "${flow_traffic}" in ALL | ACCEPT | REJECT) ;; *)
    mark_phase_blocked "--flow-logs-traffic must be ALL, ACCEPT or REJECT, got '${flow_traffic}'."
    return
    ;;
  esac
  if [[ "${want_flow}" == true ]]; then
    vpc_id_for_logs="$(aws eks describe-cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" --query 'cluster.resourcesVpcConfig.vpcId' --output text 2>/dev/null || true)"
    if [[ -z "${vpc_id_for_logs}" || "${vpc_id_for_logs}" == "None" ]]; then
      mark_phase_blocked "VPC Flow Logs: could not read the VPC of cluster '${CLUSTER_NAME}'."
      return
    fi
  fi

  local emails_json
  emails_json="$(EMAILS="${emails}" python3 -c 'import json,os; print(json.dumps([e for e in os.environ["EMAILS"].split(",") if e]))')"

  tofu_init "${OBSERVABILITY_DIR}" -upgrade -input=false -migrate-state -force-copy
  local tf_vars=(
    -var="region=${AWS_REGION}"
    -var="cluster_name=${CLUSTER_NAME}"
    -var="alb_arn_suffix=${alb_suffix}"
    -var="aurora_cluster_ids=${aurora_json}"
    -var="alarm_emails=${emails_json}"
    -var="enable_vpc_flow_logs=${want_flow:-false}"
    -var="vpc_id=${vpc_id_for_logs}"
    -var="flow_log_traffic_type=${flow_traffic}"
    -var="enable_cloudtrail=${want_trail:-false}"
    -var="cloudtrail_multi_region=${trail_multi:-false}"
    -var="enable_otel=${want_otel:-false}"
  )

  # Adopt what already exists outside this state (log groups the agent created, an add-on installed by hand), so the
  # apply manages them instead of failing on "already exists".
  local state g
  state="$(tofu -chdir="${OBSERVABILITY_DIR}" state list 2>/dev/null || true)"
  for g in application dataplane host performance; do
    if ! grep -qF "aws_cloudwatch_log_group.container_insights[\"${g}\"]" <<<"${state}" \
      && [[ "$(aws logs describe-log-groups --region "${AWS_REGION}" --log-group-name-prefix "/aws/containerinsights/${CLUSTER_NAME}/${g}" \
        --query "logGroups[?logGroupName=='/aws/containerinsights/${CLUSTER_NAME}/${g}'] | length(@)" --output text 2>/dev/null)" == "1" ]]; then
      log "Adopting existing log group /aws/containerinsights/${CLUSTER_NAME}/${g}."
      tofu -chdir="${OBSERVABILITY_DIR}" import -input=false "${tf_vars[@]}" \
        "aws_cloudwatch_log_group.container_insights[\"${g}\"]" "/aws/containerinsights/${CLUSTER_NAME}/${g}"
    fi
  done
  if ! grep -qF 'aws_eks_addon.cloudwatch_observability' <<<"${state}" \
    && aws eks describe-addon --cluster-name "${CLUSTER_NAME}" --addon-name amazon-cloudwatch-observability --region "${AWS_REGION}" >/dev/null 2>&1; then
    log "Adopting the existing amazon-cloudwatch-observability add-on."
    tofu -chdir="${OBSERVABILITY_DIR}" import -input=false "${tf_vars[@]}" \
      aws_eks_addon.cloudwatch_observability "${CLUSTER_NAME}:amazon-cloudwatch-observability"
  fi

  tofu -chdir="${OBSERVABILITY_DIR}" apply -auto-approve -input=false "${tf_vars[@]}"

  local topic
  topic="$(tofu -chdir="${OBSERVABILITY_DIR}" output -raw alarm_topic_arn 2>/dev/null || true)"
  set_metadata "alarm_topic_arn" "${topic}"
  set_metadata "audit_vpc_flow_logs" "${want_flow:-false}"
  set_metadata "audit_cloudtrail" "${want_trail:-false}"
  set_metadata "audit_flow_logs_traffic" "${flow_traffic}"
  set_metadata "audit_cloudtrail_multi_region" "${trail_multi:-false}"
  if [[ "${want_flow}" == true ]]; then
    log "Audit: VPC Flow Logs (${flow_traffic}) -> CloudWatch Logs group $(tofu -chdir="${OBSERVABILITY_DIR}" output -raw vpc_flow_log_group 2>/dev/null || true)."
  fi
  if [[ "${want_trail}" == true ]]; then
    log "Audit: CloudTrail trail $(tofu -chdir="${OBSERVABILITY_DIR}" output -raw cloudtrail_name 2>/dev/null || true) -> S3 bucket $(tofu -chdir="${OBSERVABILITY_DIR}" output -raw cloudtrail_bucket 2>/dev/null || true) (private, encrypted, log-file validation on)."
    log "NOTE: a second CloudTrail trail in an account that already has one (or an organization trail) is billed; check that you need it."
  fi
  [[ "${want_otel}" == true ]] && { install_otel_collector || return; }
  log "CloudWatch: Container Insights on, container logs in /aws/containerinsights/${CLUSTER_NAME}/application, alarms -> ${topic}."
  if [[ -n "${emails}" ]]; then
    log "MANUAL STEP: each alarm address (${emails}) gets an 'AWS Notification - Subscription Confirmation' mail; alarms reach it only after the link in it is clicked."
  else
    log "No --alarm-email given: alarms go to ${topic} with no subscriber. Re-run this phase with --alarm-email <address>, or subscribe any endpoint to the topic."
  fi
}

# Called unconditionally at the end of a successful main() run — not just
# right after phase_straiker_edge actually executes, since that phase gets
# skipped entirely on a re-run once already marked done. Reads live cluster
# state rather than assuming anything was just installed, so it prints
# correctly whether this run did real work or everything was already up from
# a previous one.
# --ca-bundle-file: a PEM file of CA certificates, nothing else. A private key in it is refused (it would end up in a ConfigMap and in the
# install state). Every certificate must parse; expired ones are refused. The PEM is kept in the install state and written to a file by
# customer_ca_file for helm's --set-file.
store_customer_ca_bundle() {
  local file="$1"
  require_command openssl
  require_command python3
  if [[ ! -r "${file}" ]]; then
    echo "ERROR: cannot read --ca-bundle-file ${file}." >&2
    return 1
  fi
  local pem
  if ! pem="$(python3 - "${file}" <<'PYEOF'
import re, subprocess, sys
text = open(sys.argv[1], encoding="utf-8", errors="replace").read()
if "PRIVATE KEY" in text:
    print("ERROR: the file contains a private key; --ca-bundle-file takes CA certificates only.", file=sys.stderr)
    sys.exit(1)
blocks = re.findall(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", text, re.S)
if not blocks:
    print("ERROR: no PEM certificate (-----BEGIN CERTIFICATE-----) found in the file.", file=sys.stderr)
    sys.exit(1)
for i, b in enumerate(blocks, 1):
    r = subprocess.run(["openssl", "x509", "-noout", "-subject", "-enddate"], input=b, capture_output=True, text=True)
    if r.returncode != 0:
        print("ERROR: certificate %d in the file does not parse: %s" % (i, r.stderr.strip()), file=sys.stderr)
        sys.exit(1)
    if subprocess.run(["openssl", "x509", "-noout", "-checkend", "0"], input=b, capture_output=True, text=True).returncode != 0:
        print("ERROR: certificate %d in the file has expired (%s)." % (i, " ".join(r.stdout.split())), file=sys.stderr)
        sys.exit(1)
    print("# " + " ".join(r.stdout.split()), file=sys.stderr)
print("\n".join(blocks))
PYEOF
  )"; then
    return 1
  fi
  set_metadata "customer_ca_pem" "${pem}"
  log "Customer CA bundle stored ($(printf '%s\n' "${pem}" | grep -c 'BEGIN CERTIFICATE') certificate(s)); the frontend pod will trust it."
}

# Writes the stored customer CA to a file and prints its path ('' when none is stored): helm --set-file reads a file, and a multi-line PEM
# cannot go through --set.
customer_ca_file() {
  local pem
  pem="$(get_metadata "customer_ca_pem")"
  [[ -n "${pem}" ]] || return 0
  local f="${STATE_DIR}/customer-ca-${CLUSTER_NAME}.pem"
  printf '%s\n' "${pem}" > "${f}"
  echo "${f}"
}

# --dns-mode private: refuse early, before anything costly is built, what would otherwise only show up as a browser warning or
# a console name that does not resolve. Checks the customer's certificate (issued, not expired, same region, covers every host
# the console and APIs are served under) and, for --private-zone-id, that the zone is a private zone of this account with the
# install's domain as its name.
check_private_dns_inputs() {
  local arn="$1" domain hosts cert_json
  domain="$(get_metadata "custom_domain")"
  require_command aws
  require_command python3

  if [[ ! "${arn}" =~ ^arn:aws[a-z-]*:acm:[a-z0-9-]+:[0-9]{12}:certificate/.+$ ]]; then
    echo "ERROR: --alb-certificate-arn must be an ACM certificate ARN (got '${arn}')." >&2
    return 1
  fi
  if [[ "${arn}" != *":acm:${AWS_REGION}:"* ]]; then
    echo "ERROR: the certificate must be in the cluster's region (${AWS_REGION}): a load balancer cannot use a certificate from another region." >&2
    return 1
  fi
  if ! cert_json="$(aws acm describe-certificate --certificate-arn "${arn}" --region "${AWS_REGION}" --output json 2>&1)"; then
    echo "ERROR: cannot read the certificate ${arn} (wrong ARN, or no acm:DescribeCertificate): ${cert_json}" >&2
    return 1
  fi
  hosts="$(private_dns_hosts)"
  # The gateway with its own certificate (--gateway-cert-arn) does not need the console's to cover its name.
  if [[ -n "${GATEWAY_CERT_ARN}" || "$(get_metadata "gateway_cert_follows_alb")" == "false" ]]; then
    hosts="$(printf '%s\n' "${hosts}" | grep -Fx -e "$(custom_domain_hostname straiker)" -e "$(custom_domain_hostname straiker-ascend)" || true)"
  fi
  if ! CERT_JSON="${cert_json}" HOSTS="${hosts}" python3 - <<'PYEOF'
import json, os, sys, datetime
c = json.loads(os.environ["CERT_JSON"])["Certificate"]
problems = []
if c.get("Status") != "ISSUED":
    problems.append("its status is %s, not ISSUED" % c.get("Status"))
na = c.get("NotAfter")
if na:
    if isinstance(na, (int, float)):
        end = datetime.datetime.fromtimestamp(na, datetime.timezone.utc)
    else:
        end = datetime.datetime.fromisoformat(str(na).replace("Z", "+00:00"))
    if end < datetime.datetime.now(datetime.timezone.utc):
        problems.append("it expired on %s" % end.date())
sans = [s.lower() for s in c.get("SubjectAlternativeNames", [])] or [c.get("DomainName", "").lower()]
def covers(host):
    for s in sans:
        if s == host:
            return True
        if s.startswith("*.") and host.split(".", 1)[-1] == s[2:] and host.count(".") == s.count("."):
            return True
    return False
missing = [h for h in os.environ["HOSTS"].split() if not covers(h)]
if missing:
    problems.append("it does not cover: " + ", ".join(missing) + " (its names: " + ", ".join(sans) + ")")
if problems:
    print("ERROR: the certificate is not usable for this install: " + "; ".join(problems) + ".", file=sys.stderr)
    sys.exit(1)
PYEOF
  then
    return 1
  fi
  log "Certificate ${arn##*/} is issued and covers: $(echo "${hosts}" | tr '\n' ' ')"

  local zid
  zid="$(get_metadata "private_zone_id")"
  if [[ "$(get_metadata "private_zone_mode")" == "existing" && -n "${zid}" ]]; then
    local zinfo zname zprivate
    if ! zinfo="$(aws route53 get-hosted-zone --id "${zid}" --query '[HostedZone.Name, HostedZone.Config.PrivateZone]' --output text 2>&1)"; then
      echo "ERROR: hosted zone ${zid} not found in this account (${zinfo}). A zone of another account cannot be associated by the installer: leave out --private-zone-id and the installer prints the records and the association commands for the zone's owner." >&2
      return 1
    fi
    zname="$(echo "${zinfo}" | awk '{print $1}')"
    zprivate="$(echo "${zinfo}" | awk '{print $2}')"
    if [[ "${zprivate}" != "True" ]]; then
      echo "ERROR: hosted zone ${zid} is a public zone; --private-zone-id needs a private one." >&2
      return 1
    fi
    if [[ "${zname%.}" != "${domain}" ]]; then
      echo "ERROR: hosted zone ${zid} is named '${zname%.}', not '${domain}': the console hosts would not resolve from it." >&2
      return 1
    fi
    log "Private zone ${zid} (${zname%.}) is in this account; the cluster's VPC will be associated with it."
  fi
}

# --dns-mode private: what is left for the people who run the customer's DNS, and whether the names resolve from INSIDE the
# cluster. The second part matters most: SSO callbacks and the gateway call the console's own URL from pods, which use the
# cluster's DNS, not the DNS of an administrator's laptop. A failed check is reported, never fatal: the install itself is
# complete, the name just is not reachable yet (records not added, zone not associated).
# --dns-mode private with a zone this installer does not manage (a zone in another AWS account, or on the customer's own DNS): the
# steps for whoever owns the DNS, in plain language, as a separate block (no log prefix, short lines) and as a file to hand over.
# $1 = console ALB hostname, $2 = cluster VPC id, $3 = host names (one per line).
private_dns_handover() {
  local alb_host=$1 vpc=$2 hosts=$3 domain region gw_lb h file value line
  domain="${CUSTOM_ORIGIN_DOMAIN:-$(get_metadata "custom_domain")}"
  region="${AWS_REGION}"
  gw_lb="$(kubectl get svc api-gateway -n "${INFRA_NAMESPACE}" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
  [[ -n "${alb_host}" ]] || alb_host="(not ready yet: run  kubectl get ingress -n ${INFRA_NAMESPACE})"
  [[ -n "${gw_lb}" ]] || gw_lb="(not ready yet: run  kubectl get svc api-gateway -n ${INFRA_NAMESPACE})"
  # The bridge receiver (own internal NLB), when it is one of the hosts.
  local bridge_host bridge_lb n_hosts
  bridge_host="$(private_dns_bridge_host)"
  bridge_lb="$(get_metadata "bridge_nlb_hostname")"
  [[ -n "${bridge_lb}" ]] || bridge_lb="(not ready yet: run  kubectl get svc bridge-envoy-public -n ${INFRA_NAMESPACE})"
  n_hosts="$(printf '%s\n' ${hosts} | grep -c .)"
  # The record value for a host: the console and Ascend ride the ALB, the bridge has its own NLB, everything else is the gateway's.
  dns_value_for() {
    if [[ -n "${bridge_host}" && "$1" == "${bridge_host}" ]]; then printf '%s' "${bridge_lb}"
    elif [[ "$1" != "$(custom_domain_hostname straiker)" && "$1" != "$(custom_domain_hostname straiker-ascend)" ]]; then printf '%s' "${gw_lb}"
    else printf '%s' "${alb_host}"; fi
  }
  [[ -n "${vpc}" ]] || vpc="(the cluster's VPC id)"
  file="${HOME}/.straiker/private-dns-handover-${CLUSTER_NAME}.txt"
  mkdir -p "${HOME}/.straiker"

  # The text, once for the screen and once, with the command-line version of step 1 added, for the file.
  private_dns_handover_text() {
    local full=$1 sep=""
    echo "ACTION NEEDED: DNS for ${domain}"
    echo
    echo "Straiker is installed, but its web address will not open until your"
    echo "DNS team completes the 2 steps below. The installer changed nothing"
    echo "in your DNS."
    echo
    echo "------------------------------------------------------------------"
    echo "STEP 1 of 2: Add ${n_hosts} DNS records"
    echo "------------------------------------------------------------------"
    echo "Where: your DNS zone \"${domain}\""
    echo "       (in Route 53: Hosted zones > open the zone > Create record)"
    echo "Type:  CNAME (for all of them)      TTL: 60"
    for h in ${hosts}; do
      value="$(dns_value_for "${h}")"
      echo
      echo "  Name:   ${h}"
      echo "  Value:  ${value}"
    done
    echo
    echo "------------------------------------------------------------------"
    echo "STEP 2 of 2: Let the cluster look up those names"
    echo "------------------------------------------------------------------"
    echo "Pick the case that fits your DNS."
    echo
    echo "CASE A: the zone is a Route 53 zone in a DIFFERENT AWS account than"
    echo "        the cluster. Run these 3 commands IN THIS ORDER (the AWS"
    echo "        console cannot do this). First set the zone's ID once"
    echo "        (Route 53 > Hosted zones > column \"Hosted zone ID\"):"
    echo
    echo "    ZONE_ID=Zxxxxxxxxxxxxx"
    echo
    echo "  (a) In the AWS account that OWNS THE ZONE:"
    echo
    echo "    aws route53 create-vpc-association-authorization \\"
    echo "      --hosted-zone-id \$ZONE_ID \\"
    echo "      --vpc VPCRegion=${region},VPCId=${vpc}"
    echo
    echo "  (b) In the AWS account where STRAIKER is installed:"
    echo "      (it answers PENDING; it finishes in about a minute)"
    echo
    echo "    aws route53 associate-vpc-with-hosted-zone \\"
    echo "      --hosted-zone-id \$ZONE_ID \\"
    echo "      --vpc VPCRegion=${region},VPCId=${vpc}"
    echo
    echo "  (c) Back in the account that OWNS THE ZONE (clean-up):"
    echo
    echo "    aws route53 delete-vpc-association-authorization \\"
    echo "      --hosted-zone-id \$ZONE_ID \\"
    echo "      --vpc VPCRegion=${region},VPCId=${vpc}"
    echo
    echo "CASE B: your DNS is NOT in Route 53 (on-premises or another"
    echo "        provider). Make the cluster's network (VPC ${vpc})"
    echo "        send lookups for ${domain} to your DNS servers"
    echo "        (a Route 53 Resolver outbound endpoint and rule, or a"
    echo "        CoreDNS forwarder). Your network team can do this; the"
    echo "        installer cannot."
    echo
    echo "------------------------------------------------------------------"
    echo "WHEN BOTH STEPS ARE DONE: check it worked"
    echo "------------------------------------------------------------------"
    echo "On the machine that ran the installer (all ${n_hosts} names must say PASS):"
    echo
    echo "    scripts/install-data-layer.sh --cluster-name ${CLUSTER_NAME} \\"
    echo "      --region ${region} --tf-prefix ${TF_PREFIX} --check-dns"
    if [[ "${full}" == 1 ]]; then
      echo
      echo "------------------------------------------------------------------"
      echo "STEP 1 with the AWS command line instead of the console"
      echo "------------------------------------------------------------------"
      echo "Run in the account that owns the zone. Set ZONE_ID as in step 2,"
      echo "then run both blocks:"
      echo
      echo "cat > straiker-dns-records.json <<'EOF'"
      echo '{"Changes": ['
      for h in ${hosts}; do
        value="$(dns_value_for "${h}")"
        echo "${sep}{\"Action\": \"UPSERT\", \"ResourceRecordSet\": {\"Name\": \"${h}\", \"Type\": \"CNAME\", \"TTL\": 60, \"ResourceRecords\": [{\"Value\": \"${value}\"}]}}"
        sep=","
      done
      echo ']}'
      echo "EOF"
      echo
      echo "aws route53 change-resource-record-sets --hosted-zone-id \$ZONE_ID \\"
      echo "  --change-batch file://straiker-dns-records.json"
    fi
  }

  private_dns_handover_text 1 > "${file}"
  # Bold blue on a terminal (so the customer's steps stand out from the install log); plain when the output goes to a file or NO_COLOR is set.
  local blue="" reset=""
  if [[ -t 2 && -z "${NO_COLOR:-}" ]]; then blue=$'\033[1;94m'; reset=$'\033[0m'; fi
  {
    printf '\n%s%s%s\n' "${blue}" "==================================================================" "${reset}"
    private_dns_handover_text 0 | while IFS= read -r line; do printf '%s%s%s\n' "${blue}" "${line}" "${reset}"; done
    printf '%s%s%s\n' "${blue}" "==================================================================" "${reset}"
    printf 'This page is saved in %s\n(it also has the command-line version of step 1: send it to your DNS team).\n\n' "${file}"
  } >&2
}

private_dns_report() {
  local zmode zid vpc alb_host host hosts unresolved=0 out
  zmode="$(private_zone_mode)"
  zid="$(get_metadata "private_zone_id")"
  hosts="$(private_dns_hosts)"
  # The bridge receiver (--pathfinder) is listed and checked with the rest; its record names its own load balancer.
  local bridge_host_r
  bridge_host_r="$(private_dns_bridge_host)"
  [[ -z "${bridge_host_r}" ]] || hosts="$(printf '%s\n%s' "${hosts}" "${bridge_host_r}")"
  alb_host="$(kubectl get ingress -n "${INFRA_NAMESPACE}" -o jsonpath='{range .items[*]}{.status.loadBalancer.ingress[0].hostname}{"\n"}{end}' 2>/dev/null | awk 'NF {print; exit}')"
  vpc="$(aws eks describe-cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" --query 'cluster.resourcesVpcConfig.vpcId' --output text 2>/dev/null || true)"

  log ""
  log "Private DNS (--dns-mode private): internal load balancer ${alb_host:-<not ready yet: kubectl get ingress -n ${INFRA_NAMESPACE}>}"
  # In every zone mode (also "external", the default): the Web ACL must be on the ALB whoever writes the DNS.
  if airgap_on; then airgap_associate_waf "${alb_host}" || true; fi
  case "${zmode}" in
    create | existing)
      if airgap_on; then
        airgap_write_private_dns_records "${zid}" "${alb_host}" "${hosts}"
      else
        log "The records are written into private zone ${zid} by ExternalDNS (allow about a minute after the install)."
      fi
      ;;
    *)
      private_dns_handover "${alb_host}" "${vpc}" "${hosts}"
      ;;
  esac

  # From a pod: the path SSO callbacks and the gateway use. Resolution only (busybox nslookup in the postgres image the installer
  # already mirrors into the customer's ECR: a Docker Hub image would not pull on a network without that egress).
  local registry_prefixed
  registry_prefixed="$(docker_registry_with_prefix "$(get_metadata "ecr_registry")")"
  log ""
  log "Checking that the names resolve from inside the cluster..."
  for host in ${hosts}; do
    out="$(probe_run "dns-check" -n "${INFRA_NAMESPACE}" --image="${registry_prefixed}/library/postgres:16-alpine" --restart=Never --command \
      -- sh -c 'r=$(nslookup "$1." 2>&1); ip=$(printf "%s\n" "$r" | grep -E "^Address( [0-9]+)?: +[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+( |$)" | head -n 1 | grep -Eo "[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+"); if [ -n "$ip" ]; then echo "$ip"; else printf "%s\n" "$r" | grep -v "^$" | tail -n 4 | tr "\n" " "; fi' _ "${host}" 2>/dev/null | tail -n 1)"
    if [[ "${out}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      log "  PASS  ${host} -> ${out}"
    else
      log "  FAIL  ${host}: ${out:-no answer}"
      unresolved=$((unresolved + 1))
    fi
  done
  # TLS from the frontend pod itself: a server-side call to the console's own name has to accept the customer's certificate. Uses the
  # pod's own Node and its NODE_EXTRA_CA_CERTS, so it tests exactly what the application sees. Only when the name resolves.
  if (( unresolved == 0 )) && kubectl get deploy straiker-frontend -n "${INFRA_NAMESPACE}" >/dev/null 2>&1; then
    local fe_host tls
    fe_host="$(custom_domain_hostname straiker)"
    local node_bin tls_js
    tls_js="require('https').get('https://'+process.argv[1]+'/',r=>{console.log('TLS_OK '+r.statusCode);process.exit(0)}).on('error',e=>{console.log('TLS_FAIL '+(e.code||e.message));process.exit(1)})"
    tls=""
    # The image is distroless: node is at /nodejs/bin/node and not on PATH for kubectl exec.
    for node_bin in node /nodejs/bin/node /usr/local/bin/node /usr/bin/node; do
      tls="$(kubectl exec -n "${INFRA_NAMESPACE}" deploy/straiker-frontend -- "${node_bin}" -e "${tls_js}" "${fe_host}" 2>&1 | tail -n 1)" || true   # a failing exec (no such binary, TLS error) must not end the script (set -e + pipefail)
      [[ "${tls}" == TLS_* ]] && break
    done
    if [[ "${tls}" != TLS_* ]]; then
      log "  SKIP  could not run a TLS check inside the frontend pod (no node binary found: ${tls:-no answer}). Check from a machine in the VPC:"
      log "          curl --cacert <your-ca.pem> https://${fe_host}/"
    elif [[ "${tls}" == TLS_OK* ]]; then
      log "  PASS  the frontend pod accepts the certificate of https://${fe_host}/ (${tls})"
    else
      log "  FAIL  the frontend pod does not accept the certificate of https://${fe_host}/: ${tls:-no answer}"
      log "        If this is a certificate error, give the installer the CA that signed it: --ca-bundle-file <ca.pem> (re-run phase straiker-core)."
    fi
  fi
  if (( unresolved > 0 )); then
    # A zone in this account that the cluster's VPC is no longer (or not yet) associated with: say so, with the fix.
    if [[ "${zmode}" == "existing" && -n "${zid}" && -n "${vpc}" ]]; then
      local zone_vpcs
      zone_vpcs="$(aws route53 get-hosted-zone --id "${zid}" --query 'VPCs[].VPCId' --output text 2>/dev/null || true)"
      if [[ " ${zone_vpcs//$'\t'/ } " != *" ${vpc} "* ]]; then
        log ""
        log "The cluster's VPC ${vpc} is NOT associated with private zone ${zid}: that is why the names do not resolve. Associate it:"
        log "  aws route53 associate-vpc-with-hosted-zone --hosted-zone-id ${zid} --vpc VPCRegion=${AWS_REGION},VPCId=${vpc}"
      fi
    fi
    log ""
    log "${unresolved} name(s) do not resolve from the cluster yet. The install is complete, but the console is not reachable until"
    [[ "${zmode}" == create || "${zmode}" == existing ]] || log "The steps for the DNS owner are in the "ACTION NEEDED" page above (saved in ${HOME}/.straiker/private-dns-handover-${CLUSTER_NAME}.txt)."
    log "the records exist and the zone is visible to the cluster's VPC. Re-run only this check any time with:"
    log "  scripts/install-data-layer.sh --cluster-name ${CLUSTER_NAME} --region ${AWS_REGION} --check-dns   (plus --profile if the install used one)"
  else
    log "All names resolve from inside the cluster."
  fi
}

# --check-dns: only the DNS records/association hints and the in-cluster resolution test, for after the customer has added the
# records. Reads everything from the install's state.
check_private_dns_only() {
  require_command kubectl
  require_command aws
  # An air-gapped install writes its own DNS records (there is no ExternalDNS): this run has to know that, with no other flags.
  if [[ "$(get_metadata "airgapped")" == "true" ]]; then AIRGAPPED=true; fi
  if ! dns_private; then
    echo "ERROR: --check-dns is for installs made with --dns-mode private (this one is not)." >&2
    exit 1
  fi
  [[ -n "${CLUSTER_NAME}" ]] || CLUSTER_NAME="$(get_metadata "cluster_name")"
  [[ -n "${INFRA_NAMESPACE}" ]] || INFRA_NAMESPACE="$(get_metadata "namespace")"
  # The probe pulls its image from this install's ECR path (<registry>/<tf prefix>/...): the prefix the install was made with, not
  # the built-in default, which a bare --check-dns would otherwise use.
  local saved_prefix
  saved_prefix="$(get_metadata "tf_prefix")"
  [[ -z "${saved_prefix}" ]] || TF_PREFIX="${saved_prefix}"
  ensure_k8s_ready_for_charts || exit 1
  private_dns_report
}

show_access_info() {
  if [[ "${EDGE_TYPE}" == "none" ]]; then
    local custom_domain
    custom_domain="$(get_metadata "custom_domain")"
    log ""
    if [[ -n "${custom_domain}" ]]; then
      log "Straiker is installed. Edge type is 'none' — OIDC/CORS are configured for:"
      log "  Frontend : https://$(custom_domain_hostname straiker)/"
      log "  Ascend   : https://$(custom_domain_hostname straiker-ascend)/"
      log ""
      log "No ingress was installed for these hostnames — point your own"
      log "ingress/LoadBalancer at these ClusterIP Services (namespace ${INFRA_NAMESPACE}):"
      log "  straiker-frontend-service:80, straiker-ascend-control-plane:80"
    else
      log "Straiker is installed. Edge type is 'none' — no ingress was installed for you."
      log "Point your own ingress/LoadBalancer at these ClusterIP Services (namespace ${INFRA_NAMESPACE}):"
      log "  Frontend : straiker-frontend-service:80"
      log "  Ascend   : straiker-ascend-control-plane:80"
    fi
    return
  fi

  if [[ "${EDGE_TYPE}" == "alb" ]]; then
    local custom_domain
    custom_domain="$(get_metadata "custom_domain")"
    log ""
    log "Straiker is installed. Edge type is 'alb' — reachable at:"
    log "  Frontend : https://$(custom_domain_hostname straiker)/"
    log "  (Defend and Ascend are used from the console above; their own hostnames are backend endpoints, not web pages.)"
    log ""
    if [[ "$(get_metadata "alb_route53_automation")" == "true" ]]; then
      log "Certificate is real and DNS-validated — no browser trust warning."
    fi
    if dns_private; then
      private_dns_report
    else
      log "Find the ALB's DNS name with:"
      log "  kubectl get ingress -n ${INFRA_NAMESPACE} ${EDGE_RELEASE}-alb"
      log "then point ${custom_domain}'s DNS at it (Route53 ALIAS record, or however"
      log "you manage that zone — this installer doesn't sync it automatically for"
      log "alb, unlike xalb with --xalb-route53, since alb has no public DNS record"
      log "for ExternalDNS to manage). Reachability from WorkSpaces Secure Browser (or"
      log "whatever's on the other end) depends on its network having a path to this"
      log "ALB's subnets — confirm that separately."
    fi
    local bastion_id
    bastion_id="$(get_metadata "alb_bastion_instance_id")"
    if [[ -n "${bastion_id}" ]]; then
      log ""
      log "Verification bastion '${bastion_id}' is available. Connect with:"
      log "  aws ssm start-session --target ${bastion_id} --document-name AWS-StartPortForwardingSessionToRemoteHost \\"
      log "    --parameters '{\"host\":[\"<alb-dns-name>\"],\"portNumber\":[\"443\"],\"localPortNumber\":[\"8443\"]}'"
      log "then browse to https://localhost:8443 (real certificate — no browser warning to expect)."
    fi
    return
  fi

  if [[ "${EDGE_TYPE}" == "xalb" ]]; then
    local custom_domain
    custom_domain="$(get_metadata "custom_domain")"
    log ""
    log "Straiker is installed. Edge type is 'xalb' — reachable at:"
    log "  Frontend : https://$(custom_domain_hostname straiker)/"
    log "  (Defend and Ascend are used from the console above; their own hostnames are backend endpoints, not web pages.)"
    if gateway_via_alb; then
      log "  API      : https://$(get_metadata "gateway_domain")/  (api-gateway for SDKs, agents and the Detect API; answers 401 without API credentials; same ALB)"
    fi
    log "AWS WAF  : $(get_metadata "waf_web_acl_arn")"
    log "           request logs in CloudWatch Logs group $(get_metadata "waf_log_group")"
    log ""
    if [[ "$(get_metadata "xalb_route53_automation")" == "true" ]]; then
      log "Certificate is real and DNS-validated — no browser trust warning."
      log "DNS is managed automatically by ExternalDNS — the above hostnames should"
      log "resolve on their own once the controller has synced (usually under a minute)."
    else
      log "Using the certificate from --alb-certificate-arn. Point ${custom_domain}'s"
      log "DNS at the ALB yourself (Route53 ALIAS record, or however you manage that"
      log "zone). Find its DNS name with:"
      log "  kubectl get ingress -n ${INFRA_NAMESPACE} ${EDGE_RELEASE}-xalb-frontend"
    fi
    return
  fi

  if [[ "${EDGE_TYPE}" == "tailscale" ]]; then
    log ""
    log "Straiker is installed. Edge type is 'tailscale' — once you complete the"
    log "one-time Tailscale-side setup in examples/edge/tailscale.md (custom DNS"
    log "records pointing your hostnames at the IP below), reachable at:"
    log "  Frontend : https://$(custom_domain_hostname straiker)/"
    log "  (Defend and Ascend are used from the console above; their own hostnames are backend endpoints, not web pages.)"
    log ""
    log "Certificate is real (Let's Encrypt via cert-manager/Route53 DNS-01) — no"
    log "browser trust warning, once the certificate has finished issuing"
    log "(usually 1-3 minutes after the first apply)."
    log ""
    local tailnet_hostname
    tailnet_hostname="$(kubectl get svc "${EDGE_RELEASE}" -n "${INFRA_NAMESPACE}" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
    if [[ -n "${tailnet_hostname}" ]]; then
      log "Tailscale hostname for the straiker-edge Service: ${tailnet_hostname}"
      log "Point your custom DNS records at this (or its IP, from the Tailscale admin"
      log "console's machine list) — see examples/edge/tailscale.md."
    else
      log "Find the Tailscale machine for the straiker-edge Service in your Tailscale"
      log "admin console's machine list (or: kubectl get svc ${EDGE_RELEASE} -n ${INFRA_NAMESPACE})"
      log "and point your custom DNS records at its IP — see examples/edge/tailscale.md."
    fi
    return
  fi

  local caddyfile edge_port
  caddyfile="$(kubectl -n "${INFRA_NAMESPACE}" get configmap straiker-edge-config -o jsonpath='{.data.Caddyfile}' 2>/dev/null || true)"

  # Extract the shared edge port from the first site block.
  edge_port="$(printf '%s' "${caddyfile}" | grep -o '[^ {]*:[0-9]*' | head -1 | cut -d: -f2 || true)"
  edge_port="${edge_port:-8443}"

  # Collect routed hostnames; fall back to well-known defaults.
  local app_host ascend_host
  app_host="$(printf '%s'    "${caddyfile}" | grep -o 'app\.[^ {:]*'    | head -1 || true)"
  ascend_host="$(printf '%s' "${caddyfile}" | grep -o 'ascend\.[^ {:]*' | head -1 || true)"
  [[ -n "${app_host}" ]]    || app_host="app.straiker.internal"
  [[ -n "${ascend_host}" ]] || ascend_host="ascend.straiker.internal"

  log ""
  log "Straiker is installed. To reach it from your machine:"
  log ""
  log "  1. Add all hosts to /etc/hosts (one line):"
  log "       echo '127.0.0.1  ${app_host} ${ascend_host}' | sudo tee -a /etc/hosts"
  log ""
  log "  2. Start a port-forward to the edge:"
  log "       kubectl -n ${INFRA_NAMESPACE} port-forward svc/straiker-edge ${edge_port}:${edge_port}"
  log ""
  log "  3. Open the dashboard (self-signed cert warning expected):"
  log "       https://${app_host}:${edge_port}/"
  log ""
  log "  Ascend : https://${ascend_host}:${edge_port}/"
  log ""
  log "Smoke test the Defend API (Argus v3, through the api-gateway; needs an agent API key from the console):"
  log "  DETECT_API_KEY=sk_agt_... scripts/smoke-test-detect.sh"
  if [[ -n "$(get_metadata "gateway_domain")" && "$(get_metadata "gateway_exposure")" == "public" ]]; then
    log ""
    log "API gateway (SDK / agents): https://$(get_metadata "gateway_domain")   (TLS: $(get_metadata "gateway_cert_source" | sed 's/own/your ACM certificate/;s/issued/ACM certificate issued by the installer/'))"
    if [[ -n "$(get_metadata "gateway_dns_record")" ]]; then
      log "  DNS still to add: $(get_metadata "gateway_dns_record")"
    fi
  fi
}

# API access for automation: the token endpoint and the OAuth client the installer created. Only the pointers are printed, never the secret.
show_api_client_reminder() {
  [[ "${DATA_LAYER}" == "true" ]] || return 0
  local gw
  gw="$(get_metadata "gateway_domain")"
  if [[ -z "${gw}" && "${EDGE_TYPE}" == "xalb" && -n "$(get_metadata "custom_domain")" ]]; then gw="api.$(get_metadata "custom_domain")"; fi
  [[ -n "${gw}" ]] || return 0
  log ""
  log "API access (scripts, CI, integrations): the API gateway is https://${gw}"
  log "  Token endpoint : POST https://${gw}/auth/token   (grant_type=client_credentials; client_id and client_secret in the form body or HTTP Basic)"
  if saas_auth_on; then
    log "  Client         : Cognito app client 'api' (client credentials, SaaS scopes); id and secret in Secrets Manager $(get_metadata "cognito_s2s_secret")."
    log "  PAT exchange   : through the Cognito triggers (phase cognito-triggers must be done)."
  else
    log "  Client         : id 'onprem-client'; the secret is in Kubernetes Secret api-gateway-oauth (namespace ${INFRA_NAMESPACE})."
  fi
  log "  Manage clients : scripts/api-client.sh list | show --reveal | add NAME | rotate | remove NAME | token"
  log "  Detection API  : POST https://${gw}/api/v3/detect with an agent key (sk_agt_...) created in the console, as the Bearer token."
  log "  (The console host straiker.<domain> has its own /oauth/token for browser sign-in only; do not use it for API clients.)"
}

# Last thing the installer prints, so it is the part nobody scrolls past: where to open the product, the API address, and the
# callback URL the customer's identity provider must have registered (Cognito's, where the IdP sends users back).
show_final_summary() {
  [[ "${DATA_LAYER}" == "true" ]] || return 0
  local domain console gw redir acs eid sso_name sso_type
  domain="$(get_metadata "custom_domain")"
  console=""; [[ -n "${domain}" ]] && console="https://$(custom_domain_hostname straiker)/"
  gw="$(get_metadata "gateway_domain")"
  if [[ -z "${gw}" && "${EDGE_TYPE}" == "xalb" && -n "${domain}" ]]; then gw="api.${domain}"; fi
  redir="$(get_metadata "cognito_oidc_redirect_uri")"
  acs="$(get_metadata "cognito_saml_acs_url")"
  eid="$(get_metadata "cognito_entity_id")"
  sso_name="$(get_metadata "sso_name")"; sso_type="$(get_metadata "sso_type")"
  log ""
  log "================================================================================"
  log " Straiker is installed. Keep these:"
  log "================================================================================"
  [[ -n "${console}" ]] && log " Console URL : ${console}"
  [[ -n "${gw}" ]] && log " API URL     : https://${gw}   (token: POST https://${gw}/auth/token)"
  if [[ -n "${sso_name}" && -n "${redir}${acs}" ]]; then
    log " SSO callback to register at your identity provider (${sso_type}, provider '${sso_name}'):"
    if [[ "${sso_type}" == "SAML" ]]; then
      log "   ACS URL (Single sign-on URL) : ${acs}"
      log "   Entity ID (Audience URI)     : ${eid}"
    else
      log "   Redirect / callback URI      : ${redir}"
    fi
    [[ -n "$(get_metadata "sso_handoff_file")" ]] && log "   Full setup sheet             : $(get_metadata "sso_handoff_file")"
  elif [[ -n "${redir}" ]]; then
    log " SSO callback (add it to your identity provider if you use SSO): ${redir}"
  fi
  [[ -n "$(get_metadata "cognito_pool_id")" ]] && log " First admin : $(get_metadata "admin_email") (password: see the Secrets Manager command above)"
  log "================================================================================"
}

# Reminder printed at the end of every successful run — the bootstrap admin
# (see phase_shared_secrets/phase_straiker_core) always exists whichever
# edge type was used, so this runs unconditionally rather than living inside
# show_access_info's per-edge-type branches. Doesn't print the plaintext
# password itself — same reasoning as elsewhere in this script, no secret
# material goes into terminal scrollback/log files that don't need it;
# ops fetch it themselves when ready to log in.
show_bootstrap_admin_reminder() {
  if [[ -n "$(get_metadata "cognito_pool_id")" ]]; then
    log ""
    log "Login is Amazon Cognito (user pool $(get_metadata "cognito_pool_id")). First admin: $(get_metadata "admin_email")."
    log "Its password is in Secrets Manager; retrieve it with:"
    log "  aws secretsmanager get-secret-value --secret-id $(get_metadata "cognito_admin_secret_name") --region ${AWS_REGION} --query SecretString --output text"
    if [[ -n "$(get_metadata "sso_name")" ]]; then
      log "SSO provider '$(get_metadata "sso_name")' ($(get_metadata "sso_type")) is federated into the pool for: $(get_metadata "sso_domains")."
    fi
    if [[ -n "$(get_metadata "sso_handoff_file")" ]]; then
      log "Setup sheet for the customer's identity provider admin (no secrets): $(get_metadata "sso_handoff_file")"
    fi
    log "Add or change the SSO provider: re-run phases aws-data and straiker-core with the --sso-* flags."
    if [[ -n "$(get_metadata "ses_domain")" ]]; then
      log "Email: SES domain $(get_metadata "ses_domain") (sender $(get_metadata "ses_sender"))."
      if [[ -n "$(get_metadata "ses_name_servers")" ]]; then
        log "  A Route53 zone was created for it: add these NS records for $(get_metadata "ses_domain") in the parent zone: $(get_metadata "ses_name_servers")"
      fi
      log "  SES starts in the sandbox: request production access in the SES console to mail unverified recipients."
    fi
    if [[ -n "$(get_metadata "ses_existing_arn")" ]]; then
      log "Email: the customer's SES identity $(get_metadata "ses_existing_arn") (From $(get_metadata "ses_from"))."
      log "  Its account must have SES production access (out of the sandbox) to mail unverified recipients."
    fi
    log "Add more users by creating them in the pool (aws cognito-idp admin-create-user ...) and in Straiker's"
    log "Users page. If you are ever locked out, re-run phase straiker-core with --reset-admin-password."
    return
  fi
  log ""
  log "Bootstrap admin login: admin@straiker.internal — a random password was"
  log "generated for this install. Retrieve it with:"
  log "  kubectl get secret ${SHARED_SECRETS_NAME} -n ${INFRA_NAMESPACE} -o jsonpath='{.data.BOOTSTRAP_ADMIN_PASSWORD}' | base64 -d; echo"
  log ""
  log "Once you can log in, onboard a real admin (a local account through the UI,"
  log "or your own configured OIDC IdP), then delete the bootstrap admin's user"
  log "account from within Straiker itself so it can no longer reach the product."
  log "Its dex-level static login can't be deleted outright (dex treats"
  log "staticPasswords entries as read-only) — only fully disabled, via a normal"
  log "install with --values setting straiker-frontend.dex.staticAdminEnabled: false."
}

# Prompts on /dev/tty (never stdin — this must work under `curl | bash`, which
# consumes stdin as the script source) with the prompt text written directly to
# /dev/tty rather than via `read -p` — `read -p`'s prompt goes to stderr, and a
# bare `2>/dev/null` guard (to turn "no such device" into a clean message
# instead of a raw OS error) would silently swallow it too. Echoes the answer,
# or nothing if there's no tty or the user left it blank.
prompt_line() {
  local prompt=$1
  if [[ ! -e /dev/tty ]] || ! printf '%s' "${prompt}" 2>/dev/null > /dev/tty; then
    return 1
  fi
  local typed=""
  read -r typed < /dev/tty || true
  echo "${typed}"
}

# Captures the one-time, install-defining choices (AWS profile/region, whether
# to provision EKS or use an existing cluster) once and persists them — later
# invocations (retries, --rerun-phase, just continuing) reuse them instead of
# re-asking, but an explicit flag on any given run still overrides AND
# re-persists, so a correction (e.g. a rotated profile name) sticks going
# forward rather than needing to be repeated on every future invocation.
# Always announces the effective values in use, so a stale captured value is
# visible rather than a silent surprise.
# Validates/normalizes a --products value (flag or interactive answer) into a
# canonical, comma-separated list. Accepts either the numbers shown in the
# prompt or product names, case-insensitive, comma- or space-separated.
# Anything unrecognized is a hard error (typo protection) rather than being
# silently ignored.
normalize_products() {
  local raw=$1
  local -a tokens=() result=()
  local token token_lower
  IFS=', ' read -r -a tokens <<< "${raw}"
  for token in ${tokens[@]+"${tokens[@]}"}; do
    [[ -z "${token}" ]] && continue
    token_lower="$(printf '%s' "${token}" | tr '[:upper:]' '[:lower:]')"
    case "${token_lower}" in
      1|ascend) result+=("ascend") ;;
      2|defend) result+=("defend") ;;
      *)
        echo "ERROR: Unknown product '${token}'. Valid choices: ascend, defend." >&2
        exit 1
        ;;
    esac
  done
  [[ "${#result[@]}" -eq 0 ]] && return 0
  printf '%s\n' "${result[@]}" | sort -u | paste -sd, -
}

# --tf-prefix names the state bucket, ECR repositories and IAM roles, so a re-run must use the install's own one: without the flag it
# comes from the state file (not the s6r-onprem default), and a different one is refused (it would rename or rebuild everything).
restore_tf_prefix() {
  local saved
  saved="$(get_metadata "tf_prefix" 2>/dev/null || true)"
  if [[ -z "${saved}" ]]; then
    [[ "${TF_PREFIX_EXPLICIT}" == true ]] && set_metadata "tf_prefix" "${TF_PREFIX}"
    return 0
  fi
  if [[ "${TF_PREFIX_EXPLICIT}" == true && "${TF_PREFIX}" != "${saved}" ]]; then
    echo "ERROR: this install uses --tf-prefix ${saved}; it cannot change (the state bucket, image repositories and IAM roles are named by it). Re-run with --tf-prefix ${saved}, or leave the flag out." >&2
    exit 1
  fi
  TF_PREFIX="${saved}"
}

capture_install_config() {
  if [[ "$(get_metadata "config_captured")" != "true" ]]; then
    cat >&2 <<'EOF'

 ____ _____ ____      _    ___ _  _______ ____
/ ___|_   _|  _ \    / \  |_ _| |/ / ____|  _ \
\___ \ | | | |_) |  / _ \  | || ' /|  _| | |_) |
 ___) || | |  _ <  / ___ \ | || . \| |___|  _ <
|____/ |_| |_| \_\/_/   \_\___|_|\_\_____|_| \_\

Let's set up this install. A few questions up front — each is saved as soon
as it's answered, so if you stop partway (e.g. don't have everything ready
yet), re-running only asks what's still missing. Delete
~/.straiker/install.json to start over from scratch.

EOF
  fi

  # Edge type — how straiker-edge exposes app/defend/ascend externally.
  # Asked first since it's independent of every other choice below. Safe to
  # change on a later run (see EDGE_TYPE declaration up top), unlike
  # cloud_provider immediately below.
  if [[ -z "${EDGE_TYPE}" ]]; then
    EDGE_TYPE="$(get_metadata "edge_type")"
  fi
  if [[ -z "${EDGE_TYPE}" ]]; then
    cat >&2 <<'EOF'

How should straiker-edge expose app/defend/ascend externally?
  1) internal          — Caddy reverse proxy with self-signed certs.
                          Reachable via 'kubectl port-forward' — see the
                          access instructions printed at the end of this
                          install.
  2) none               — install nothing; bring your own ingress/
                          LoadBalancer pointed at the frontend/defend/ascend
                          Services directly (default on GKE).
  3) tailscale          — same Caddy as internal, but with a real
                          cert-manager/Let's Encrypt certificate for your
                          own domain, and its Service exposed onto your own
                          Tailscale tailnet at L3 via the Tailscale
                          Kubernetes operator. Requires a Tailscale OAuth
                          client scoped to tag:k8s-operator, created by hand
                          in the Tailscale admin console first (see
                          examples/edge/tailscale.md) — you'll be prompted
                          for its client ID/secret next.
  4) alb                — one Ingress covering all routes via host-based
                          rules, backed by a single internal AWS
                          Application Load Balancer. For customers with no
                          public internet access (e.g. reached via
                          WorkSpaces Secure Browser). The AWS Load Balancer
                          Controller itself is installed automatically
                          unless one is already present on this cluster.
                          Requires --alb-certificate-arn unless --alb-route53
                          is passed (auto-issues one instead) — no
                          self-signed fallback either way. The allowed CIDR
                          defaults to this cluster's own VPC unless you pass
                          --internal-lb-source-ranges.
  5) xalb               — (default on EKS) same as alb, but internet-facing,
                          behind AWS WAF, also carrying the api-gateway, and sharing an
                          ALB with other Ingresses on this cluster
                          (IngressGroup) instead of getting its own.
                          Requires --alb-certificate-arn by default, same as
                          alb — works regardless of which AWS account or DNS
                          provider hosts your domain's zone. If that zone
                          happens to be in this same AWS account, pass
                          --xalb-route53 instead to auto-issue+validate a
                          real ACM certificate and keep the app hostnames
                          synced via ExternalDNS, with no ARN needed.
EOF
    # EKS default: xalb (an AWS ALB with ACM and WAF, the reference architecture). GKE has no ALB: none.
    local edge_type_answer edge_type_default=none
    [[ "${CLOUD_PROVIDER}" != "gke" ]] && edge_type_default=xalb
    edge_type_answer="$(prompt_line "Edge type [internal/none/tailscale/alb/xalb] (default: ${edge_type_default}): " || true)"
    [[ -z "${edge_type_answer}" ]] && edge_type_answer="${edge_type_default}"
    case "${edge_type_answer}" in
      1|internal) EDGE_TYPE=internal ;;
      2|none) EDGE_TYPE=none ;;
      3|tailscale) EDGE_TYPE=tailscale ;;
      4|alb) EDGE_TYPE=alb ;;
      5|xalb) EDGE_TYPE=xalb ;;
      *)
        echo "ERROR: Edge type must be 'internal', 'none', 'tailscale', 'alb', or 'xalb', got '${edge_type_answer}'." >&2
        exit 1
        ;;
    esac
  fi
  if [[ "$(get_metadata "dns_mode")" == "private" && "${EDGE_TYPE}" != "alb" ]]; then
    echo "ERROR: this install is '--dns-mode private' (internal load balancer only); edge type '${EDGE_TYPE}' would replace it with another one. Re-run with --dns-mode private (or --edge-type alb)." >&2
    exit 1
  fi
  if [[ "$(get_metadata "dns_mode")" == "private" && "${GATEWAY_EXPOSURE}" == "public" ]]; then
    echo "ERROR: this install is '--dns-mode private', which has no public endpoint: --gateway-exposure must be internal or none." >&2
    exit 1
  fi
  set_metadata "edge_type" "${EDGE_TYPE}"

  if [[ "${EDGE_TYPE}" == "none" ]]; then
    if [[ -z "${CUSTOM_ORIGIN_DOMAIN}" ]]; then
      if [[ "$(get_metadata "custom_domain_set")" == "true" ]]; then
        CUSTOM_ORIGIN_DOMAIN="$(get_metadata "custom_domain")"
      else
        cat >&2 <<'EOF'

Since edge type is 'none', straiker-core's/straiker-ascend's OIDC redirect
URIs and CORS origin still need to match wherever you actually route
frontend/defend/ascend to (your own ingress/LoadBalancer) — otherwise Dex's
login will loop. If you already know that domain, enter it now and this
installer will set those overrides for you (straiker.<domain>,
straiker-ascend.<domain>). Leave blank to set
them yourself later via --values.
EOF
        CUSTOM_ORIGIN_DOMAIN="$(prompt_line "Custom origin domain (e.g. acmecorp.com; blank to skip): " || true)"
      fi
    fi
    set_metadata "custom_domain" "${CUSTOM_ORIGIN_DOMAIN}"
    set_metadata "custom_domain_set" "true"
  fi

  if [[ "${EDGE_TYPE}" == "alb" ]]; then
    if [[ -z "${CUSTOM_ORIGIN_DOMAIN}" ]]; then
      CUSTOM_ORIGIN_DOMAIN="$(get_metadata "custom_domain")"
    fi
    if [[ -z "${CUSTOM_ORIGIN_DOMAIN}" ]]; then
      cat >&2 <<'EOF'

Edge type 'alb' needs the domain frontend/defend/ascend will be reachable
at — it drives both the ALB's Ingress host rules and straiker-core's/
straiker-ascend's OIDC redirect URIs/CORS origin (straiker.<domain>,
straiker-ascend.<domain>).
EOF
      CUSTOM_ORIGIN_DOMAIN="$(prompt_line "Custom origin domain (e.g. acmecorp.com): " || true)"
      if [[ -z "${CUSTOM_ORIGIN_DOMAIN}" ]]; then
        echo "ERROR: Edge type 'alb' requires a domain. Set CUSTOM_ORIGIN_DOMAIN in this shell, or re-run and answer the prompt." >&2
        exit 1
      fi
    fi
    set_metadata "custom_domain" "${CUSTOM_ORIGIN_DOMAIN}"

    # --dns-mode: first-run-only, like the edge type. An install that already ran without it is a public one.
    local remembered_dns_mode
    remembered_dns_mode="$(get_metadata "dns_mode")"
    if [[ -z "${remembered_dns_mode}" && -n "$(get_metadata "alb_route53_automation")" ]]; then
      remembered_dns_mode="public"
    fi
    if [[ -n "${DNS_MODE}" && -n "${remembered_dns_mode}" && "${DNS_MODE}" != "${remembered_dns_mode}" ]]; then
      echo "ERROR: this install is '--dns-mode ${remembered_dns_mode}'; the DNS mode cannot change after the first run. Use a new install name (--cluster-name) to try the other mode." >&2
      exit 1
    fi
    [[ -n "${DNS_MODE}" && -z "$(get_metadata "dns_mode")" ]] && set_metadata "dns_mode" "${DNS_MODE}"
    [[ "${BEDROCK_VPC_ENDPOINT}" == true ]] && set_metadata "bedrock_vpc_endpoint" "true"
    if dns_private; then
      if [[ ! "${CUSTOM_ORIGIN_DOMAIN}" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)*[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
        echo "ERROR: --custom-domain must be a lower-case DNS name such as valley.internal (got '${CUSTOM_ORIGIN_DOMAIN}')." >&2
        exit 1
      fi
      # The zone choice can be corrected until edge-infra has used it (a first run may have stopped at the zone check); after that
      # it is fixed, and a flag asking for another one is refused instead of silently ignored.
      local pz_saved pz_want=""
      pz_saved="$(get_metadata "private_zone_mode")"
      if [[ -n "${CREATE_ZONE}" ]]; then pz_want=create; elif [[ -n "${PRIVATE_ZONE_ID}" ]]; then pz_want=existing; fi
      if [[ -n "${pz_saved}" && -n "${pz_want}" ]] \
        && [[ "${pz_want}" != "${pz_saved}" || ( "${pz_want}" == existing && "${PRIVATE_ZONE_ID}" != "$(get_metadata "private_zone_id")" ) ]]; then
        if [[ "$(get_phase_status edge-infra)" == "done" ]]; then
          echo "ERROR: this install's private zone is already set up (mode ${pz_saved}${PRIVATE_ZONE_ID:+, saved zone $(get_metadata "private_zone_id")}); it cannot change now. Re-run without --create-zone/--private-zone-id." >&2
          exit 1
        fi
        set_metadata "private_zone_mode" ""
        set_metadata "private_zone_id" ""
      fi
      if [[ -z "$(get_metadata "private_zone_mode")" ]]; then
        if [[ -n "${CREATE_ZONE}" ]]; then
          set_metadata "private_zone_mode" "create"
        elif [[ -n "${PRIVATE_ZONE_ID}" ]]; then
          set_metadata "private_zone_mode" "existing"
          set_metadata "private_zone_id" "${PRIVATE_ZONE_ID}"
        else
          set_metadata "private_zone_mode" "external"
        fi
      fi
      log "DNS mode: private (internal ALB, Route 53 private zone: $(get_metadata "private_zone_mode"))."
    fi

    # No question asked here either — Route53 automation (a real
    # DNS-validated certificate, no --alb-certificate-arn needed) is opt-in
    # via --alb-route53, off by default. Off is what works regardless of
    # which AWS account/DNS provider hosts the domain's zone (bring your own
    # ARN); on is a convenience only for the common case where that zone is
    # in this same AWS account. Same mechanism/reasoning as xalb's
    # XALB_ROUTE53_AUTOMATION below, just without ExternalDNS (alb is
    # internal-only, no public DNS record to keep synced).
    if [[ -z "${ALB_ROUTE53_AUTOMATION}" ]]; then
      ALB_ROUTE53_AUTOMATION="$(get_metadata "alb_route53_automation")"
    fi
    if [[ -z "${ALB_ROUTE53_AUTOMATION}" ]]; then
      ALB_ROUTE53_AUTOMATION=false
    fi
    set_metadata "alb_route53_automation" "${ALB_ROUTE53_AUTOMATION}"

    if [[ "${ALB_ROUTE53_AUTOMATION}" != "true" ]]; then
      if [[ -z "${ALB_CERTIFICATE_ARN}" ]]; then
        ALB_CERTIFICATE_ARN="$(get_metadata "alb_certificate_arn")"
      fi
      if [[ -z "${ALB_CERTIFICATE_ARN}" ]]; then
        echo "ERROR: Edge type 'alb' requires --alb-certificate-arn unless --alb-route53 is passed (auto-issues one instead, only works when the domain's Route53 zone is in this AWS account). Request one via DNS validation and pass its ARN, or pass --alb-route53 if the zone is here." >&2
        exit 1
      fi
      set_metadata "alb_certificate_arn" "${ALB_CERTIFICATE_ARN}"
    fi

    # No question asked here either — the bastion is purely an optional,
    # opt-in verification convenience (see phase_edge_infra); pass
    # --alb-provision-bastion explicitly if you want one.
    set_metadata "alb_provision_bastion" "${ALB_PROVISION_BASTION:-false}"

    # No question asked here either. Unlike a bare 0.0.0.0/0 fallback (which
    # would open this up to anything that can route to the VPC — peered
    # VPCs, VPNs, Transit Gateway, the broader corporate network), defaulting
    # to the VPC's OWN CIDR is a meaningfully narrow, safe default: it's
    # naturally inclusive of WorkSpaces Secure Browser's cross-account ENIs
    # (which get addresses from inside this VPC by construction) without
    # requiring the installer to know anything about WSB specifically. Actual
    # resolution happens in phase_straiker_edge (needs the live EKS cluster
    # to look up its VPC, which may not exist yet at this point in a fresh
    # --install-eks run). Pass --internal-lb-source-ranges explicitly for
    # anything narrower (e.g. just a VPN's client CIDR pool).
    if [[ -n "${INTERNAL_LB_SOURCE_RANGES}" ]]; then
      set_metadata "internal_lb_source_ranges" "${INTERNAL_LB_SOURCE_RANGES}"
    fi

    if [[ -z "${ALB_SUBNETS}" ]]; then
      ALB_SUBNETS="$(get_metadata "alb_subnets")"
    fi
    if [[ -z "${ALB_SUBNETS}" && "$(get_metadata "alb_subnets_set")" != "true" ]]; then
      cat >&2 <<'EOF'

Comma-separated subnet IDs for the ALB, or blank to rely on the AWS Load
Balancer Controller's subnet auto-discovery
(kubernetes.io/role/internal-elb=1 tag on private subnets).
EOF
      ALB_SUBNETS="$(prompt_line "Subnet IDs (blank for auto-discovery): " || true)"
    fi
    set_metadata "alb_subnets" "${ALB_SUBNETS}"
    set_metadata "alb_subnets_set" "true"
  fi

  if [[ "${EDGE_TYPE}" == "tailscale" ]]; then
    if [[ -z "${CUSTOM_ORIGIN_DOMAIN}" ]]; then
      CUSTOM_ORIGIN_DOMAIN="$(get_metadata "custom_domain")"
    fi
    if [[ -z "${CUSTOM_ORIGIN_DOMAIN}" ]]; then
      cat >&2 <<'EOF'

Edge type 'tailscale' needs the domain frontend/defend/ascend will be
reachable at — it drives the Let's Encrypt certificate's SANs and
straiker-core's/straiker-ascend's OIDC redirect URIs/CORS origin
(straiker.<domain>, straiker-ascend.<domain>).
The Route53 zone for this domain must already exist in this AWS account
(cert-manager's DNS-01 solver needs to write a challenge TXT record there).
EOF
      CUSTOM_ORIGIN_DOMAIN="$(prompt_line "Custom origin domain (e.g. acmecorp.com): " || true)"
      if [[ -z "${CUSTOM_ORIGIN_DOMAIN}" ]]; then
        echo "ERROR: Edge type 'tailscale' requires a domain. Set CUSTOM_ORIGIN_DOMAIN in this shell, or re-run and answer the prompt." >&2
        exit 1
      fi
    fi
    set_metadata "custom_domain" "${CUSTOM_ORIGIN_DOMAIN}"
  fi

  if [[ "${EDGE_TYPE}" == "xalb" ]]; then
    if [[ -z "${CUSTOM_ORIGIN_DOMAIN}" ]]; then
      CUSTOM_ORIGIN_DOMAIN="$(get_metadata "custom_domain")"
    fi
    if [[ -z "${CUSTOM_ORIGIN_DOMAIN}" ]]; then
      cat >&2 <<'EOF'

Edge type 'xalb' needs the domain frontend/defend/ascend will be reachable
at — it drives the ALB's Ingress host rules, the DNS-validated
certificate's SANs, and straiker-core's/straiker-ascend's OIDC redirect
URIs/CORS origin (straiker.<domain>,
straiker-ascend.<domain>). The Route53 zone for this domain must already
exist in this AWS account.
EOF
      CUSTOM_ORIGIN_DOMAIN="$(prompt_line "Custom origin domain (e.g. acmecorp.com): " || true)"
      if [[ -z "${CUSTOM_ORIGIN_DOMAIN}" ]]; then
        echo "ERROR: Edge type 'xalb' requires a domain. Set CUSTOM_ORIGIN_DOMAIN in this shell, or re-run and answer the prompt." >&2
        exit 1
      fi
    fi
    set_metadata "custom_domain" "${CUSTOM_ORIGIN_DOMAIN}"

    # No question asked here either — Route53 automation (a real
    # DNS-validated certificate + ExternalDNS keeping the app hostnames
    # synced) is opt-in via --xalb-route53, off by default. Off is what
    # works regardless of which AWS account/DNS provider hosts the domain's
    # zone (bring your own --alb-certificate-arn, manage DNS yourself); on
    # is a convenience only for the common case where that zone is in this
    # same AWS account. No self-signed fallback either way.
    if [[ -z "${XALB_ROUTE53_AUTOMATION}" ]]; then
      XALB_ROUTE53_AUTOMATION="$(get_metadata "xalb_route53_automation")"
    fi
    if [[ -z "${XALB_ROUTE53_AUTOMATION}" ]]; then
      XALB_ROUTE53_AUTOMATION=false
    fi
    set_metadata "xalb_route53_automation" "${XALB_ROUTE53_AUTOMATION}"

    if [[ "${XALB_ROUTE53_AUTOMATION}" != "true" ]]; then
      if [[ -z "${ALB_CERTIFICATE_ARN}" ]]; then
        ALB_CERTIFICATE_ARN="$(get_metadata "alb_certificate_arn")"
      fi
      if [[ -z "${ALB_CERTIFICATE_ARN}" ]]; then
        echo "ERROR: Edge type 'xalb' requires --alb-certificate-arn unless --xalb-route53 is passed (auto-issues one instead, only works when the domain's Route53 zone is in this AWS account). Request one via DNS validation and pass its ARN, or pass --xalb-route53 if the zone is here." >&2
        exit 1
      fi
      set_metadata "alb_certificate_arn" "${ALB_CERTIFICATE_ARN}"
    fi
  fi

  # Cloud provider — first-run-only (see the CLOUD_PROVIDER declaration up
  # top). Once "cloud_provider_set" exists, the stored value always wins;
  # --cloud-provider on this invocation is simply overwritten and never
  # re-persisted differently.
  if [[ "$(get_metadata "cloud_provider_set")" == "true" ]]; then
    CLOUD_PROVIDER="$(get_metadata "cloud_provider")"
  else
    set_metadata "cloud_provider" "${CLOUD_PROVIDER}"
    set_metadata "cloud_provider_set" "true"
  fi

  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    # GCP project — mandatory, same "still empty means still needs resolving"
    # pattern as AWS region below.
    [[ -z "${GCP_PROJECT_OPT}" ]] && GCP_PROJECT_OPT="$(get_metadata "gcp_project")"
    resolve_gcp_project
    if [[ -z "${GCP_PROJECT_OPT}" ]]; then
      GCP_PROJECT_OPT="$(prompt_line 'GCP project ID (required): ' || true)"
    fi
    if [[ -z "${GCP_PROJECT_OPT}" ]]; then
      echo "ERROR: GCP project is required. Use --gcp-project, GOOGLE_CLOUD_PROJECT, or configure gcloud." >&2
      exit 1
    fi
    set_metadata "gcp_project" "${GCP_PROJECT_OPT}"

    # GCP region — mandatory, same pattern.
    [[ -z "${GCP_REGION}" ]] && GCP_REGION="$(get_metadata "gcp_region")"
    resolve_gcp_region
    if [[ -z "${GCP_REGION}" ]]; then
      GCP_REGION="$(prompt_line 'GCP region (required): ' || true)"
    fi
    if [[ -z "${GCP_REGION}" ]]; then
      echo "ERROR: GCP region is required. Use --gcp-region, or configure gcloud's compute/region." >&2
      exit 1
    fi
    set_metadata "gcp_region" "${GCP_REGION}"
  else
    # AWS profile — optional; blank is a valid, deliberate answer (use the
    # default profile/credential chain), so "aws_profile_set" tracks whether
    # it's been asked at all, separately from whether the value itself is empty.
    if [[ -z "${AWS_PROFILE_OPT}" ]]; then
      if [[ "$(get_metadata "aws_profile_set")" == "true" ]]; then
        AWS_PROFILE_OPT="$(get_metadata "aws_profile")"
      elif [[ -z "${AWS_PROFILE:-}" && ! -e "${HOME}/.aws/config" && ! -e "${HOME}/.aws/credentials" ]]; then
        # An EC2 instance role: there are no profiles to choose from, so do not ask.
        AWS_PROFILE_OPT=""
      else
        AWS_PROFILE_OPT="$(prompt_line 'AWS profile to use (leave blank for the default profile/credential chain): ' || true)"
      fi
    fi
    [[ -n "${AWS_PROFILE_OPT}" ]] && export AWS_PROFILE="${AWS_PROFILE_OPT}"
    set_metadata "aws_profile" "${AWS_PROFILE_OPT}"
    set_metadata "aws_profile_set" "true"

    # AWS region — mandatory, so unlike profile above, "still empty" always
    # means "still needs resolving" and doubles as its own tracking.
    [[ -z "${AWS_REGION}" ]] && AWS_REGION="$(get_metadata "aws_region")"
    resolve_aws_region
    if [[ -z "${AWS_REGION}" ]]; then
      AWS_REGION="$(prompt_line 'AWS region (required): ' || true)"
    fi
    if [[ -z "${AWS_REGION}" ]]; then
      echo "ERROR: AWS region is required. Use --aws-region, AWS_REGION, or configure the AWS CLI." >&2
      exit 1
    fi
    set_metadata "aws_region" "${AWS_REGION}"
  fi

  # Install mode — false is both the default and a valid deliberate answer
  # ("use an existing cluster"), so it needs the same "_set" tracking as
  # profile above rather than relying on its own truthiness. Applies to
  # either cloud provider — --install-eks provisions an EKS or GKE cluster
  # depending on cloud_provider above (see phase_eks_cluster).
  # --airgapped builds the cluster itself (private network, endpoints, node instance profile): there is no existing-cluster mode.
  if airgap_on && [[ "${INSTALL_EKS_EXPLICIT}" != true ]]; then INSTALL_EKS=true; fi
  if [[ "${INSTALL_EKS_EXPLICIT}" != true ]] && ! airgap_on; then
    if [[ "$(get_metadata "install_eks_set")" == "true" ]]; then
      [[ "$(get_metadata "install_eks")" == "true" ]] && INSTALL_EKS=true
    else
      local mode
      mode="$(prompt_line 'Provision a new cluster, or use an existing one? [new/existing] (default: existing): ' || true)"
      [[ "${mode}" == "new" ]] && INSTALL_EKS=true
    fi
  fi
  if airgap_on && [[ "${INSTALL_EKS}" != true ]]; then
    echo "ERROR: --airgapped installs the cluster itself (its private network, VPC endpoints and node instance profile): it cannot be used with --no-install-eks or an existing cluster." >&2
    exit 1
  fi
  set_metadata "install_eks" "${INSTALL_EKS}"
  set_metadata "install_eks_set" "true"

  # Provision strategy — only meaningful when this installer is provisioning
  # the cluster itself; bring-your-own-cluster installs skip this entirely
  # (nothing here to size). First-run-only like cloud_provider above: once
  # persisted, always wins regardless of what --provision-strategy says on a
  # later invocation.
  if [[ "${INSTALL_EKS}" == true ]]; then
    if [[ "$(get_metadata "provision_strategy_set")" == "true" ]]; then
      PROVISION_STRATEGY="$(get_metadata "provision_strategy")"
    else
      if [[ "${PROVISION_STRATEGY_EXPLICIT}" != true ]]; then
        cat >&2 <<'EOF'

How much infrastructure should this install provision?
  1) min — single-AZ/zone, cheapest, PoC only (an AZ/zone outage takes the
           whole service down; see terraform/aws/eks's provision_strategy
           variable for exactly what this pins to one AZ/zone) (default)
  2) ha  — multi-AZ/zone
  3) max — extra node/AZ headroom for maximum resilience
EOF
        local strategy_answer
        strategy_answer="$(prompt_line 'Provision strategy [min/ha/max] (default: min): ' || true)"
        case "${strategy_answer}" in
          ha) PROVISION_STRATEGY=ha ;;
          max) PROVISION_STRATEGY=max ;;
          min|"") PROVISION_STRATEGY=min ;;
          *)
            echo "ERROR: provision strategy must be 'min', 'ha', or 'max', got '${strategy_answer}'." >&2
            exit 1
            ;;
        esac
      fi
      set_metadata "provision_strategy" "${PROVISION_STRATEGY}"
      set_metadata "provision_strategy_set" "true"
    fi
  else
    # Your own cluster: nothing to ask, but the strategy still sizes the data tier and the replicas, so a re-run keeps it.
    if [[ "${PROVISION_STRATEGY_EXPLICIT}" == true ]]; then
      set_metadata "provision_strategy" "${PROVISION_STRATEGY}"
    elif [[ -n "$(get_metadata "provision_strategy")" ]]; then
      PROVISION_STRATEGY="$(get_metadata "provision_strategy")"
    fi
  fi

  # API server exposure + NAT topology. First-run-only for the reasons given
  # at CLUSTER_PUBLIC_ACCESS's declaration: silently re-exposing a control
  # plane, or silently changing the egress IP a customer's firewall pins, are
  # both changes nobody would think to look for in an -auto-approve apply.
  # Not prompted interactively -- both are deliberate, network-dependent
  # choices that need the operator to already know their routing story, and
  # the defaults (public endpoint, NAT per provision_strategy) are correct for
  # the common case.
  if [[ "${INSTALL_EKS}" == true && "${CLOUD_PROVIDER}" != "gke" ]]; then
    if [[ "$(get_metadata "cluster_endpoint_set")" == "true" ]]; then
      CLUSTER_PUBLIC_ACCESS="$(get_metadata "cluster_public_access")"
      CLUSTER_PUBLIC_ACCESS_CIDRS="$(get_metadata "cluster_public_access_cidrs")"
      CLUSTER_API_ALLOWED_CIDRS="$(get_metadata "cluster_api_allowed_cidrs")"
    elif [[ "${CLUSTER_ENDPOINT_EXPLICIT}" == true ]]; then
      # A private-only endpoint with no allowed CIDRs is unreachable from
      # anywhere except the nodes themselves -- catch it here rather than
      # after a 15-minute apply that ends in a cluster nobody can kubectl to.
      if [[ "${CLUSTER_PUBLIC_ACCESS}" == false && -z "${CLUSTER_API_ALLOWED_CIDRS}" ]] && ! airgap_on; then
        echo "ERROR: --private-api-endpoint needs --api-allowed-cidrs <cidrs> — the CIDRs your operators reach the VPC from (Transit Gateway/Direct Connect/VPN). Without it the Kubernetes API is reachable from nothing but the cluster's own nodes." >&2
        exit 1
      fi
      set_metadata "cluster_public_access" "${CLUSTER_PUBLIC_ACCESS}"
      set_metadata "cluster_public_access_cidrs" "${CLUSTER_PUBLIC_ACCESS_CIDRS}"
      set_metadata "cluster_api_allowed_cidrs" "${CLUSTER_API_ALLOWED_CIDRS}"
      set_metadata "cluster_endpoint_set" "true"
    fi

    if [[ "$(get_metadata "single_nat_gateway_set")" == "true" ]]; then
      SINGLE_NAT_GATEWAY="$(get_metadata "single_nat_gateway")"
    elif [[ "${SINGLE_NAT_GATEWAY_EXPLICIT}" == true ]]; then
      set_metadata "single_nat_gateway" "${SINGLE_NAT_GATEWAY}"
      set_metadata "single_nat_gateway_set" "true"
    fi
  fi

  # Bring-your-own-VPC — only meaningful for AWS EKS provisioning (no GKE
  # equivalent exists yet). First-run-only like provision_strategy above:
  # once persisted, always wins regardless of what --vpc-id says on a later
  # invocation (switching VPCs mid-install isn't a thing this installer
  # supports, same reasoning as cloud_provider/provision_strategy).
  if [[ "${INSTALL_EKS}" == true && "${CLOUD_PROVIDER}" != "gke" ]]; then
    # Until the cluster exists, a corrected --vpc-id/--private-subnet-ids (the first run may have stopped at the VPC preflight)
    # replaces the saved choice; once it exists the saved one wins, and a different VPC is refused.
    local vpc_saved_set vpc_cluster_exists=false
    vpc_saved_set="$(get_metadata "vpc_id_set")"
    if [[ "${vpc_saved_set}" == "true" && -n "${VPC_ID}" ]]; then
      if [[ "$(get_phase_status eks-cluster)" == "done" ]] \
        || aws eks describe-cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" >/dev/null 2>&1; then
        vpc_cluster_exists=true
      fi
      if [[ "${vpc_cluster_exists}" != true ]]; then vpc_saved_set=false; fi
    fi
    if [[ "${vpc_saved_set}" == "true" ]]; then
      if [[ -n "${VPC_ID}" && "${VPC_ID}" != "$(get_metadata "vpc_id")" ]]; then
        echo "ERROR: the cluster already runs in VPC '$(get_metadata "vpc_id")' (empty = the installer's own VPC); --vpc-id ${VPC_ID} cannot change that." >&2
        exit 1
      fi
      VPC_ID="$(get_metadata "vpc_id")"
      PRIVATE_SUBNET_IDS="$(get_metadata "private_subnet_ids")"
      PUBLIC_SUBNET_IDS="$(get_metadata "public_subnet_ids")"
    else
      if [[ -z "${VPC_ID}" ]]; then
        cat >&2 <<'EOF'

Provision a new VPC, or attach to an existing one?
  new (default) — this installer creates and manages its own VPC/subnets.
  existing      — bring your own VPC (e.g. your AWS account's SCP denies
                  ec2:CreateVpc). Your subnets must already have outbound
                  internet routing (NAT/IGW) — this installer does not
                  create one in this mode.
EOF
        local vpc_answer
        vpc_answer="$(prompt_line 'VPC [new/existing] (default: new): ' || true)"
        if [[ "${vpc_answer}" == "existing" ]]; then
          VPC_ID="$(prompt_line 'Existing VPC ID: ' || true)"
          PRIVATE_SUBNET_IDS="$(prompt_line 'Private subnet IDs, comma-separated (>=2, one per AZ; order matters under provision_strategy=min — only the first is used): ' || true)"
          PUBLIC_SUBNET_IDS="$(prompt_line 'Public subnet IDs, comma-separated (blank if the VPC has none; only an internet-facing load balancer needs them): ' || true)"
          if [[ -z "${VPC_ID}" || -z "${PRIVATE_SUBNET_IDS}" ]]; then
            echo "ERROR: bring-your-own-VPC needs a VPC ID and the private subnet IDs." >&2
            exit 1
          fi
        fi
      fi
      set_metadata "vpc_id" "${VPC_ID}"
      set_metadata "private_subnet_ids" "${PRIVATE_SUBNET_IDS}"
      set_metadata "public_subnet_ids" "${PUBLIC_SUBNET_IDS}"
      set_metadata "vpc_id_set" "true"
    fi

    # Normalize once here (covers both the metadata-loaded and freshly-set
    # branches above) so every later consumer — the preflight check and
    # write_eks_tfvars's tfvars generation — can trust these are already
    # trimmed with no empty entries. A stray leading/trailing/doubled comma
    # here previously produced an empty string list element that sailed
    # straight through to `tofu apply`, where it surfaced as a cryptic
    # "InvalidID: The ID '' is not valid" deep inside an aws_ec2_tag
    # resource instead of a clear error at input-resolution time.
    if [[ -n "${VPC_ID}" ]]; then
      PRIVATE_SUBNET_IDS="$(normalize_subnet_ids "${PRIVATE_SUBNET_IDS}" "--private-subnet-ids")"
      [[ -n "${PUBLIC_SUBNET_IDS}" ]] && PUBLIC_SUBNET_IDS="$(normalize_subnet_ids "${PUBLIC_SUBNET_IDS}" "--public-subnet-ids")"
      set_metadata "private_subnet_ids" "${PRIVATE_SUBNET_IDS}"
      set_metadata "public_subnet_ids" "${PUBLIC_SUBNET_IDS}"
    fi
  fi

  # Products — mandatory, at least one; "still empty" doubles as "still needs
  # resolving," same as region above.
  [[ -z "${PRODUCTS_OPT}" ]] && PRODUCTS_OPT="$(get_metadata "products")"
  if [[ -z "${PRODUCTS_OPT}" ]]; then
    cat >&2 <<'EOF'

Which Straiker products should this install provision infrastructure for?
Select at least one.
  1) Ascend
  2) Defend
Shared system services (OpenSearch, Postgres, Redis) are installed either way.
EOF
    PRODUCTS_OPT="$(prompt_line 'Products to install, comma-separated (required, e.g. "1,2" or "ascend,defend"): ' || true)"
  fi
  # Normalize unconditionally, regardless of source (flag, persisted value, or
  # the prompt above) — every path must go through the same validation.
  PRODUCTS_OPT="$(normalize_products "${PRODUCTS_OPT}")"
  if [[ -z "${PRODUCTS_OPT}" ]]; then
    echo "ERROR: At least one product is required. Use --products ascend,defend (or select one interactively)." >&2
    exit 1
  fi
  set_metadata "products" "${PRODUCTS_OPT}"

  # Cluster name — resolved via flag/persisted/kubectl-context-auto-detect/
  # default; never persisted blank.
  [[ -z "${CLUSTER_NAME}" ]] && CLUSTER_NAME="$(get_metadata "cluster_name")"
  resolve_cluster_name
  scope_tf_work_dirs
  validate_cluster_name # also covers a name taken from the kubectl context or the remembered state
  set_metadata "cluster_name" "${CLUSTER_NAME}"

  # Namespace shared by every Straiker chart — resolved via flag/persisted/
  # prompt, defaulting to "straiker" if left blank; never persisted blank.
  [[ -z "${INFRA_NAMESPACE}" ]] && INFRA_NAMESPACE="$(get_metadata "namespace")"
  if [[ -z "${INFRA_NAMESPACE}" ]]; then
    INFRA_NAMESPACE="$(prompt_line 'Kubernetes namespace for all Straiker charts (default: straiker): ' || true)"
  fi
  [[ -z "${INFRA_NAMESPACE}" ]] && INFRA_NAMESPACE="straiker"
  set_metadata "namespace" "${INFRA_NAMESPACE}"

  # Straiker customer identity — mandatory, and captured before the AI
  # provider mode section below since trial-key mode needs it already
  # resolved.
  if [[ -z "${STRAIKER_CUSTOMER_NAME}" ]]; then
    STRAIKER_CUSTOMER_NAME="$(get_metadata "straiker_customer_name")"
  fi
  if [[ -z "${STRAIKER_CUSTOMER_KEY}" ]]; then
    STRAIKER_CUSTOMER_KEY="$(get_metadata "straiker_customer_key")"
  fi
  # With --release-dir nothing calls Straiker's artifact broker (the images and models come from the release), so the key is not
  # needed; only trial-key AI mode (never with --airgapped) still uses it.
  local key_required=true
  [[ -n "${RELEASE_DIR}" && "${AI_PROVIDER_MODE}" != "trial-key" ]] && key_required=false
  if [[ -z "${STRAIKER_CUSTOMER_NAME}" || ( -z "${STRAIKER_CUSTOMER_KEY}" && "${key_required}" == true ) ]]; then
    if [[ "${key_required}" == true ]]; then
      cat >&2 <<'EOF'

Straiker provides a per-customer name and API key (contact your Straiker
rep if you don't have them).
EOF
    else
      echo "" >&2
      echo "Straiker provides a customer name (contact your Straiker rep). With --release-dir no customer key is needed." >&2
    fi
    [[ -z "${STRAIKER_CUSTOMER_NAME}" ]] && STRAIKER_CUSTOMER_NAME="$(prompt_line 'Straiker customer name (required): ' || true)"
    [[ -z "${STRAIKER_CUSTOMER_KEY}" && "${key_required}" == true ]] && STRAIKER_CUSTOMER_KEY="$(prompt_line 'Straiker customer key (required): ' || true)"
    if [[ -z "${STRAIKER_CUSTOMER_NAME}" || ( -z "${STRAIKER_CUSTOMER_KEY}" && "${key_required}" == true ) ]]; then
      if [[ "${key_required}" == true ]]; then
        echo "ERROR: Both a Straiker customer name and key are required (--straiker-customer-name/--straiker-customer-key)." >&2
      else
        echo "ERROR: A Straiker customer name is required (--straiker-customer-name)." >&2
      fi
      exit 1
    fi
  fi
  set_metadata "straiker_customer_name" "${STRAIKER_CUSTOMER_NAME}"
  set_metadata "straiker_customer_key" "${STRAIKER_CUSTOMER_KEY}"

  # Tailscale credentials/config for edgeType=tailscale — always
  # bring-your-own now (no more shared-tailnet mode, so no dependency on
  # STRAIKER_CUSTOMER_NAME/KEY here).
  if [[ "${EDGE_TYPE}" == "tailscale" ]]; then
    if secret_key_exists "TAILSCALE_OAUTH_CLIENT_ID" && secret_key_exists "TAILSCALE_OAUTH_CLIENT_SECRET"; then
      log "Tailscale OAuth client already present in '${SHARED_SECRETS_NAME}' — leaving as-is."
    else
      cat >&2 <<'EOF'

Tailscale edge type needs the OAuth client ID/secret from the client you
created in the Tailscale admin console (Settings/Trust credentials → OAuth
clients), scoped to tag:k8s-operator — see examples/edge/tailscale.md.
Checking this shell's environment for
TAILSCALE_OAUTH_CLIENT_ID/TAILSCALE_OAUTH_CLIENT_SECRET first — if either is
already set, it's used automatically, no prompt needed.
EOF
      TAILSCALE_OAUTH_CLIENT_ID="${TAILSCALE_OAUTH_CLIENT_ID:-}"
      [[ -z "${TAILSCALE_OAUTH_CLIENT_ID}" ]] && TAILSCALE_OAUTH_CLIENT_ID="$(prompt_line 'Tailscale OAuth client ID: ' || true)"
      TAILSCALE_OAUTH_CLIENT_SECRET="${TAILSCALE_OAUTH_CLIENT_SECRET:-}"
      [[ -z "${TAILSCALE_OAUTH_CLIENT_SECRET}" ]] && TAILSCALE_OAUTH_CLIENT_SECRET="$(prompt_line 'Tailscale OAuth client secret: ' || true)"
      if [[ -z "${TAILSCALE_OAUTH_CLIENT_ID}" || -z "${TAILSCALE_OAUTH_CLIENT_SECRET}" ]]; then
        echo "ERROR: 'tailscale' edge type needs both a client ID and client secret. Set TAILSCALE_OAUTH_CLIENT_ID/TAILSCALE_OAUTH_CLIENT_SECRET in this shell, or re-run and answer the prompts." >&2
        exit 1
      fi
    fi

    # Not a secret — see TAILSCALE_CLUSTER_ISSUER_EMAIL's declaration up top.
    if [[ -z "${TAILSCALE_CLUSTER_ISSUER_EMAIL}" ]]; then
      TAILSCALE_CLUSTER_ISSUER_EMAIL="$(get_metadata "tailscale_cluster_issuer_email")"
    fi
    if [[ -z "${TAILSCALE_CLUSTER_ISSUER_EMAIL}" ]]; then
      cat >&2 <<'EOF'

Let's Encrypt requires a contact email for the ACME account
charts/straiker-edge's ClusterIssuer registers (renewal/expiry notices).
EOF
      TAILSCALE_CLUSTER_ISSUER_EMAIL="$(prompt_line "Cluster issuer contact email: " || true)"
      if [[ -z "${TAILSCALE_CLUSTER_ISSUER_EMAIL}" ]]; then
        echo "ERROR: 'tailscale' edge type needs a cluster issuer contact email. Set TAILSCALE_CLUSTER_ISSUER_EMAIL in this shell, or re-run and answer the prompt." >&2
        exit 1
      fi
    fi
    set_metadata "tailscale_cluster_issuer_email" "${TAILSCALE_CLUSTER_ISSUER_EMAIL}"
  fi

  # AI provider mode + credential(s) for Ascend's recon-agent — only asked
  # when 'ascend' is selected. The credential value is collected here (not
  # deferred to the later 'ai-provider-secrets' phase) so picking a mode has
  # an immediate next step; that phase just writes what got captured here
  # once the cluster/Secret exist. Checks the live Secret first to avoid
  # re-prompting once a key's already stored.
  if [[ ",${PRODUCTS_OPT}," == *",ascend,"* ]]; then
    if [[ -z "${AI_PROVIDER_MODE}" ]]; then
      AI_PROVIDER_MODE="$(get_metadata "ai_provider_mode")"
    fi
    if [[ -z "${AI_PROVIDER_MODE}" ]]; then
      cat >&2 <<'EOF'

Ascend's automated red-teaming agent needs its own AI provider access
(separate from whatever target system/model is actually being tested). Pick
how it should reach one:
  1) own-keys  — bring your own OpenAI/Anthropic/xAI API key(s). Already
                 exported OPENAI_API_KEY/ANTHROPIC_API_KEY/XAI_API_KEY in
                 this shell are picked up automatically, no prompt needed.
  2) bedrock   — use AWS Bedrock via EKS Pod Identity. The installer
                 creates a dedicated IAM role with bedrock:InvokeModel and
                 binds it to bifrost's ServiceAccount automatically — no
                 static keys or prompts needed. You'll need to request
                 access to these two models in the AWS Console:
                   - anthropic.claude-haiku-4-5-20251001-v1:0
                   - anthropic.claude-sonnet-4-6
  3) trial-key — use a Straiker-hosted temporary virtual key (up to 30 days,
                 PoC/trial use only), fetched automatically using your
                 Straiker customer name/key — ask your Straiker contact to
                 enable trial access for your account first.
EOF
      local ai_mode_answer
      ai_mode_answer="$(prompt_line 'AI provider mode [own-keys/bedrock/trial-key] (default: own-keys): ' || true)"
      case "${ai_mode_answer}" in
        1|own-keys|"") AI_PROVIDER_MODE=own-keys ;;
        2|bedrock) AI_PROVIDER_MODE=bedrock ;;
        3|trial-key) AI_PROVIDER_MODE=trial-key ;;
        *)
          echo "ERROR: AI provider mode must be 'own-keys', 'bedrock', or 'trial-key', got '${ai_mode_answer}'. Use --ai-provider-mode <own-keys|bedrock|trial-key>." >&2
          exit 1
          ;;
      esac
    fi
    set_metadata "ai_provider_mode" "${AI_PROVIDER_MODE}"

    case "${AI_PROVIDER_MODE}" in
      own-keys)
        if secret_key_exists "SYS__OPENAI_API_KEY" || secret_key_exists "SYS__ANTHROPIC_API_KEY" || secret_key_exists "SYS__XAI_API_KEY"; then
          log "At least one own-keys provider key is already present in '${SHARED_SECRETS_NAME}' — leaving as-is. Use 'kubectl patch secret ${SHARED_SECRETS_NAME} -n ${INFRA_NAMESPACE} --type=merge -p ...' directly to change/add one."
        else
          cat >&2 <<'EOF'

Enter API keys for whichever LLM providers Ascend's agent should use (leave
any blank to skip that provider entirely — bifrost just won't route to it).
At least one is required.

Checking this shell's environment for OPENAI_API_KEY/ANTHROPIC_API_KEY/
XAI_API_KEY — any that are already set are used automatically, with no
prompt; you'll only be asked for the ones that aren't:
EOF
          local env_var
          for env_var in OPENAI_API_KEY ANTHROPIC_API_KEY XAI_API_KEY; do
            if [[ -n "${!env_var:-}" ]]; then
              echo "  ${env_var} is set — will be used." >&2
            else
              echo "  ${env_var} is not set — you'll be prompted for it." >&2
            fi
          done
          AI_OPENAI_KEY="${OPENAI_API_KEY:-}"
          [[ -z "${AI_OPENAI_KEY}" ]] && AI_OPENAI_KEY="$(prompt_line 'OpenAI API key (blank to skip): ' || true)"
          AI_ANTHROPIC_KEY="${ANTHROPIC_API_KEY:-}"
          [[ -z "${AI_ANTHROPIC_KEY}" ]] && AI_ANTHROPIC_KEY="$(prompt_line 'Anthropic API key (blank to skip): ' || true)"
          AI_XAI_KEY="${XAI_API_KEY:-}"
          [[ -z "${AI_XAI_KEY}" ]] && AI_XAI_KEY="$(prompt_line 'xAI API key (blank to skip): ' || true)"
          if [[ -z "${AI_OPENAI_KEY}" && -z "${AI_ANTHROPIC_KEY}" && -z "${AI_XAI_KEY}" ]]; then
            echo "ERROR: 'own-keys' mode needs at least one provider API key. Set OPENAI_API_KEY/ANTHROPIC_API_KEY/XAI_API_KEY in this shell, or re-run and answer the prompt." >&2
            exit 1
          fi
        fi
        ;;
      bedrock)
        if [[ -z "$(get_metadata "bedrock_region")" ]]; then
          # Use the already-resolved AWS region — no need to ask.
          local bedrock_region="${AWS_REGION:-us-east-1}"
          cat >&2 <<EOF

Bedrock mode: the installer will create a dedicated IAM role with
bedrock:InvokeModel/InvokeModelWithResponseStream and bind it to bifrost's
ServiceAccount via EKS Pod Identity — no static keys needed.

The Bedrock "Model access" page is retired: models switch on at first use,
but first-time Anthropic users may need to submit a use-case form (open the
model once in the Bedrock playground). Ascend is pinned to exactly these two
model IDs and won't use any others, so there's no need to enable more:
  - anthropic.claude-haiku-4-5-20251001-v1:0
  - anthropic.claude-sonnet-4-6

Both are invoked through a Bedrock cross-region inference profile (required
for these models — the plain on-demand model ID is rejected). Next you'll
choose which profile:

EOF
          log "Using AWS region '${bedrock_region}' for Bedrock."
          set_metadata "bedrock_region" "${bedrock_region}"

          local default_profile
          default_profile="$(bedrock_profile_for_region "${bedrock_region}")"
          cat >&2 <<EOF
Cross-region inference profile:
  regional — pins every request to the '${default_profile}' profile family
             (derived from region '${bedrock_region}'), so requests never
             leave it (recommended for onprem — data residency tends to
             matter more than the cost savings global offers). Not every
             model has an endpoint in every regional profile family (e.g.
             neither Haiku 4.5 nor Sonnet 4.6 have one in apac) — confirm
             both pinned models are available in '${default_profile}'
             before picking this.
  global   — dynamically routes to whichever region has capacity, no pricing
             premium.

EOF
          local bedrock_profile_answer bedrock_inference_profile
          bedrock_profile_answer="$(prompt_line "Bedrock inference profile [global/regional] (default: regional): " || true)"
          case "${bedrock_profile_answer}" in
            regional|"") bedrock_inference_profile="${default_profile}" ;;
            global) bedrock_inference_profile="global" ;;
            *)
              echo "ERROR: Bedrock inference profile must be 'global' or 'regional', got '${bedrock_profile_answer}'." >&2
              exit 1
              ;;
          esac
          log "Using Bedrock inference profile '${bedrock_inference_profile}'."
          set_metadata "bedrock_inference_profile" "${bedrock_inference_profile}"
        else
          log "Bedrock region already set: $(get_metadata "bedrock_region")."
          log "Bedrock inference profile already set: $(get_metadata "bedrock_inference_profile")."
        fi
        ;;
      trial-key)
        # base_url is needed by phase_straiker_ascend on every run, so it's
        # persisted even though the virtual key itself isn't re-fetched once
        # already stored.
        if secret_key_exists "BIFROST_API_KEY"; then
          log "A trial virtual key is already present in '${SHARED_SECRETS_NAME}' — leaving as-is."
          AI_TRIAL_BIFROST_BASE_URL="$(get_metadata "bifrost_trial_base_url")"
        else
          if [[ -z "${STRAIKER_CUSTOMER_KEY}" ]]; then
            STRAIKER_CUSTOMER_KEY="$(prompt_line 'Straiker customer key (required for the trial key): ' || true)"
            if [[ -z "${STRAIKER_CUSTOMER_KEY}" ]]; then
              echo "ERROR: --ai-provider-mode trial-key fetches the key from Straiker's broker and needs --straiker-customer-key." >&2
              exit 1
            fi
            set_metadata "straiker_customer_key" "${STRAIKER_CUSTOMER_KEY}"
          fi
          log "Fetching your Bifrost trial virtual key from the artifact broker..."
          local bifrost_trial_response
          bifrost_trial_response="$(curl -sf -H "Authorization: Bearer ${STRAIKER_CUSTOMER_KEY}" -H "X-Customer-Email: $(straiker_customer_email)" "${ARTIFACT_BROKER_BIFROST_TRIAL_URL}" || true)"
          if [[ -z "${bifrost_trial_response}" ]]; then
            bifrost_trial_response="$(curl -sf -H "Authorization: Bearer ${STRAIKER_CUSTOMER_KEY}" -H "X-Customer-Email: $(straiker_customer_email)" "${ARTIFACT_BROKER_BIFROST_TRIAL_URL}" || true)"
          fi
          if [[ -z "${bifrost_trial_response}" ]]; then
            echo "ERROR: Could not fetch your Bifrost trial virtual key from the artifact broker (${ARTIFACT_BROKER_BIFROST_TRIAL_URL}). Check network connectivity and that your Straiker contact has provisioned trial access for your account, then re-run." >&2
            exit 1
          fi
          AI_TRIAL_VIRTUAL_KEY="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("virtual_key",""))' <<< "${bifrost_trial_response}" 2>/dev/null)"
          if [[ -z "${AI_TRIAL_VIRTUAL_KEY}" ]]; then
            echo "ERROR: Unexpected response from the artifact broker's Bifrost trial endpoint: ${bifrost_trial_response}" >&2
            exit 1
          fi
          # Use base_url from the broker response when present; fall back to the
          # hardcoded default so installs work even when the customer secret
          # doesn't include that field yet.
          AI_TRIAL_BIFROST_BASE_URL="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("base_url",""))' <<< "${bifrost_trial_response}" 2>/dev/null)"
          [[ -n "${AI_TRIAL_BIFROST_BASE_URL}" ]] || AI_TRIAL_BIFROST_BASE_URL="${DEFAULT_BIFROST_BASE_URL}"
          set_metadata "bifrost_trial_base_url" "${AI_TRIAL_BIFROST_BASE_URL}"
        fi
        ;;
    esac
  fi

  # Customer CA for the pods: validated and stored in the state, so later runs keep it without the flag.
  if [[ -n "${CA_BUNDLE_FILE}" ]]; then
    store_customer_ca_bundle "${CA_BUNDLE_FILE}" || exit 1
  fi

  # Private DNS mode: check the certificate and zone now, with the region and credentials known, before anything is built.
  # Runs on every invocation (not only the first): a certificate can expire between runs.
  if dns_private; then
    check_private_dns_inputs "$(get_metadata "alb_certificate_arn")" || exit 1
  fi

  set_metadata "config_captured" "true"

  log "Config in use: aws_profile=${AWS_PROFILE_OPT:-<default>} aws_region=${AWS_REGION} install_eks=${INSTALL_EKS} cluster_name=${CLUSTER_NAME} namespace=${INFRA_NAMESPACE} products=${PRODUCTS_OPT:-<none>} ai_provider_mode=${AI_PROVIDER_MODE:-<n/a>} straiker_customer_name=${STRAIKER_CUSTOMER_NAME}"
}

require_resource_ack() {
  if [[ "$(get_metadata "resource_ack")" == "true" ]]; then
    return
  fi

  if [[ "${AUTO_YES}" == true ]]; then
    set_metadata "resource_ack" "true"
    return
  fi

  show_cost_estimate >&2

  cat >&2 <<EOF

This installer will create the following resources in your AWS account:
  - An S3 bucket for Terraform state, prefixed 's6r-' (e.g. s6r-onprem-tfstate-<region>-<account-id>)
  - If run with --install-eks: a full EKS stack under the 's6r-onprem' name (VPC, EKS
    cluster, managed node group, Karpenter IAM roles + SQS queue, networking)
  - Mirrored container images pushed to ECR repositories, and ~65 GB of model
    artifacts synced into an S3 bucket (all supported models are synced regardless
    of which products you select above; only the products you pick get deployed
    as running inference services)

This acknowledgement is recorded once in ~/.straiker/install.json and won't be asked again.

Type 'straiker' and press Enter to accept and continue.
EOF

  local typed
  if ! typed="$(prompt_line '> ')"; then
    echo "ERROR: No interactive terminal available to confirm resource creation. Re-run with --yes if you're sure." >&2
    exit 1
  fi
  if [[ "${typed}" != "straiker" ]]; then
    echo "ERROR: Acknowledgement not confirmed; aborting." >&2
    exit 1
  fi
  set_metadata "resource_ack" "true"
}

run_phase() {
  local phase=$1
  local status
  status="$(get_phase_status "${phase}")"

  # --rerun-phase forces each selected phase once: a phase that is started forced leaves the list, so a later pass (the
  # wrapper resumes without the flag) does not restart one that is waiting, but still forces the ones not reached yet.
  local force=false pending
  pending=" $(get_metadata "rerun_pending") "
  if [[ "${pending}" == *" ${phase} "* ]]; then
    force=true
    pending="${pending/ ${phase} / }"
    set_metadata "rerun_pending" "$(xargs <<<"${pending}")"
  fi
  FORCE_RERUN="${force}"
  if [[ "${force}" != true && "${status}" == "done" ]]; then
    log "Skipping '${phase}' (already done). Use --rerun-phase to force."
    return
  fi

  CURRENT_PHASE="${phase}"
  set_phase_status "${phase}" "in_progress"
  log "Phase '${phase}'..."
  setup_charts_root

  case "${phase}" in
    eks-tfbe) phase_eks_tfbe ;;
    dns-zone) phase_dns_zone ;;
    eks-cluster) phase_eks_cluster ;;
    karpenter) phase_karpenter ;;
    k8s-preflight) phase_k8s_preflight ;;
    aws-artifacts) phase_aws_artifacts ;;
    gateway-cert) phase_gateway_cert ;;
    aws-data) phase_aws_data ;;
    external-secrets) phase_external_secrets ;;
    artifacts-sync) phase_artifacts_sync ;;
    straiker-system) phase_straiker_system ;;
    shared-secrets) phase_shared_secrets ;;
    clickhouse) phase_clickhouse ;;
    data-bootstrap) phase_data_bootstrap ;;
    ch-sync) phase_ch_sync ;;
    platform-services) phase_platform_services ;;
    ingest) phase_ingest ;;
    verify-data-layer) phase_verify_data_layer ;;
    ai-provider-secrets) phase_ai_provider_secrets ;;
    identity) phase_identity ;;
    straiker-core) phase_straiker_core ;;
    straiker-inference) phase_straiker_inference ;;
    straiker-argus-v3) phase_straiker_argus_v3 ;;
    straiker-ascend) phase_straiker_ascend ;;
    tailscale-operator) phase_tailscale_operator ;;
    edge-infra) phase_edge_infra ;;
    cert-manager) phase_cert_manager ;;
    alb-controller) phase_alb_controller ;;
    external-dns) phase_external_dns ;;
    cognito-triggers) phase_cognito_triggers ;;
    straiker-edge) phase_straiker_edge ;;
    observability) phase_observability ;;
    *)
      echo "ERROR: phase '${phase}' is not implemented." >&2
      exit 1
      ;;
  esac

  status="$(get_phase_status "${phase}")"
  if [[ "${status}" == "blocked" || "${status}" == "skipped" ]]; then
    return
  fi
  set_phase_status "${phase}" "done"
}

# One-off action, not part of the normal phase pipeline: re-imports a
# certificate into the ARN already recorded as alb_certificate_arn — useful
# for rotating an imported certificate that doesn't auto-renew itself (the
# --alb-certificate-arn you provide for alb, or for xalb without
# --xalb-route53). Only works against an ARN that's itself an imported
# certificate — ACM rejects `import-certificate --certificate-arn`
# targeting an ACM-issued one, so this has no use (and isn't needed) for
# xalb --xalb-route53's auto-issued/DNS-validated certificate, which
# renews itself. Re-imports
# into the SAME ARN, so charts/straiker-edge's Ingress (which references
# the ARN, not the cert content) needs no changes, and no Helm
# upgrade/restart is needed — the ALB picks up the new content
# automatically.
update_alb_certificate() {
  require_command aws

  local arn
  arn="$(get_metadata "alb_certificate_arn")"
  if [[ -z "${arn}" ]]; then
    echo "ERROR: No ALB certificate ARN on record. Run the installer with --edge-type alb or xalb first." >&2
    exit 1
  fi
  if [[ -z "${ALB_CERT_FILE}" || -z "${ALB_KEY_FILE}" ]]; then
    echo "ERROR: --alb-cert-file and --alb-key-file are required." >&2
    exit 1
  fi
  if [[ ! -f "${ALB_CERT_FILE}" ]]; then
    echo "ERROR: Certificate file '${ALB_CERT_FILE}' not found." >&2
    exit 1
  fi
  if [[ ! -f "${ALB_KEY_FILE}" ]]; then
    echo "ERROR: Key file '${ALB_KEY_FILE}' not found." >&2
    exit 1
  fi
  if [[ -n "${ALB_CHAIN_FILE}" && ! -f "${ALB_CHAIN_FILE}" ]]; then
    echo "ERROR: Certificate chain file '${ALB_CHAIN_FILE}' not found." >&2
    exit 1
  fi

  local cmd=(
    aws acm import-certificate --certificate-arn "${arn}"
    --certificate "fileb://${ALB_CERT_FILE}"
    --private-key "fileb://${ALB_KEY_FILE}"
    --region "${AWS_REGION}"
  )
  if [[ -n "${ALB_CHAIN_FILE}" ]]; then
    cmd+=(--certificate-chain "fileb://${ALB_CHAIN_FILE}")
  fi
  "${cmd[@]}"

  log "Certificate updated in place (ARN ${arn}). The ALB picks it up automatically — no Helm upgrade or restart needed."
}

main() {
  trap 'on_error $LINENO' ERR
  trap on_interrupt HUP INT TERM
  trap on_exit_report EXIT

  parse_args "$@"
  # The data tier is always on for AWS (see DATA_LAYER above).
  if [[ "${CLOUD_PROVIDER}" == "aws" ]]; then DATA_LAYER=true; else DATA_LAYER=false; fi
  # The data tier provisions ClickHouse and Aurora, which registry and grid need (grid's migration creates the
  # tables ingest writes to), so they join the default set. connect is always deployed too (connections and notifications);
  # its email delivery (SES) is the only part that depends on --dns-mode (see connect_ses_enabled). policy-consumer (controls
  # enforcement: it creates the policy.turns topic Argus writes, runs enforcement rules, alerts through connect) follows. An explicit
  # PLATFORM_SERVICES always wins.
  if [[ "${DATA_LAYER}" == "true" && "${PLATFORM_SERVICES_EXPLICIT}" != true ]]; then
    PLATFORM_SERVICES="foundation registry databridge portico grid api-gateway connect policy-consumer"
  fi
  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    resolve_gcp_region
    resolve_gcp_project
  else
    if [[ -n "${AWS_PROFILE_OPT}" ]]; then
      export AWS_PROFILE="${AWS_PROFILE_OPT}"
    fi
    # A re-run without --aws-region/AWS_REGION uses the install's own region, not the shell's default one.
    if [[ -z "${AWS_REGION}" && -f "${STATE_FILE}" ]]; then AWS_REGION="$(get_metadata "aws_region" 2>/dev/null || true)"; fi
    resolve_aws_region
  fi
  ensure_state_file

  if [[ "${PLAN_ONLY}" == true ]]; then
    show_plan
    exit 0
  fi

  if [[ "${STATUS_ONLY}" == true ]]; then
    show_phase_summary
    exit 0
  fi

  if [[ "${UPDATE_ALB_CERTIFICATE}" == true ]]; then
    update_alb_certificate
    exit 0
  fi

  if [[ "${CHECK_DNS}" == true ]]; then
    check_private_dns_only
    exit 0
  fi

  check_state_matches_cluster
  restore_tf_prefix
  validate_cluster_name
  remember_airgap || exit 1 # --airgapped: remembered; the release must carry the OpenTofu bundle; tools present
  capture_install_config
  require_defend_prereqs
  remember_inference_settings || exit 1 # after capture_install_config: it needs the selected products
  remember_connect_oauth_settings # optional connect Slack/Teams OAuth: nothing happens without its flags
  remember_saas_auth
  remember_identity || exit 1 # --identity cognito|keycloak and the Keycloak settings: validated before anything is built
  # The gateway's domain/certificate choice is validated now, not 25 minutes into the install (same function, run without touching state).
  if [[ "${DATA_LAYER}" == "true" ]]; then
    ( mark_phase_blocked() { echo "ERROR: $1" >&2; return 1; }; set_metadata() { :; }; remember_gateway_settings ) || exit 1
  fi
  require_resource_ack
  build_phase_list
  # --rerun-phase: remember which phases to force (and for which selection). A run without it keeps that list only for the same
  # --phase/--from-phase selection (the wrapper's next passes); any other run drops it.
  local rerun_selection="${SELECT_PHASE}|${START_PHASE}"
  if [[ "${FORCE_RERUN}" == true ]]; then
    set_metadata "rerun_pending" "${RUN_PHASES[*]}"
    set_metadata "rerun_selection" "${rerun_selection}"
  elif [[ "${STRAIKER_RESUME_PASS:-}" != "1" || "$(get_metadata "rerun_selection")" != "${rerun_selection}" ]]; then
    # Only the wrapper's own next passes (STRAIKER_RESUME_PASS) continue a --rerun-phase run; any other run starts clean.
    set_metadata "rerun_pending" ""
  fi
  set_install_status "in_progress" "Installer started."
  set_metadata "install_eks" "${INSTALL_EKS}"
  set_metadata "aws_region" "${AWS_REGION}"
  set_metadata "installer_bundle_version" "${INSTALLER_BUNDLE_VERSION}"
  set_metadata "installer_bundle_home" "${INSTALLER_BUNDLE_HOME}"
  if [[ -n "${INSTALLER_BUNDLE_URL}" ]]; then
    set_metadata "installer_bundle_url" "${INSTALLER_BUNDLE_URL}"
  fi

  local phase
  for phase in "${RUN_PHASES[@]}"; do
    run_phase "${phase}"
    if [[ "${INSTALL_BLOCKED}" == true ]]; then
      log "Installer paused: ${BLOCK_MESSAGE}"
      log "Fix prerequisites and rerun the installer."
      exit 0
    fi
  done

  set_metadata "rerun_pending" ""
  set_install_status "done" "Installer completed."
  log "Install completed successfully."
  log "State file: ${STATE_FILE}"
  show_access_info
  show_connect_oauth_info
  show_api_client_reminder
  show_bootstrap_admin_reminder
  show_final_summary
}

main "$@"
