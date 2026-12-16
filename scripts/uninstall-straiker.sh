#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-.}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
INSTALLER_BUNDLE_HOME="${STRAIKER_INSTALLER_BUNDLE_HOME:-${REPO_ROOT}}"

# See install-straiker.sh — same reasoning, needed here since destroy also runs tofu init.
export TF_REGISTRY_CLIENT_TIMEOUT="${TF_REGISTRY_CLIENT_TIMEOUT:-30}"
export TF_PROVIDER_DOWNLOAD_RETRY="${TF_PROVIDER_DOWNLOAD_RETRY:-5}"

STATE_DIR="${HOME}/.straiker"
STATE_FILE="${STRAIKER_STATE_FILE:-${STATE_DIR}/install.json}"
STATE_SECTION="uninstall"
STATE_SCHEMA_VERSION=1

EKS_SRC="${REPO_ROOT}/terraform/aws/eks"
GKE_SRC="${REPO_ROOT}/terraform/gcp/gke"
# See install-straiker.sh — named EDGE_INFRA_* to avoid colliding with its
# unrelated charts/straiker-edge Helm-chart identifiers.
EDGE_INFRA_SRC="${REPO_ROOT}/terraform/aws/edge"
OBSERVABILITY_SRC="${REPO_ROOT}/terraform/aws/observability"

# Same fixed /tmp work root install-straiker.sh uses — destroy needs to see the
# same backend.tf/tfvars/provider cache/local state that install set up there.
TF_BASE_ROOT="${STRAIKER_TF_WORK_ROOT:-/tmp/straiker-tf}"
TF_WORK_ROOT="${TF_BASE_ROOT}"
set_tf_work_dirs() {
  EKS_DIR="${TF_WORK_ROOT}/aws/eks"
  GKE_DIR="${TF_WORK_ROOT}/gcp/gke"
  EDGE_INFRA_DIR="${TF_WORK_ROOT}/aws/edge"
  OBSERVABILITY_DIR="${TF_WORK_ROOT}/aws/observability"
  DATA_DIR="${TF_WORK_ROOT}/aws/data"
  ARTIFACTS_DIR="${TF_WORK_ROOT}/aws/artifacts"
}
set_tf_work_dirs
# One working directory per cluster, as install-straiker.sh (an explicit STRAIKER_TF_WORK_ROOT is used as given).
scope_tf_work_dirs() {
  [[ -z "${STRAIKER_TF_WORK_ROOT:-}" && -n "${CLUSTER_NAME}" ]] || return 0
  TF_WORK_ROOT="${TF_BASE_ROOT}/${CLUSTER_NAME}"
  set_tf_work_dirs
}

# Same shared plugin cache install-straiker.sh sets up.
export TF_PLUGIN_CACHE_DIR="${TF_PLUGIN_CACHE_DIR:-${TF_BASE_ROOT}/plugin-cache}"
mkdir -p "${TF_PLUGIN_CACHE_DIR}"

# An --airgapped install (install-straiker.sh) has no registry or GitHub to reach: `tofu init` without -upgrade (which re-resolves every
# provider and module online), with the provider mirror config the installer wrote. INIT_UPGRADE is empty then.
INIT_UPGRADE="-upgrade"
AIRGAP_BUNDLE=""
if [[ -f "${STATE_FILE}" ]] && python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("install", {}).get("metadata", {}).get("airgapped") == "true" else 1)' "${STATE_FILE}" 2>/dev/null; then
  INIT_UPGRADE=""
  export CHECKPOINT_DISABLE=1
  unset TF_PLUGIN_CACHE_DIR TF_PLUGIN_CACHE_MAY_BREAK_DEPENDENCY_LOCK_FILE
  # The install remembered where its release folder is: it holds the provider mirror, the module caches and the tofu binary, which
  # /tmp (cleared by many hosts) does not keep.
  airgap_rel="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("install", {}).get("metadata", {}).get("release_dir", ""))' "${STATE_FILE}" 2>/dev/null || true)"
  if [[ -n "${airgap_rel}" && -s "${airgap_rel}/tofu/manifest.json" ]]; then
    AIRGAP_BUNDLE="${airgap_rel}/tofu"
    mkdir -p "${HOME}/.straiker"
    (umask 077; cat > "${HOME}/.straiker/airgap.tofurc" <<RC
provider_installation {
  filesystem_mirror {
    path = "${AIRGAP_BUNDLE}/providers"
  }
  direct {
    exclude = ["*/*"]
  }
}
RC
    )
    export TF_CLI_CONFIG_FILE="${HOME}/.straiker/airgap.tofurc"
    airgap_os="$(uname -s | tr '[:upper:]' '[:lower:]')"; airgap_arch="$(uname -m)"
    case "${airgap_arch}" in x86_64) airgap_arch=amd64 ;; aarch64) airgap_arch=arm64 ;; esac
    if [[ -x "${AIRGAP_BUNDLE}/bin/${airgap_os}_${airgap_arch}/tofu" ]]; then export PATH="${AIRGAP_BUNDLE}/bin/${airgap_os}_${airgap_arch}:${PATH}"; fi
  else
    echo "WARNING: this install is air-gapped, but its release folder '${airgap_rel:-<not recorded>}' (with the tofu bundle) is not here: tofu would try the internet. Restore the folder and re-run." >&2
  fi
fi

# Air-gapped: a unit's module cache and provider lock come from the release folder when its working directory no longer has them.
seed_airgap_unit() { # <dir>
  [[ -n "${AIRGAP_BUNDLE}" ]] || return 0
  local dir=$1 unit
  unit="${dir#"${TF_WORK_ROOT}"/}"; unit="${unit//\//-}"
  if [[ ! -s "${dir}/.terraform/modules/modules.json" && -f "${AIRGAP_BUNDLE}/modules/${unit}/modules.json" ]]; then
    mkdir -p "${dir}/.terraform"; rm -rf "${dir}/.terraform/modules"
    cp -R "${AIRGAP_BUNDLE}/modules/${unit}" "${dir}/.terraform/modules"
  fi
  if [[ ! -f "${dir}/.terraform.lock.hcl" && -f "${AIRGAP_BUNDLE}/locks/${unit}.terraform.lock.hcl" ]]; then
    cp "${AIRGAP_BUNDLE}/locks/${unit}.terraform.lock.hcl" "${dir}/.terraform.lock.hcl"
  fi
}

NUKE_EKS_PATH="${INSTALLER_BUNDLE_HOME}/scripts/nuke-eks.sh"

DEFAULT_NAMESPACE="straiker"
DEFAULT_SECRET_NAME="straiker-registry"
DEFAULT_TIMEOUT="15m"

# Every release this installer manages in one namespace — uninstalled in this
# order (app layer before its infra dependency; artifact-sync and the
# inference models have no dependents either way) unless --release narrows it
# to just one. The 7 inference models (charts/straiker-inference — one
# release per model, named 'inference-<model>'), straiker-defend, and
# straiker-ascend are always listed regardless of which products were
# actually selected at install time; uninstalling a release that was never
# installed is already a no-op (see phase_helm_uninstall).
declare -a ALL_RELEASES=("straiker-edge" "straiker-core" "straiker-identity" "inference-antman" "inference-hulk" "inference-quicksilver" "inference-thor" "inference-vision" "inference-wanda" "inference-thanos" "straiker-defend" "straiker-ascend" "straiker-system" "straiker-artifact")

# These phases are fast, read-only-or-idempotent checks against live cluster
# state (helm/kubectl calls that already no-op cleanly on already-gone
# resources — see phase_helm_uninstall/delete_kept_resources) rather than
# slow provisioning work, so there's no benefit to skipping them via a
# persisted "done" flag the way install-straiker.sh's phases skip expensive
# terraform applies. Worse, that flag goes stale the moment anything gets
# reinstalled after a prior uninstall run (this install.json is shared with
# install-straiker.sh, which never resets these), silently turning a real
# uninstall into a no-op that still reports "completed successfully". Always
# re-verify these against reality instead of trusting the flag.
declare -a ALWAYS_RERUN_PHASES=("preflight" "helm-uninstall" "namespace-cleanup" "observability-destroy" "edge-infra-destroy" "data-destroy" "artifacts-destroy" "eks-cluster-destroy" "eks-tfbe-destroy")

NAMESPACE="${DEFAULT_NAMESPACE}"
RELEASE_NAME=""
REGISTRY_SECRET_NAME="${DEFAULT_SECRET_NAME}"
HELM_TIMEOUT="${DEFAULT_TIMEOUT}"

PLAN_ONLY=false
STATUS_ONLY=false
FORCE_RERUN=false
DELETE_NAMESPACE=false

DESTROY_EKS=false
PURGE_STATE_BUCKET=false
DATA_SRC="${REPO_ROOT}/terraform/aws/data"
ARTIFACTS_SRC="${REPO_ROOT}/terraform/aws/artifacts"
AUTO_YES=false
AWS_REGION="${AWS_REGION:-}"
TF_PREFIX=""
CLUSTER_NAME=""

# Not a flag the customer needs to pass here — resolve_destroy_inputs below
# always reads it from install.json's "install" section (set once, at
# install time, by install-straiker.sh; see that script's CLOUD_PROVIDER
# comment for why it's never reconsidered later). Only falls back to "aws"
# if the state file is missing/predates this field entirely.
CLOUD_PROVIDER="aws"
GCP_REGION=""
GCP_PROJECT_OPT=""

# Same reasoning as CLOUD_PROVIDER above — always read from install state
# (install-straiker.sh's PROVISION_STRATEGY), never a flag here. Needed so
# the regenerated destroy-time tfvars match what was actually applied
# (single_nat_gateway/system node subnet+sizing all key off this) rather
# than silently reverting to install-straiker.sh's current default (which
# is "min" as of this writing, unlike this fallback). This "ha" is
# deliberately NOT that default — it's what every install that predates
# this field entirely actually got (2 AZs, one NAT each, the only behavior
# that existed before provision_strategy was added), so it's what a destroy
# must reconstruct for those, regardless of whatever install-straiker.sh's
# own default happens to be at destroy time.
PROVISION_STRATEGY="ha"

SELECT_PHASE=""
START_PHASE=""

# data-destroy (terraform/aws/data: Aurora, MSK, OpenSearch, ElastiCache, EFS, Cognito, SES, DynamoDB, KMS, secrets, grid bucket)
# and artifacts-destroy (the ECR mirror, the models bucket, their pod identities) also run before eks-cluster-destroy: the data
# layer lives in the cluster's VPC and both modules own Pod Identity associations on the cluster.
# edge-infra-destroy must run before eks-cluster-destroy: its Terraform
# config looks up the cluster's own VPC via `data "aws_eks_cluster"` (see
# terraform/aws/edge/network.tf) to resolve subnet IDs for the resources
# being destroyed, which fails once the cluster itself is gone.
declare -a ALL_PHASES=("preflight" "helm-uninstall" "namespace-cleanup" "observability-destroy" "edge-infra-destroy" "data-destroy" "artifacts-destroy" "eks-cluster-destroy" "eks-tfbe-destroy")
declare -a RUN_PHASES=()
CURRENT_PHASE=""
UNINSTALL_BLOCKED=false
BLOCK_MESSAGE=""

usage() {
  cat <<'EOF'
Usage:
  uninstall-straiker.sh [options]

Options:
  --plan                         Show uninstaller phases and exit.
  --status                       Show state from ~/.straiker/install.json and exit.
  --phase <name>                 Run only one phase. Also accepts a managed release name
                                  (for example: straiker-ascend), treated as
                                  --phase helm-uninstall --release <name>.
  --from-phase <name>            Run from phase through the end. Also accepts a managed
                                  release name as an alias for helm-uninstall.
  --rerun-phase                  Re-run selected phases even if already marked done.
  --namespace <name>             Namespace to uninstall from (default: straiker).
  --release <name>               Uninstall only this one release, instead of every Straiker
                                  release in the namespace (straiker-core, straiker-system,
                                  straiker-artifact).
  --timeout <duration>           Helm wait timeout (default: 15m).
  --registry-secret-name <name>  Pull secret to delete along with --delete-namespace (default:
                                  straiker-registry).
  --delete-namespace             Full cleanup: delete resources kept across helm uninstall by
                                  helm.sh/resource-policy=keep (postgres's StatefulSet/Secret,
                                  model PVCs — real data), the registry pull secret, and finally
                                  the namespace itself.
  --destroy-eks                  Also destroy the EKS cluster + state bucket this installer
                                  provisioned via Terraform (--install-eks at install time).
                                  Interactively asks you to type the cluster name to confirm,
                                  unless --yes is also passed. DESTRUCTIVE.
  --purge-state-bucket           With --destroy-eks: after everything else is destroyed, delete every version in the
                                  Terraform state bucket and the bucket itself (a clean slate for a re-install). DESTRUCTIVE.
  --yes                          Skip the interactive confirmation for --destroy-eks
                                  (for non-interactive/automated use).
  --aws-region <region>          Override the AWS region read from install state.
  --aws-profile <name>           AWS CLI profile (default: AWS_PROFILE, else the profile recorded in the install state).
  --gcp-region <region>          Override the GCP region read from install state.
  --gcp-project <project-id>     Override the GCP project read from install state.
  --cluster-name <name>          Override the cluster name read from install state.
  --tf-prefix <prefix>           Override the state-bucket prefix read from install state.
  -h, --help                     Show help.
EOF
}

log() {
  echo "[*] $*"
}

require_command() {
  local cmd=$1
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "ERROR: required command '${cmd}' is not installed or not on PATH." >&2
    exit 1
  fi
}

ensure_state_file() {
  mkdir -p "$(dirname "${STATE_FILE}")"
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
    data[section] = {"status": "not_started", "updated_at": now, "phases": {}}
section_obj = data[section]
if "phases" not in section_obj:
    section_obj["phases"] = {}

if phase:
    phase_obj = section_obj["phases"].get(phase, {})
    phase_obj["status"] = status
    phase_obj["updated_at"] = now
    if message:
        phase_obj["message"] = message
    section_obj["phases"][phase] = phase_obj

section_obj["status"] = status if phase == "" else section_obj.get("status", "not_started")
section_obj["updated_at"] = now
if message and phase == "":
    section_obj["message"] = message

data["updated_at"] = now

with open(path, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2, sort_keys=True)
    f.write("\n")
PY
}

set_uninstall_status() {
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

get_install_metadata() {
  local key=$1
  if [[ ! -f "${STATE_FILE}" ]]; then
    return 0
  fi
  python3 - "${STATE_FILE}" "${key}" <<'PY'
import json, sys

path, key = sys.argv[1:]
with open(path, encoding="utf-8") as f:
    data = json.load(f)
print(data.get("install", {}).get("metadata", {}).get(key, ""))
PY
}

show_state() {
  ensure_state_file
  python3 - "${STATE_FILE}" <<'PY'
import json, sys

with open(sys.argv[1], encoding="utf-8") as f:
    data = json.load(f)
print(json.dumps(data, indent=2, sort_keys=True))
PY
}

show_plan() {
  cat <<'EOF'
Uninstaller phases:
  1) preflight           - Validate local tools and cluster access.
  2) helm-uninstall      - Uninstall Helm release(s) (wait for completion).
  3) namespace-cleanup   - Only with --delete-namespace: delete resources kept across helm
                            uninstall by helm.sh/resource-policy=keep (real data — postgres's
                            StatefulSet/Secret, model PVCs), the registry pull secret, and
                            finally the namespace itself.
  4) observability-destroy - (optional, requires --destroy-eks) destroy terraform/aws/observability:
                            the CloudWatch Observability add-on, its log groups, the alarms and
                            their SNS topic (AWS only).
  5) edge-infra-destroy  - (optional, requires --destroy-eks) destroy what terraform/aws/edge
                            created for edgeType=alb/xalb/tailscale: IAM roles, the AWS WAF Web ACL
                            and its log group, certificate, bastion (AWS only).
  6) data-destroy        - (optional, requires --destroy-eks) destroy terraform/aws/data: Aurora (and its final
                            snapshot), MSK, OpenSearch, ElastiCache, EFS, Cognito, SES identity and its DNS records,
                            DynamoDB, KMS keys, secrets (deleted for good, no recovery window) and the grid bucket
                            (emptied first). Account-wide service-linked roles are kept.
  7) artifacts-destroy   - (optional, requires --destroy-eks) destroy terraform/aws/artifacts: the ECR mirror
                            repositories (images deleted first) and the models bucket (emptied first).
  8) eks-cluster-destroy - (optional, requires --destroy-eks) destroy the EKS cluster via Terraform.
  9) eks-tfbe-destroy    - (optional, requires --destroy-eks) the Terraform state bucket is left in place; with
                            --purge-state-bucket every version is deleted and the bucket removed.

Notes:
  - Phases 4-7 only run with --destroy-eks. Phases 6 and 7 additionally require install
    state to confirm this installer provisioned EKS, and ask you to type the cluster name
    to confirm unless --yes is also passed. This permanently deletes cloud infrastructure.
EOF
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

is_valid_release() {
  local wanted=$1
  local release
  for release in "${ALL_RELEASES[@]}"; do
    if [[ "${release}" == "${wanted}" ]]; then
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

  if [[ -n "${SELECT_PHASE}" ]] && is_valid_release "${SELECT_PHASE}"; then
    if [[ -n "${RELEASE_NAME}" && "${RELEASE_NAME}" != "${SELECT_PHASE}" ]]; then
      echo "ERROR: --phase '${SELECT_PHASE}' conflicts with --release '${RELEASE_NAME}'." >&2
      exit 1
    fi
    RELEASE_NAME="${SELECT_PHASE}"
    SELECT_PHASE="helm-uninstall"
  fi

  if [[ -n "${START_PHASE}" ]] && is_valid_release "${START_PHASE}"; then
    if [[ -n "${RELEASE_NAME}" && "${RELEASE_NAME}" != "${START_PHASE}" ]]; then
      echo "ERROR: --from-phase '${START_PHASE}' conflicts with --release '${RELEASE_NAME}'." >&2
      exit 1
    fi
    RELEASE_NAME="${START_PHASE}"
    START_PHASE="helm-uninstall"
  fi

  if [[ -n "${SELECT_PHASE}" ]]; then
    if ! is_valid_phase "${SELECT_PHASE}"; then
      echo "ERROR: unknown phase '${SELECT_PHASE}'." >&2
      exit 1
    fi
    RUN_PHASES=("${SELECT_PHASE}")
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
      --namespace)
        NAMESPACE=${2:-}
        shift 2
        ;;
      --release)
        RELEASE_NAME=${2:-}
        shift 2
        ;;
      --timeout)
        HELM_TIMEOUT=${2:-}
        shift 2
        ;;
      --registry-secret-name)
        REGISTRY_SECRET_NAME=${2:-}
        shift 2
        ;;
      --delete-namespace)
        DELETE_NAMESPACE=true
        shift
        ;;
      --destroy-eks)
        DESTROY_EKS=true
        shift
        ;;
      --purge-state-bucket)
        PURGE_STATE_BUCKET=true
        shift
        ;;
      --yes)
        AUTO_YES=true
        shift
        ;;
      --aws-region)
        AWS_REGION=${2:-}
        shift 2
        ;;
      --aws-profile)
        export AWS_PROFILE=${2:-}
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
      --cluster-name)
        CLUSTER_NAME=${2:-}
        shift 2
        ;;
      --tf-prefix)
        TF_PREFIX=${2:-}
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
}

on_error() {
  local code=$?
  local line=$1
  local message="Failed in phase '${CURRENT_PHASE}' near line ${line}."
  if [[ -n "${CURRENT_PHASE}" ]]; then
    set_phase_status "${CURRENT_PHASE}" "failed" "${message}"
  fi
  set_uninstall_status "failed" "${message}"
  echo "ERROR: ${message}" >&2
  exit "${code}"
}

# See install-straiker.sh's on_interrupt — ERR doesn't fire on signals, so an
# abrupt session/connection death mid-phase needs its own handler.
on_interrupt() {
  local message="Interrupted in phase '${CURRENT_PHASE}' (signal received; the underlying tofu/helm command may have kept running server-side — verify directly before assuming nothing happened)."
  if [[ -n "${CURRENT_PHASE}" ]]; then
    set_phase_status "${CURRENT_PHASE}" "failed" "${message}"
  fi
  set_uninstall_status "failed" "${message}"
  echo "ERROR: ${message}" >&2
  exit 130
}

mark_phase_blocked() {
  local message=$1
  set_phase_status "${CURRENT_PHASE}" "blocked" "${message}"
  set_uninstall_status "blocked" "${message}"
  UNINSTALL_BLOCKED=true
  BLOCK_MESSAGE="${message}"
  log "Phase '${CURRENT_PHASE}' blocked: ${message}"
}

require_terraform_dir() {
  local dir=$1
  if [[ ! -d "${dir}" ]]; then
    mark_phase_blocked "Terraform config not found at '${dir}'. --destroy-eks requires a full clone of straiker-ai/onprem-installer (the installer bundle includes it automatically)."
    return 1
  fi
  return 0
}

# Copies the .tf sources plus any static .json assets they reference via
# file() (e.g. terraform/aws/edge's alb_controller_iam_policy.json) into the
# /tmp work dir, leaving .terraform/, backend.tf, terraform.auto.tfvars, and
# any state already there untouched. The .json copy is best-effort
# (suppressed error) since most modules don't have any.
sync_terraform_workdir() {
  local src=$1 dest=$2
  mkdir -p "${dest}"
  cp -f "${src}"/*.tf "${dest}/"
  cp -f "${src}"/*.json "${dest}/" 2>/dev/null || true
}

phase_preflight() {
  require_command helm
  require_command kubectl
  require_command python3
  if [[ "${DESTROY_EKS}" == true ]]; then
    resolve_destroy_inputs
    if [[ "${CLOUD_PROVIDER}" != "gke" ]]; then
      require_command aws
      require_aws_identity || return
    fi
  fi
  # Best-effort, not required -- a re-run after a successful --destroy-eks
  # (whose own cleanup_kubeconfig(_gke) already removed the context) has
  # nothing left to reach here, and that's success, not failure. Every
  # phase after this already tolerates an unreachable cluster gracefully on
  # its own (helm-uninstall's `helm status` check per release just reports
  # "does not exist" the same way it would for a genuinely-missing release),
  # so this just logs and moves on rather than hard-failing the whole run
  # before any of that gets a chance to run.
  if ! kubectl cluster-info >/dev/null 2>&1; then
    log "Cluster unreachable (already destroyed, or context removed) -- continuing best-effort; later phases no-op cleanly for anything that depends on it."
  fi
}

# Maps a release this script manages to the install-straiker.sh phase that
# installs it, so a real uninstall can invalidate that phase's persisted
# "done" status in install.json's separate "install" section (this script's
# own STATE_SECTION is "uninstall" — a completely different section of the
# same file). Without this, install-straiker.sh --status keeps reporting a
# phase "done" after this script has actually removed its release, and a
# later run trusts that stale flag and silently skips reinstalling it.
install_phase_for_release() {
  case "$1" in
    straiker-core) echo "straiker-core" ;;
    inference-*) echo "straiker-inference" ;;
    straiker-defend) echo "straiker-defend" ;;
    straiker-ascend) echo "straiker-ascend" ;;
    straiker-edge) echo "straiker-edge" ;;
    straiker-system) echo "straiker-system" ;;
    straiker-artifact) echo "artifacts-sync" ;;
    *) echo "" ;;
  esac
}

# `helm uninstall` deletes a release's resources sequentially, in template
# order -- not all at once, and with no awareness of cross-resource
# dependencies. On straiker-system specifically, that means its NodePool/
# ConfigMap can (and does) get deleted before its postgres StatefulSet, whose
# helm.sh/resource-policy=keep annotation means helm never deletes it at all
# (see delete_kept_resources above). Nothing stops the StatefulSet
# controller from noticing its pod is gone and trying to recreate it in that
# gap -- and since it has no idea an uninstall is in progress, it'll keep
# retrying against now-missing dependencies indefinitely (a stray
# replacement node, ConfigMap-not-found mount failures) rather than settling
# on its own. Scaling every Deployment/StatefulSet in the release to 0
# first removes any controller that could react to what gets deleted next,
# regardless of ordering -- and leaves a kept StatefulSet parked at 0
# replicas (clean) instead of stuck retrying forever.
scale_down_release_workloads() {
  local release=$1
  local kind name
  # (kind, name, selector) for each workload scaled down this call -- pods
  # themselves carry no meta.helm.sh/release-name annotation (only the
  # top-level Deployment/StatefulSet does), so the wait step below has to
  # match pods the same way Kubernetes itself does: via each workload's own
  # spec.selector.matchLabels, not by annotation or naming-convention guesses.
  local -a selectors=()

  for kind in deployment statefulset; do
    while IFS=$'\t' read -r name selector; do
      [[ -z "${name}" ]] && continue
      log "Scaling ${kind} '${name}' to 0 before uninstalling '${release}'..."
      kubectl -n "${NAMESPACE}" scale "${kind}" "${name}" --replicas=0 >/dev/null 2>&1 || true
      [[ -n "${selector}" ]] && selectors+=("${selector}")
    done <<< "$(kubectl -n "${NAMESPACE}" get "${kind}" -o json 2>/dev/null | python3 -c "
import json, sys
data = json.load(sys.stdin)
for item in data.get('items', []):
    ann = item.get('metadata', {}).get('annotations', {}) or {}
    if ann.get('meta.helm.sh/release-name') != '${release}':
        continue
    labels = item.get('spec', {}).get('selector', {}).get('matchLabels', {}) or {}
    selector = ','.join(f'{k}={v}' for k, v in labels.items())
    print(f\"{item['metadata']['name']}\t{selector}\")
")"
  done

  # Best-effort wait for those pods to actually go away -- scale is only
  # updating the spec; termination still takes a grace period. Not fatal if
  # this times out (helm uninstall proceeds regardless), just narrows the
  # window where a pod could still be terminating when the next resource
  # gets deleted.
  local sel waited=0
  while (( waited < 60 )); do
    local any_remaining=false
    for sel in "${selectors[@]+"${selectors[@]}"}"; do
      [[ -z "${sel}" ]] && continue
      local count
      count="$(kubectl -n "${NAMESPACE}" get pods --selector="${sel}" --no-headers 2>/dev/null | wc -l | tr -d ' ')"
      [[ "${count}" != "0" ]] && any_remaining=true
    done
    [[ "${any_remaining}" == false ]] && break
    sleep 5
    waited=$((waited + 5))
  done
}

phase_helm_uninstall() {
  local releases=("${ALL_RELEASES[@]}")
  if [[ -n "${RELEASE_NAME}" ]]; then
    releases=("${RELEASE_NAME}")
  else
    # Every release in the namespace, not just the ones this list knows: the platform services, Argus v3, ClickHouse, the data
    # jobs and the inference models are separate releases. Known app releases first, then anything else found, then the
    # infrastructure release (straiker-system: Karpenter pools, device plugin) and the artifact mirror last.
    local found r known
    found="$(helm list -n "${NAMESPACE}" -q 2>/dev/null || true)"
    releases=()
    for r in "${ALL_RELEASES[@]}"; do
      [[ "${r}" == "straiker-system" || "${r}" == "straiker-artifact" ]] && continue
      releases+=("${r}")
    done
    for r in ${found}; do
      known=false
      for k in "${ALL_RELEASES[@]}"; do [[ "${r}" == "${k}" ]] && known=true; done
      [[ "${known}" == true ]] || releases+=("${r}")
    done
    releases+=("straiker-system" "straiker-artifact")
  fi

  local release
  for release in "${releases[@]}"; do
    if helm status "${release}" -n "${NAMESPACE}" >/dev/null 2>&1; then
      if [[ "${release}" == "straiker-system" ]]; then
        # PodDisruptionBudgets (ClickHouse, keeper, inference, Argus) forbid evicting their pods, so Karpenter can never drain the
        # nodes once straiker-system's NodePools go: the uninstall then hangs until the Helm timeout. The workloads are gone or
        # going; drop the budgets first.
        kubectl -n "${NAMESPACE}" delete pdb --all --ignore-not-found >/dev/null 2>&1 || true
      fi
      scale_down_release_workloads "${release}"
      log "Uninstalling release '${release}'..."
      if ! helm uninstall "${release}" -n "${NAMESPACE}" --wait --timeout "${HELM_TIMEOUT}"; then
        if [[ "${DESTROY_EKS}" == true ]]; then
          # The whole cluster is about to be destroyed: a release that cannot finish (node or volume finalizers) must not stop
          # the teardown. The cluster destroy terminates the nodes and clears the finalizers.
          log "WARNING: uninstalling '${release}' did not finish; continuing, the cluster teardown below removes what is left."
        else
          mark_phase_blocked "Uninstalling release '${release}' failed (see above)."
          return
        fi
      fi
      local install_phase
      install_phase="$(install_phase_for_release "${release}")"
      if [[ -n "${install_phase}" ]]; then
        update_state "install" "${install_phase}" "not_started" "Reset by uninstall-straiker.sh after removing release '${release}'."
      fi
    else
      log "Release '${release}' does not exist in namespace '${NAMESPACE}'; skipping."
    fi
  done
}

# Resources annotated helm.sh/resource-policy=keep (postgres's StatefulSet +
# Secret, plus any GPU model PVCs) survive `helm uninstall` on purpose — that
# annotation only protects against Helm's own deletion logic, not a raw
# `kubectl delete namespace` (which cascades to everything regardless). So a
# real --delete-namespace already destroys these too; this just makes that
# explicit in the log instead of leaving it as a silent side effect of the
# namespace-wide cascade, since these specifically hold real data (postgres
# PGDATA, model files).
find_kept_resources() {
  local kind=$1
  kubectl -n "${NAMESPACE}" get "${kind}" -o json 2>/dev/null | python3 -c '
import json, sys
data = json.load(sys.stdin)
for item in data.get("items", []):
    ann = item.get("metadata", {}).get("annotations", {}) or {}
    if ann.get("helm.sh/resource-policy") == "keep":
        print(item["metadata"]["name"])
'
}

delete_kept_resources() {
  local kind name
  for kind in statefulset secret pvc; do
    while IFS= read -r name; do
      [[ -z "${name}" ]] && continue
      log "Deleting ${kind} '${name}' (kept across helm uninstall by helm.sh/resource-policy=keep)..."
      kubectl -n "${NAMESPACE}" delete "${kind}" "${name}" --ignore-not-found >/dev/null
    done <<< "$(find_kept_resources "${kind}")"
  done
}

phase_namespace_cleanup() {
  if [[ "${DELETE_NAMESPACE}" != true ]]; then
    log "Skipping namespace cleanup; pass --delete-namespace to enable."
    return
  fi
  delete_kept_resources
  kubectl delete secret "${REGISTRY_SECRET_NAME}" -n "${NAMESPACE}" --ignore-not-found >/dev/null
  log "Secret '${REGISTRY_SECRET_NAME}' removed from namespace '${NAMESPACE}'."
  kubectl delete namespace "${NAMESPACE}" --ignore-not-found >/dev/null
  log "Namespace '${NAMESPACE}' deletion requested."
}

resolve_destroy_inputs() {
  # cloud_provider is set once at install time and never reconsidered (see
  # the CLOUD_PROVIDER declaration above) — always trust install state over
  # any local default here, there is no flag to override it.
  local recorded_provider
  recorded_provider="$(get_install_metadata "cloud_provider")"
  [[ -n "${recorded_provider}" ]] && CLOUD_PROVIDER="${recorded_provider}"

  if [[ -z "${CLUSTER_NAME}" ]]; then
    CLUSTER_NAME="$(get_install_metadata "cluster_name")"
  fi
  scope_tf_work_dirs
  if [[ -z "${TF_PREFIX}" ]]; then
    TF_PREFIX="$(get_install_metadata "tf_prefix")"
  fi

  local recorded_strategy
  recorded_strategy="$(get_install_metadata "provision_strategy")"
  [[ -n "${recorded_strategy}" ]] && PROVISION_STRATEGY="${recorded_strategy}"

  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    if [[ -z "${GCP_REGION}" ]]; then
      GCP_REGION="$(get_install_metadata "gcp_region")"
    fi
    if [[ -z "${GCP_PROJECT_OPT}" ]]; then
      GCP_PROJECT_OPT="$(get_install_metadata "gcp_project")"
    fi
  else
    if [[ -z "${AWS_REGION}" ]]; then
      AWS_REGION="$(get_install_metadata "aws_region")"
    fi
    # Same account the install used: a teardown with the wrong (or no) credentials must never look like "nothing to destroy".
    if [[ -z "${AWS_PROFILE:-}" ]]; then
      local recorded_profile
      recorded_profile="$(get_install_metadata "aws_profile")"
      if [[ -n "${recorded_profile}" ]]; then export AWS_PROFILE="${recorded_profile}"; fi # not "&&": an empty profile (instance role) must not make the function return 1 and end the script silently
    fi
  fi
}

# Blocks a destroying run unless the AWS credentials work; a missing credential used to read as "state bucket not found".
require_aws_identity() {
  local caller
  caller="$(aws sts get-caller-identity --query Account --output text 2>&1)" || {
    mark_phase_blocked "AWS credentials do not work (profile '${AWS_PROFILE:-<default>}'): ${caller##*: }. Log in (aws sso login --profile <name>) or pass --aws-profile, then re-run."
    return 1
  }
  log "AWS account ${caller}, profile '${AWS_PROFILE:-<default>}', region ${AWS_REGION:-<unset>}."
}

# ---- One Terraform state per cluster ----
# The state bucket is named by --tf-prefix, region and account, and its keys are fixed: a second cluster with the same prefix in the
# same account and region would read the first one's state, and its apply would replace that cluster's resources. The owner is
# read from the state itself (the EKS state's cluster_name output, else the data tier's "project" tag); a state with no resources
# left (destroyed) has no owner.
tf_state_owner() {
  local bucket=$1 key owner
  for key in s6r-onprem/terraform.tfstate s6r-onprem/data.tfstate; do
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
  owner="$(tf_state_owner "${bucket}")"
  if [[ -n "${owner}" && "${owner}" != "${CLUSTER_NAME}" ]]; then
    mark_phase_blocked "The Terraform state bucket ${bucket} already holds cluster '${owner}' (same --tf-prefix '${TF_PREFIX}', account and region). Using it for '${CLUSTER_NAME}' would make Terraform replace that cluster's resources. This uninstall's state file names the same bucket: it would destroy that cluster. Check --cluster-name / --tf-prefix and the state file."
    return 1
  fi
}

# 0 = the state bucket exists; 1 = it is really gone (nothing to destroy); 2 = it could not be checked (phase blocked).
state_bucket_present() {
  local bucket=$1 out
  if out="$(aws s3api head-bucket --bucket "${bucket}" 2>&1)"; then
    return 0
  fi
  if [[ "${out}" == *"404"* || "${out}" == *"Not Found"* || "${out}" == *NoSuchBucket* ]]; then
    log "State bucket '${bucket}' not found; nothing to destroy."
    return 1
  fi
  mark_phase_blocked "Could not check the state bucket '${bucket}' (${out##*: }); not treating that as 'nothing to destroy'. Fix the AWS access and re-run."
  return 2
}

confirm_destruction() {
  local expected=$1
  if [[ "${AUTO_YES}" == true ]]; then
    return 0
  fi
  echo "This will permanently destroy cluster '${expected}' and its infrastructure." >&2
  # read -p's prompt only prints when read's OWN stdin is a terminal at the
  # point bash decides whether to show it -- under `curl | bash`, this
  # script's stdin is the pipe from curl, not a tty, so despite the
  # `< /dev/tty` redirect on this command making the actual read work fine,
  # the -p prompt text itself silently never appears (confirmed live: typing
  # blind still worked). Writing the prompt directly to /dev/tty first, then
  # a bare `read` with no -p, sidesteps that entirely -- same fix
  # install-straiker.sh's prompt_line() already uses.
  if [[ ! -e /dev/tty ]] || ! printf '%s' "Type the cluster name to confirm: " 2>/dev/null > /dev/tty; then
    mark_phase_blocked "No interactive terminal available to confirm destruction. Re-run with --yes if you're sure."
    return 1
  fi
  local typed=""
  if ! read -r typed < /dev/tty; then
    mark_phase_blocked "No interactive terminal available to confirm destruction. Re-run with --yes if you're sure."
    return 1
  fi
  if [[ "${typed}" != "${expected}" ]]; then
    mark_phase_blocked "Confirmation did not match cluster name '${expected}'; aborting destroy."
    return 1
  fi
  return 0
}

write_eks_backend_config() {
  local bucket_name=$1
  cat > "${EKS_DIR}/backend.tf" <<EOF
# Generated by scripts/uninstall-straiker.sh — safe to delete between runs.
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
# Generated by scripts/uninstall-straiker.sh — safe to delete between runs.
terraform {
  backend "gcs" {
    bucket = "${bucket_name}"
    prefix = "s6r-onprem/${key}"
  }
}
EOF
}

write_edge_infra_backend_config() {
  local bucket_name=$1
  cat > "${EDGE_INFRA_DIR}/backend.tf" <<EOF
# Generated by scripts/uninstall-straiker.sh — safe to delete between runs.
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
# Generated by scripts/uninstall-straiker.sh — safe to delete between runs.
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

write_eks_tfvars() {
  # Reconstructs the FULL list regardless of count (2 for min/ha, 3 for
  # max — see install-straiker.sh's write_eks_tfvars) rather than assuming
  # exactly 2; hardcoding 2 here would silently drop a 3rd AZ under
  # provision_strategy=max and could leave its resources out of the destroy
  # plan entirely.
  local azs az_json
  # An install into an existing VPC (--vpc-id) never records availability_zones: it records the VPC and subnet IDs, and the module
  # derives the zones from them. Rebuild exactly those variables.
  local byo_vpc byo_priv byo_pub priv_json pub_json="[]"
  byo_vpc="$(get_install_metadata "vpc_id")"
  if [[ -n "${byo_vpc}" ]]; then
    byo_priv="$(get_install_metadata "private_subnet_ids")"
    byo_pub="$(get_install_metadata "public_subnet_ids")"
    if [[ -z "${byo_priv}" ]]; then
      mark_phase_blocked "The install state has vpc_id ${byo_vpc} but no private_subnet_ids: cannot rebuild the cluster's Terraform variables."
      return 1
    fi
    priv_json="$(printf '%s' "${byo_priv}" | sed 's/,/", "/g; s/^/["/; s/$/"]/')"
    [[ -z "${byo_pub}" ]] || pub_json="$(printf '%s' "${byo_pub}" | sed 's/,/", "/g; s/^/["/; s/$/"]/')"
    cat > "${EKS_DIR}/terraform.auto.tfvars" <<EOF
# Generated by scripts/uninstall-straiker.sh — safe to delete between runs.
region             = "${AWS_REGION}"
cluster_name       = "${CLUSTER_NAME}"
provision_strategy = "${PROVISION_STRATEGY}"
vpc_id             = "${byo_vpc}"
private_subnet_ids = ${priv_json}
public_subnet_ids  = ${pub_json}
byo_vpc_confirm    = true
EOF
    return 0
  fi
  azs="$(get_install_metadata "availability_zones")"

  if [[ -z "${azs}" ]]; then
    mark_phase_blocked "Could not determine the availability zones this cluster was created with (missing from install state). Pass a values file or re-run install first."
    return 1
  fi

  az_json="$(IFS=','; printf '"%s", ' ${azs})"
  az_json="[${az_json%, }]"

  cat > "${EKS_DIR}/terraform.auto.tfvars" <<EOF
# Generated by scripts/uninstall-straiker.sh — safe to delete between runs.
region             = "${AWS_REGION}"
availability_zones = ${az_json}
cluster_name       = "${CLUSTER_NAME}"
provision_strategy = "${PROVISION_STRATEGY}"
EOF
  return 0
}

resolve_bucket_name() {
  local account_id
  account_id="$(aws sts get-caller-identity --query Account --output text)"
  echo "${TF_PREFIX}-tfstate-${AWS_REGION}-${account_id}"
}

# terraform/aws/edge — cleans up everything install-straiker.sh's edge-infra
# phase created for edgeType=alb: the AWS Load Balancer Controller's IAM
# role (unconditional) and the temporary self-signed cert/bastion (if
# chosen). Piggybacks on --destroy-eks rather than its own flag (already the
# "also tear down cloud infra beyond Helm" boolean; a third flag for this
# one small module isn't warranted). Simpler than phase_eks_cluster_destroy
# — no Karpenter node draining or post-destroy verification needed.
phase_edge_infra_destroy() {
  if [[ "${DESTROY_EKS}" != true ]]; then
    log "Skipping edge infra teardown; pass --destroy-eks to also destroy it. Nothing was touched."
    set_phase_status "${CURRENT_PHASE}" "skipped" "--destroy-eks not set."
    return
  fi
  resolve_destroy_inputs
  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    log "Edge infra (terraform/aws/edge) is AWS-only; nothing to destroy on GKE."
    set_phase_status "${CURRENT_PHASE}" "skipped" "cloud_provider=gke."
    return
  fi

  require_command aws
  require_command tofu
  require_terraform_dir "${EDGE_INFRA_SRC}" || return
  sync_terraform_workdir "${EDGE_INFRA_SRC}" "${EDGE_INFRA_DIR}"

  if [[ -z "${AWS_REGION}" || -z "${CLUSTER_NAME}" || -z "${TF_PREFIX}" ]]; then
    mark_phase_blocked "Missing region/cluster-name/tf-prefix (not in install state and not passed explicitly)."
    return
  fi

  local bucket_name
  bucket_name="$(get_install_metadata "bootstrap_bucket")"
  if [[ -z "${bucket_name}" ]]; then
    bucket_name="$(resolve_bucket_name)"
  fi
  state_bucket_present "${bucket_name}" || return 0
  tf_state_guard "${bucket_name}" || return 0

  write_edge_infra_backend_config "${bucket_name}"
  seed_airgap_unit "${EDGE_INFRA_DIR}"
  tofu -chdir="${EDGE_INFRA_DIR}" init ${INIT_UPGRADE} -input=false -migrate-state -force-copy
  tofu -chdir="${EDGE_INFRA_DIR}" destroy -auto-approve -input=false \
    -var="region=${AWS_REGION}" \
    -var="prefix=${TF_PREFIX}" \
    -var="cluster_name=${CLUSTER_NAME}"
}

# terraform/aws/observability (install phase "observability"): the CloudWatch add-on, log groups, alarms, SNS topic.
# Before eks-cluster-destroy: the add-on is a cluster resource and its destroy needs the cluster.
phase_observability_destroy() {
  if [[ "${DESTROY_EKS}" != true ]]; then
    log "Skipping CloudWatch teardown; pass --destroy-eks to also destroy it. Nothing was touched."
    set_phase_status "${CURRENT_PHASE}" "skipped" "--destroy-eks not set."
    return
  fi
  resolve_destroy_inputs
  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    set_phase_status "${CURRENT_PHASE}" "skipped" "cloud_provider=gke."
    return
  fi
  require_command aws
  require_command tofu
  require_terraform_dir "${OBSERVABILITY_SRC}" || return
  sync_terraform_workdir "${OBSERVABILITY_SRC}" "${OBSERVABILITY_DIR}"
  if [[ -z "${AWS_REGION}" || -z "${CLUSTER_NAME}" ]]; then
    mark_phase_blocked "Missing region/cluster-name (not in install state and not passed explicitly)."
    return
  fi
  local bucket_name
  bucket_name="$(get_install_metadata "bootstrap_bucket")"
  [[ -n "${bucket_name}" ]] || bucket_name="$(resolve_bucket_name)"
  state_bucket_present "${bucket_name}" || return 0
  tf_state_guard "${bucket_name}" || return 0
  write_observability_backend_config "${bucket_name}"
  seed_airgap_unit "${OBSERVABILITY_DIR}"
  tofu -chdir="${OBSERVABILITY_DIR}" init ${INIT_UPGRADE} -input=false -migrate-state -force-copy
  tofu -chdir="${OBSERVABILITY_DIR}" destroy -auto-approve -input=false \
    -var="region=${AWS_REGION}" \
    -var="cluster_name=${CLUSTER_NAME}"
}

write_data_backend_config() {
  local bucket_name=$1
  cat > "${DATA_DIR}/backend.tf" <<EOF
# Generated by scripts/uninstall-straiker.sh — safe to delete between runs.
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

write_artifacts_backend_config() {
  local bucket_name=$1
  cat > "${ARTIFACTS_DIR}/backend.tf" <<EOF
# Generated by scripts/uninstall-straiker.sh — safe to delete between runs.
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

# Names of the resources of one type that a Terraform state holds (read from `tofu state pull`, so only what THIS install
# created is ever touched). $1 = work dir, $2 = resource type (aws_s3_bucket, aws_ecr_repository), $3 = attribute (bucket, name).
state_resource_names() {
  tofu -chdir="$1" state pull 2>/dev/null | python3 -c '
import json, sys
try:
    st = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for r in st.get("resources", []):
    if r.get("type") == sys.argv[1] and r.get("mode") == "managed":
        for i in r.get("instances", []):
            v = (i.get("attributes") or {}).get(sys.argv[2])
            if v:
                print(v)
' "$2" "$3"
}

# Deletes every object, version and delete marker of a bucket (buckets here are versioned, force_destroy is off on purpose).
empty_bucket() {
  local bucket=$1
  aws s3api head-bucket --bucket "${bucket}" >/dev/null 2>&1 || return 0
  log "Emptying bucket '${bucket}' (every version)..."
  python3 - "${bucket}" "${AWS_REGION}" <<'EMPTYPY'
import json, subprocess, sys
bucket, region = sys.argv[1:]
def aws(*a):
    return subprocess.run(["aws", "--region", region, *a], capture_output=True, text=True)
while True:
    r = aws("s3api", "list-object-versions", "--bucket", bucket, "--max-items", "1000", "--output", "json")
    if r.returncode != 0 or not r.stdout.strip():
        break
    d = json.loads(r.stdout)
    objs = [{"Key": o["Key"], "VersionId": o["VersionId"]} for o in (d.get("Versions") or []) + (d.get("DeleteMarkers") or [])]
    if not objs:
        break
    aws("s3api", "delete-objects", "--bucket", bucket, "--delete", json.dumps({"Objects": objs, "Quiet": True}))
EMPTYPY
}

# Removes Terraform-managed service-linked roles from the state so destroy never deletes an ACCOUNT-WIDE role other installs use.
keep_service_linked_roles() {
  local dir=$1 addr
  while IFS= read -r addr; do
    [[ -n "${addr}" ]] || continue
    log "Keeping account-wide service-linked role ${addr} (removed from state, not deleted)."
    tofu -chdir="${dir}" state rm "${addr}" >/dev/null 2>&1 || true
  done < <(tofu -chdir="${dir}" state list 2>/dev/null | grep '^aws_iam_service_linked_role\.' || true)
}

# Secrets Manager keeps a deleted secret for its recovery window and then refuses to create the same name: remove them for good.
purge_scheduled_secrets() {
  local name
  while IFS= read -r name; do
    [[ -n "${name}" ]] || continue
    log "Deleting secret '${name}' without recovery window."
    aws secretsmanager delete-secret --secret-id "${name}" --force-delete-without-recovery --region "${AWS_REGION}" >/dev/null 2>&1 || true
  done < <(aws secretsmanager list-secrets --include-planned-deletion --region "${AWS_REGION}" \
    --query "SecretList[?starts_with(Name, '${CLUSTER_NAME}/')].Name" --output text 2>/dev/null | tr '\t' '\n')
}

phase_data_destroy() {
  if [[ "${DESTROY_EKS}" != true ]]; then
    log "Skipping data-layer teardown; pass --destroy-eks to also destroy it. Nothing was touched."
    set_phase_status "${CURRENT_PHASE}" "skipped" "--destroy-eks not set."
    return
  fi
  resolve_destroy_inputs
  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    set_phase_status "${CURRENT_PHASE}" "skipped" "cloud_provider=gke."
    return
  fi
  require_command aws
  require_command tofu
  require_terraform_dir "${DATA_SRC}" || return
  sync_terraform_workdir "${DATA_SRC}" "${DATA_DIR}"
  if [[ -z "${AWS_REGION}" || -z "${CLUSTER_NAME}" ]]; then
    mark_phase_blocked "Missing region/cluster-name (not in install state and not passed explicitly)."
    return
  fi
  local bucket_name
  bucket_name="$(get_install_metadata "bootstrap_bucket")"
  [[ -n "${bucket_name}" ]] || bucket_name="$(resolve_bucket_name)"
  state_bucket_present "${bucket_name}" || return 0
  tf_state_guard "${bucket_name}" || return 0

  write_data_backend_config "${bucket_name}"
  seed_airgap_unit "${DATA_DIR}"
  tofu -chdir="${DATA_DIR}" init ${INIT_UPGRADE} -input=false -migrate-state -force-copy
  if [[ -z "$(tofu -chdir="${DATA_DIR}" state list 2>/dev/null)" ]]; then
    log "The data layer's state is empty: nothing to destroy."
    purge_scheduled_secrets
    return
  fi

  # The VPC and private subnets are variables with no default; they are only read, never changed, by a destroy.
  local vpc_id subnet_ids
  vpc_id="$(aws eks describe-cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" \
    --query 'cluster.resourcesVpcConfig.vpcId' --output text 2>/dev/null || true)"
  if [[ -z "${vpc_id}" || "${vpc_id}" == "None" ]]; then
    mark_phase_blocked "Cluster '${CLUSTER_NAME}' is not found, so the VPC for the data layer cannot be resolved. The data layer must be destroyed while the cluster still exists."
    return
  fi
  # The subnets the installer recorded for the data tier; older installs: the tagged private subnets, as they were installed.
  subnet_ids="$(get_install_metadata "data_subnet_ids")"
  if [[ -z "${subnet_ids}" ]]; then
    subnet_ids="$(aws ec2 describe-subnets --region "${AWS_REGION}" --filters "Name=vpc-id,Values=${vpc_id}" \
      "Name=tag:kubernetes.io/role/internal-elb,Values=1" --query 'Subnets[].SubnetId' --output json)"
  fi

  keep_service_linked_roles "${DATA_DIR}"

  local b
  while IFS= read -r b; do [[ -n "${b}" ]] && empty_bucket "${b}"; done < <(state_resource_names "${DATA_DIR}" aws_s3_bucket bucket)

  # A leftover final snapshot of a previous destroy would make Aurora's own final snapshot fail with "already exists".
  local snap
  for snap in $(aws rds describe-db-cluster-snapshots --region "${AWS_REGION}" --snapshot-type manual \
      --query "DBClusterSnapshots[?starts_with(DBClusterSnapshotIdentifier, '${CLUSTER_NAME}-') && ends_with(DBClusterSnapshotIdentifier, '-final')].DBClusterSnapshotIdentifier" --output text 2>/dev/null); do
    log "Deleting the earlier final snapshot '${snap}'."
    aws rds delete-db-cluster-snapshot --db-cluster-snapshot-identifier "${snap}" --region "${AWS_REGION}" >/dev/null 2>&1 || true
  done

  # Deletion protection (set by --provision-strategy ha/max) must be lifted for a deliberate teardown.
  local cl
  for cl in $(aws rds describe-db-clusters --region "${AWS_REGION}" \
      --query "DBClusters[?starts_with(DBClusterIdentifier, '${CLUSTER_NAME}-') && DeletionProtection].DBClusterIdentifier" --output text 2>/dev/null); do
    log "Lifting deletion protection on Aurora cluster '${cl}'."
    aws rds modify-db-cluster --db-cluster-identifier "${cl}" --no-deletion-protection --apply-immediately --region "${AWS_REGION}" >/dev/null 2>&1 || true
  done
  # The change leaves the cluster briefly not "available", and the destroy then fails ("can't create a snapshot because the cluster
  # isn't in the available state"): wait for it.
  for cl in $(aws rds describe-db-clusters --region "${AWS_REGION}" \
      --query "DBClusters[?starts_with(DBClusterIdentifier, '${CLUSTER_NAME}-')].DBClusterIdentifier" --output text 2>/dev/null); do
    aws rds wait db-cluster-available --db-cluster-identifier "${cl}" --region "${AWS_REGION}" >/dev/null 2>&1 || true
  done
  # DynamoDB tables and the Cognito user pool carry deletion protection under ha/max too.
  local ddb pool
  while IFS= read -r ddb; do
    [[ -n "${ddb}" ]] || continue
    log "Lifting deletion protection on DynamoDB table '${ddb}'."
    aws dynamodb update-table --table-name "${ddb}" --no-deletion-protection-enabled --region "${AWS_REGION}" >/dev/null 2>&1 || true
  done < <(state_resource_names "${DATA_DIR}" aws_dynamodb_table name)
  while IFS= read -r pool; do
    [[ -n "${pool}" ]] || continue
    log "Lifting deletion protection on Cognito user pool '${pool}'."
    # update-user-pool replaces every setting that is not passed: pass the auto-verified attributes back, or AWS refuses
    # ("AttributesRequireVerificationBeforeUpdate must exist in AutoVerifiedAttributes").
    local av
    av="$(aws cognito-idp describe-user-pool --user-pool-id "${pool}" --region "${AWS_REGION}" --query 'UserPool.AutoVerifiedAttributes' --output text 2>/dev/null || true)"
    [[ "${av}" != "None" ]] || av=""
    # shellcheck disable=SC2086
    aws cognito-idp update-user-pool --user-pool-id "${pool}" --deletion-protection INACTIVE ${av:+--auto-verified-attributes ${av}} --region "${AWS_REGION}" >/dev/null 2>&1 \
      || log "WARNING: could not lift deletion protection on Cognito user pool '${pool}'; the destroy may stop on it (aws cognito-idp update-user-pool --user-pool-id ${pool} --deletion-protection INACTIVE --auto-verified-attributes email)."
  done < <(state_resource_names "${DATA_DIR}" aws_cognito_user_pool id)

  tofu -chdir="${DATA_DIR}" destroy -auto-approve -input=false \
    -var="region=${AWS_REGION}" \
    -var="vpc_id=${vpc_id}" \
    -var="private_subnet_ids=${subnet_ids}" \
    -var="provision_strategy=${PROVISION_STRATEGY}" \
    -var="cluster_name=${CLUSTER_NAME}" || { mark_phase_blocked "Destroying the data layer failed (see the Terraform error above). Fix it and re-run: the phase resumes from what is left."; return; }

  # The destroy leaves the Aurora final snapshot and the secrets (in their recovery window) behind.
  for snap in $(aws rds describe-db-cluster-snapshots --region "${AWS_REGION}" --snapshot-type manual \
      --query "DBClusterSnapshots[?starts_with(DBClusterSnapshotIdentifier, '${CLUSTER_NAME}-') && ends_with(DBClusterSnapshotIdentifier, '-final')].DBClusterSnapshotIdentifier" --output text 2>/dev/null); do
    log "Deleting the Aurora final snapshot '${snap}' (a clean slate keeps no data)."
    aws rds delete-db-cluster-snapshot --db-cluster-snapshot-identifier "${snap}" --region "${AWS_REGION}" >/dev/null 2>&1 || true
  done
  purge_scheduled_secrets
}

phase_artifacts_destroy() {
  if [[ "${DESTROY_EKS}" != true ]]; then
    log "Skipping artifacts teardown; pass --destroy-eks to also destroy it. Nothing was touched."
    set_phase_status "${CURRENT_PHASE}" "skipped" "--destroy-eks not set."
    return
  fi
  resolve_destroy_inputs
  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    set_phase_status "${CURRENT_PHASE}" "skipped" "cloud_provider=gke."
    return
  fi
  require_command aws
  require_command tofu
  require_terraform_dir "${ARTIFACTS_SRC}" || return
  sync_terraform_workdir "${ARTIFACTS_SRC}" "${ARTIFACTS_DIR}"
  if [[ -z "${AWS_REGION}" || -z "${CLUSTER_NAME}" || -z "${TF_PREFIX}" ]]; then
    mark_phase_blocked "Missing region/cluster-name/tf-prefix (not in install state and not passed explicitly)."
    return
  fi
  local bucket_name
  bucket_name="$(get_install_metadata "bootstrap_bucket")"
  [[ -n "${bucket_name}" ]] || bucket_name="$(resolve_bucket_name)"
  state_bucket_present "${bucket_name}" || return 0
  tf_state_guard "${bucket_name}" || return 0
  write_artifacts_backend_config "${bucket_name}"
  seed_airgap_unit "${ARTIFACTS_DIR}"
  tofu -chdir="${ARTIFACTS_DIR}" init ${INIT_UPGRADE} -input=false -migrate-state -force-copy
  if [[ -z "$(tofu -chdir="${ARTIFACTS_DIR}" state list 2>/dev/null)" ]]; then
    log "The artifacts state is empty: nothing to destroy."
    return
  fi

  local b repo ids
  while IFS= read -r b; do [[ -n "${b}" ]] && empty_bucket "${b}"; done < <(state_resource_names "${ARTIFACTS_DIR}" aws_s3_bucket bucket)
  while IFS= read -r repo; do
    [[ -n "${repo}" ]] || continue
    log "Deleting the images of ECR repository '${repo}'..."
    while :; do
      ids="$(aws ecr list-images --repository-name "${repo}" --region "${AWS_REGION}" --max-items 100 \
        --query 'imageIds[*]' --output json 2>/dev/null || echo '[]')"
      [[ "${ids}" == "[]" || -z "${ids}" ]] && break
      aws ecr batch-delete-image --repository-name "${repo}" --region "${AWS_REGION}" --image-ids "${ids}" >/dev/null 2>&1 || break
    done
  done < <(state_resource_names "${ARTIFACTS_DIR}" aws_ecr_repository name)

  tofu -chdir="${ARTIFACTS_DIR}" destroy -auto-approve -input=false \
    -var="region=${AWS_REGION}" \
    -var="cluster_name=${CLUSTER_NAME}" \
    -var="prefix=${TF_PREFIX}" || { mark_phase_blocked "Destroying the artifacts (ECR mirror, models bucket) failed (see the error above). Fix it and re-run."; return; }
}

phase_eks_cluster_destroy() {
  if [[ "${DESTROY_EKS}" != true ]]; then
    log "Skipping cluster teardown; pass --destroy-eks to also destroy the cluster this installer provisioned. The cluster is untouched."
    set_phase_status "${CURRENT_PHASE}" "skipped" "--destroy-eks not set."
    return
  fi
  if [[ "$(get_install_metadata "install_eks")" != "true" ]]; then
    mark_phase_blocked "Install state does not show this installer provisioned the cluster; refusing to destroy. Pass --aws-region/--cluster-name/--tf-prefix explicitly if you're certain, or use ${NUKE_EKS_PATH} (resolves the cluster itself, doesn't need install state; AWS only)."
    return
  fi

  resolve_destroy_inputs
  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    phase_eks_cluster_destroy_gke
    return
  fi

  require_command aws
  require_command tofu
  require_terraform_dir "${EKS_SRC}" || return
  sync_terraform_workdir "${EKS_SRC}" "${EKS_DIR}"

  if [[ -z "${AWS_REGION}" || -z "${CLUSTER_NAME}" || -z "${TF_PREFIX}" ]]; then
    mark_phase_blocked "Missing region/cluster-name/tf-prefix (not in install state and not passed explicitly). Use ${NUKE_EKS_PATH} instead if you don't have these on hand."
    return
  fi

  local bucket_name
  bucket_name="$(get_install_metadata "bootstrap_bucket")"
  if [[ -z "${bucket_name}" ]]; then
    bucket_name="$(resolve_bucket_name)"
  fi
  state_bucket_present "${bucket_name}" || return 0
  tf_state_guard "${bucket_name}" || return 0

  write_eks_backend_config "${bucket_name}"
  write_eks_tfvars || return

  confirm_destruction "${CLUSTER_NAME}" || return

  terminate_karpenter_nodes
  wait_for_cluster_load_balancers_gone
  cleanup_dns_and_certificates
  seed_airgap_unit "${EKS_DIR}"
  tofu -chdir="${EKS_DIR}" init ${INIT_UPGRADE} -input=false -migrate-state -force-copy
  tofu -chdir="${EKS_DIR}" destroy -auto-approve -input=false
  verify_cluster_gone
  cleanup_kubeconfig
}

resolve_bucket_name_gcp() {
  echo "${TF_PREFIX}-tfstate-${GCP_REGION}-${GCP_PROJECT_OPT}"
}

phase_eks_cluster_destroy_gke() {
  require_command gcloud
  require_command tofu
  require_terraform_dir "${GKE_SRC}" || return
  sync_terraform_workdir "${GKE_SRC}" "${GKE_DIR}"

  if [[ -z "${GCP_REGION}" || -z "${GCP_PROJECT_OPT}" || -z "${CLUSTER_NAME}" || -z "${TF_PREFIX}" ]]; then
    mark_phase_blocked "Missing gcp-region/gcp-project/cluster-name/tf-prefix (not in install state and not passed explicitly)."
    return
  fi

  local bucket_name
  bucket_name="$(get_install_metadata "bootstrap_bucket")"
  if [[ -z "${bucket_name}" ]]; then
    bucket_name="$(resolve_bucket_name_gcp)"
  fi
  if ! gcloud storage buckets describe "gs://${bucket_name}" >/dev/null 2>&1; then
    log "State bucket '${bucket_name}' not found; nothing to destroy."
    return
  fi

  write_gke_backend_config "${bucket_name}" "${GKE_DIR}" "gke"

  confirm_destruction "${CLUSTER_NAME}" || return

  terminate_karpenter_nodes_gke
  seed_airgap_unit "${GKE_DIR}"
  tofu -chdir="${GKE_DIR}" init ${INIT_UPGRADE} -input=false -migrate-state -force-copy
  tofu -chdir="${GKE_DIR}" destroy -auto-approve -input=false \
    -var="region=${GCP_REGION}" -var="project_id=${GCP_PROJECT_OPT}" -var="cluster_name=${CLUSTER_NAME}"
  verify_cluster_gone_gke
  cleanup_kubeconfig_gke
}

# Karpenter provisions EC2 nodes directly via the AWS API — they are never in
# Terraform state, so `tofu destroy` on the VPC/EKS module can hang or fail on
# leftover ENIs/security-group attachments unless these are torn down first.
terminate_karpenter_nodes() {
  if ! kubectl cluster-info >/dev/null 2>&1; then
    log "kubectl not reachable — skipping Karpenter NodePool cleanup (tofu destroy may hang on orphaned nodes)."
    return
  fi

  log "Deleting Karpenter NodePools/EC2NodeClasses..."
  kubectl delete nodepools --all --wait=false >/dev/null 2>&1 || true
  kubectl delete ec2nodeclasses --all --wait=false >/dev/null 2>&1 || true

  local instance_ids count
  instance_ids="$(aws ec2 describe-instances \
    --region "${AWS_REGION}" \
    --filters "Name=tag:kubernetes.io/cluster/${CLUSTER_NAME},Values=owned,shared" \
              "Name=instance-state-name,Values=running,pending,stopping,stopped" \
    --query 'Reservations[].Instances[].InstanceId' \
    --output text 2>/dev/null || echo "")"

  if [[ -z "${instance_ids}" || "${instance_ids}" == "None" ]]; then
    log "No Karpenter-provisioned EC2 instances found for cluster '${CLUSTER_NAME}'."
    return
  fi

  count="$(echo "${instance_ids}" | wc -w | tr -d ' ')"
  log "Terminating ${count} Karpenter-provisioned instance(s)..."
  # shellcheck disable=SC2086
  aws ec2 terminate-instances --region "${AWS_REGION}" --instance-ids ${instance_ids} >/dev/null
  log "Waiting for termination (up to 10 min)..."
  # shellcheck disable=SC2086
  aws ec2 wait instance-terminated --region "${AWS_REGION}" --instance-ids ${instance_ids}
  # Karpenter cannot finish deleting a node claim or node class once its pool is gone: clear what its finalizers held.
  local o
  for o in $(kubectl get nodeclaims -o name 2>/dev/null); do
    kubectl patch "${o}" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  done
  for o in $(kubectl get ec2nodeclasses -o name 2>/dev/null); do
    kubectl patch "${o}" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  done
  kubectl delete nodes -l karpenter.sh/nodepool --wait=false >/dev/null 2>&1 || true
}

# What the installer and ExternalDNS create outside Terraform: the gateway's ACM certificate (requested with the CLI, tagged
# straiker:cluster) and the Route53 records under the install's domain (ExternalDNS's A/AAAA/CNAME and ownership TXT records, the
# certificates' validation CNAMEs). Only the records under the install's own domain are touched; NS/SOA stay. Runs after the load
# balancers are gone, so no certificate is still in use.
cleanup_dns_and_certificates() {
  local arn domain zone
  for arn in $(aws resourcegroupstaggingapi get-resources --region "${AWS_REGION}" --resource-type-filters acm:certificate \
      --tag-filters "Key=straiker:cluster,Values=${CLUSTER_NAME}" --query 'ResourceTagMappingList[].ResourceARN' --output text 2>/dev/null); do
    log "Deleting ACM certificate ${arn##*/}."
    aws acm delete-certificate --certificate-arn "${arn}" --region "${AWS_REGION}" >/dev/null 2>&1 \
      || log "WARNING: could not delete certificate ${arn} (still in use?); delete it in the ACM console."
  done
  domain="$(get_install_metadata "custom_domain")"
  [[ -n "${domain}" ]] || return 0
  # --dns-mode private: records were written only into this install's own private zone (ExternalDNS, zone mode create/existing).
  # Never a public zone, never another zone of the same name; with a zone the installer does not manage (external) nothing at all.
  if [[ "$(get_install_metadata "dns_mode")" == "private" ]]; then
    case "$(get_install_metadata "private_zone_mode")" in
      create | existing) zone="$(get_install_metadata "private_zone_id")" ;;
      *) zone="" ;;
    esac
    if [[ -z "${zone}" ]]; then
      log "Private DNS records: the zone is not managed by this install (or not recorded); leaving it as it is. Remove straiker., straiker-ascend. and api.${domain} there if you added them."
      return 0
    fi
  else
    zone="$(get_install_metadata "ses_zone_id")"
  fi
  if [[ -z "${zone}" ]]; then
    zone="$(aws route53 list-hosted-zones-by-name --dns-name "${domain}" --query "HostedZones[?Name=='${domain}.' && !Config.PrivateZone].Id | [0]" --output text 2>/dev/null || true)"
    [[ "${zone}" == "None" ]] && zone=""
  fi
  [[ -n "${zone}" ]] || return 0
  zone="${zone##*/}"
  log "Deleting the install's own Route53 records (edge and gateway hosts, their ownership and validation records) under ${domain} in zone ${zone}."
  python3 - "${zone}" "${domain}" <<'DNSPY'
import json, subprocess, sys
zone, domain = sys.argv[1:]
suffix = "." + domain + "."
def aws(*a, stdin=None):
    return subprocess.run(["aws", *a], capture_output=True, text=True, input=stdin)
records, token = [], None
while True:
    args = ["route53", "list-resource-record-sets", "--hosted-zone-id", zone, "--output", "json"]
    if token:
        args += ["--start-record-name", token[0], "--start-record-type", token[1]]
    r = aws(*args)
    if r.returncode != 0:
        sys.exit(0)
    d = json.loads(r.stdout)
    records += d.get("ResourceRecordSets", [])
    if not d.get("IsTruncated"):
        break
    token = (d["NextRecordName"], d["NextRecordType"])
# Only the install's own hostnames (never the rest of a shared zone): the edge hosts, the gateway host, their ExternalDNS
# ownership TXT records (a-/aaaa-/cname- prefix) and their certificate validation CNAMEs (_hash. prefix).
HOSTS = {"straiker", "straiker-defend", "straiker-ascend", "api"}
def owned(name):
    if not name.endswith(suffix):
        return False
    host = name[: -len(suffix)]
    if host.startswith("_") and "." in host:
        host = host.split(".", 1)[1]
    for pre in ("a-", "aaaa-", "cname-"):
        if host.startswith(pre):
            host = host[len(pre):]
    return host in HOSTS
mine = [x for x in records if x["Type"] not in ("NS", "SOA") and owned(x["Name"])]
for i in range(0, len(mine), 100):
    batch = {"Changes": [{"Action": "DELETE", "ResourceRecordSet": x} for x in mine[i:i + 100]]}
    aws("route53", "change-resource-record-sets", "--hosted-zone-id", zone, "--change-batch", json.dumps(batch))
print("deleted %d record(s)" % len(mine))
DNSPY
}

# Load balancers the AWS Load Balancer Controller created for the cluster's Ingresses hold ENIs in the VPC: the VPC cannot be
# deleted until they are gone. The Ingresses were removed with the edge release; wait for the controller, then delete leftovers.
wait_for_cluster_load_balancers_gone() {
  local arns n=0
  while (( n < 20 )); do
    arns="$(aws resourcegroupstaggingapi get-resources --region "${AWS_REGION}" --resource-type-filters elasticloadbalancing:loadbalancer \
      --tag-filters "Key=elbv2.k8s.aws/cluster,Values=${CLUSTER_NAME}" --query 'ResourceTagMappingList[].ResourceARN' --output text 2>/dev/null || true)"
    [[ -z "${arns}" || "${arns}" == "None" ]] && return 0
    n=$((n + 1))
    if (( n == 6 )); then
      local a
      for a in ${arns}; do
        log "Deleting load balancer ${a##*/} the controller did not remove."
        aws elbv2 delete-load-balancer --load-balancer-arn "${a}" --region "${AWS_REGION}" >/dev/null 2>&1 || true
      done
    fi
    log "Waiting for the cluster's load balancers to be deleted..."
    sleep 15
  done
  log "WARNING: load balancers of cluster '${CLUSTER_NAME}' still exist; the VPC destroy may fail until they are gone."
}

# tofu destroy can report success with 0 resources destroyed if state was ever
# out of sync — always verify the cluster is actually gone, and fall back to
# the AWS API directly (node groups block cluster deletion until removed).
verify_cluster_gone() {
  if ! aws eks describe-cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" >/dev/null 2>&1; then
    return
  fi

  log "Cluster still exists after tofu destroy — falling back to the AWS API."
  local node_groups ng
  node_groups="$(aws eks list-nodegroups --cluster-name "${CLUSTER_NAME}" --region "${AWS_REGION}" \
    --query 'nodegroups[]' --output text 2>/dev/null || echo "")"
  if [[ -n "${node_groups}" && "${node_groups}" != "None" ]]; then
    for ng in ${node_groups}; do
      log "Deleting node group '${ng}'..."
      aws eks delete-nodegroup --cluster-name "${CLUSTER_NAME}" --nodegroup-name "${ng}" \
        --region "${AWS_REGION}" >/dev/null 2>&1 || true
    done
    for ng in ${node_groups}; do
      aws eks wait nodegroup-deleted --cluster-name "${CLUSTER_NAME}" --nodegroup-name "${ng}" \
        --region "${AWS_REGION}" 2>/dev/null || true
    done
  fi

  log "Deleting EKS cluster '${CLUSTER_NAME}' via the AWS API..."
  aws eks delete-cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" || true
  aws eks wait cluster-deleted --name "${CLUSTER_NAME}" --region "${AWS_REGION}" 2>/dev/null || true

  if aws eks describe-cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" >/dev/null 2>&1; then
    log "WARNING: cluster '${CLUSTER_NAME}' still exists — likely a stuck VPC dependency (NAT gateway, load balancer). Run ${NUKE_EKS_PATH} to clean up the remainder."
  fi
}

cleanup_kubeconfig() {
  local account ctx
  account="$(aws sts get-caller-identity --query Account --output text 2>/dev/null || echo "")"
  [[ -n "${account}" ]] || return
  ctx="arn:aws:eks:${AWS_REGION}:${account}:cluster/${CLUSTER_NAME}"
  kubectl config delete-context "${ctx}" >/dev/null 2>&1 || true
  kubectl config delete-cluster "${ctx}" >/dev/null 2>&1 || true
  kubectl config unset "users.${ctx}" >/dev/null 2>&1 || true
}

# Karpenter (cloudpilot-ai/karpenter-provider-gcp) provisions GCE instances
# directly via the Compute API — never in Terraform state — and stamps each
# one with the "goog-k8s-cluster-name" label (verified 2026-08 against
# pkg/utils/utils.go and pkg/providers/instance/instance.go in that repo;
# this is the same label its own GC controller and syncInstances filter use
# to recognize instances as belonging to this cluster). Mirrors
# terminate_karpenter_nodes' AWS tag-filter approach.
terminate_karpenter_nodes_gke() {
  if ! kubectl cluster-info >/dev/null 2>&1; then
    log "kubectl not reachable — skipping Karpenter NodePool cleanup (tofu destroy may hang on orphaned nodes)."
    return
  fi

  log "Deleting Karpenter NodePools/GCENodeClasses..."
  kubectl delete nodepools --all --wait=false >/dev/null 2>&1 || true
  kubectl delete gcenodeclasses --all --wait=false >/dev/null 2>&1 || true

  local instances line name zone
  instances="$(gcloud compute instances list \
    --project "${GCP_PROJECT_OPT}" \
    --filter="labels.goog-k8s-cluster-name=${CLUSTER_NAME}" \
    --format="csv[no-heading](name,zone)" 2>/dev/null || echo "")"

  if [[ -z "${instances}" ]]; then
    log "No Karpenter-provisioned instances found for cluster '${CLUSTER_NAME}'."
    return
  fi

  local count
  count="$(echo "${instances}" | wc -l | tr -d ' ')"
  log "Deleting ${count} Karpenter-provisioned instance(s)..."
  while IFS=',' read -r name zone; do
    [[ -n "${name}" ]] || continue
    gcloud compute instances delete "${name}" --zone "${zone}" --project "${GCP_PROJECT_OPT}" \
      --quiet --async >/dev/null 2>&1 || true
  done <<< "${instances}"

  log "Waiting for deletion..."
  while IFS=',' read -r name zone; do
    [[ -n "${name}" ]] || continue
    gcloud compute instances describe "${name}" --zone "${zone}" --project "${GCP_PROJECT_OPT}" \
      >/dev/null 2>&1 && { sleep 5; } || true
  done <<< "${instances}"
}

# tofu destroy can report success with 0 resources destroyed if state was
# ever out of sync — always verify the cluster is actually gone, and fall
# back to the GCP API directly. Mirrors verify_cluster_gone's AWS fallback
# (GKE clusters don't have the node-group-blocks-deletion issue EKS does,
# so there's no equivalent node-pool-first step needed here).
verify_cluster_gone_gke() {
  if ! gcloud container clusters describe "${CLUSTER_NAME}" --region "${GCP_REGION}" \
    --project "${GCP_PROJECT_OPT}" >/dev/null 2>&1; then
    return
  fi

  log "Cluster still exists after tofu destroy — deleting it directly via the GCP API..."
  gcloud container clusters delete "${CLUSTER_NAME}" --region "${GCP_REGION}" \
    --project "${GCP_PROJECT_OPT}" --quiet || true

  if gcloud container clusters describe "${CLUSTER_NAME}" --region "${GCP_REGION}" \
    --project "${GCP_PROJECT_OPT}" >/dev/null 2>&1; then
    log "WARNING: cluster '${CLUSTER_NAME}' still exists — likely a stuck network dependency (Cloud NAT, firewall rule, load balancer). Check the GCP Console/gcloud for leftover resources in project '${GCP_PROJECT_OPT}'."
  fi
}

# `gcloud container clusters get-credentials` names the kubeconfig
# context/cluster/user entries "gke_<project>_<location>_<cluster-name>" —
# a stable, documented gcloud convention (not chart/version-specific, unlike
# the Karpenter details above, so not separately verified via source).
cleanup_kubeconfig_gke() {
  local ctx="gke_${GCP_PROJECT_OPT}_${GCP_REGION}_${CLUSTER_NAME}"
  kubectl config delete-context "${ctx}" >/dev/null 2>&1 || true
  kubectl config delete-cluster "${ctx}" >/dev/null 2>&1 || true
  kubectl config unset "users.${ctx}" >/dev/null 2>&1 || true
}

phase_eks_tfbe_destroy() {
  if [[ "${DESTROY_EKS}" != true ]]; then
    log "Skipping Terraform state bucket teardown; pass --destroy-eks to also destroy it."
    set_phase_status "${CURRENT_PHASE}" "skipped" "--destroy-eks not set."
    return
  fi
  if [[ "$(get_install_metadata "install_eks")" != "true" ]]; then
    mark_phase_blocked "Install state does not show this installer provisioned the cluster; refusing to destroy. ${NUKE_EKS_PATH} doesn't need install state if you want to tear it down anyway (AWS only)."
    return
  fi

  resolve_destroy_inputs
  if [[ "${CLOUD_PROVIDER}" == "gke" ]]; then
    phase_eks_tfbe_destroy_gke
    return
  fi

  # Deliberately never auto-destroyed (confirmed live: it just fails anyway
  # -- BucketNotEmpty. Both this module's aws_s3_bucket.tfstate and its GCS
  # equivalent set force_destroy=false and enable versioning on purpose, so
  # `tofu destroy` can never actually empty a bucket that's ever taken a
  # real write, which by this point it always has). It's also the backend
  # holding the state for the destroy that just ran — tearing down your own
  # backend automatically, right after using it, isn't something to do
  # without a deliberate separate decision either way.
  local bucket_name
  bucket_name="$(get_install_metadata "bootstrap_bucket")"
  [[ -n "${bucket_name}" ]] || bucket_name="$(resolve_bucket_name)"
  log "Leaving Terraform state bucket '${bucket_name}' in place — never auto-destroyed (it holds versioned history, including this destroy's own state; force_destroy=false is deliberate)."
  log "To remove it yourself: purge every version first, then delete the bucket --"
  log "  aws s3api delete-objects --bucket ${bucket_name} --delete \"\$(aws s3api list-object-versions --bucket ${bucket_name} --output json --query '{Objects: Versions[].{Key:Key,VersionId:VersionId}}')\""
  log "  aws s3api delete-objects --bucket ${bucket_name} --delete \"\$(aws s3api list-object-versions --bucket ${bucket_name} --output json --query '{Objects: DeleteMarkers[].{Key:Key,VersionId:VersionId}}')\""
  log "  aws s3api delete-bucket --bucket ${bucket_name}"
  if [[ "${PURGE_STATE_BUCKET}" == true ]]; then
    log "--purge-state-bucket: deleting every version in '${bucket_name}' and the bucket itself."
    empty_bucket "${bucket_name}"
    if aws s3api delete-bucket --bucket "${bucket_name}" --region "${AWS_REGION}" >/dev/null 2>&1; then
      log "State bucket '${bucket_name}' deleted."
      return
    fi
    log "WARNING: could not delete the state bucket '${bucket_name}'; remove it yourself."
  fi
  set_phase_status "${CURRENT_PHASE}" "skipped" "State bucket left in place by design; see log above for manual removal."
}

phase_eks_tfbe_destroy_gke() {
  local bucket_name
  bucket_name="$(get_install_metadata "bootstrap_bucket")"
  [[ -n "${bucket_name}" ]] || bucket_name="$(resolve_bucket_name_gcp)"
  log "Leaving Terraform state bucket '${bucket_name}' in place — never auto-destroyed (it holds versioned history, including this destroy's own state; force_destroy=false is deliberate)."
  log "To remove it yourself (this bucket has object versioning on, so a plain 'rm --recursive' will leave old generations behind and fail the same way):"
  log "  gcloud storage rm --recursive --all-versions gs://${bucket_name}"
  set_phase_status "${CURRENT_PHASE}" "skipped" "State bucket left in place by design; see log above for manual removal."
}

run_phase() {
  local phase=$1
  local status
  status="$(get_phase_status "${phase}")"

  local always_rerun=false p
  for p in "${ALWAYS_RERUN_PHASES[@]}"; do
    [[ "${phase}" == "${p}" ]] && always_rerun=true
  done

  if [[ "${always_rerun}" != true && "${FORCE_RERUN}" != true && "${status}" == "done" ]]; then
    log "Skipping '${phase}' (already done). Use --rerun-phase to force."
    return
  fi

  CURRENT_PHASE="${phase}"

  # A long teardown can outlive an SSO session: check before each AWS phase, and on a terminal wait for a re-login instead of failing mid-destroy.
  if [[ "${CLOUD_PROVIDER}" != "gke" && "${phase}" != "preflight" ]] && command -v aws >/dev/null 2>&1; then
    while ! aws sts get-caller-identity >/dev/null 2>&1; do
      if [[ -t 0 ]]; then
        log "AWS credentials expired before '${phase}' (profile '${AWS_PROFILE:-<default>}'). Run: aws sso login --profile ${AWS_PROFILE:-<name>}"
        read -r -p "Press Enter once logged in (Ctrl-C to stop; re-run resumes here): " _ || break
      else
        mark_phase_blocked "AWS credentials expired before '${phase}'. Log in (aws sso login --profile ${AWS_PROFILE:-<name>}) and re-run; it resumes here."
        return
      fi
    done
  fi

  set_phase_status "${phase}" "in_progress"
  log "Phase '${phase}'..."

  case "${phase}" in
    preflight) phase_preflight ;;
    helm-uninstall) phase_helm_uninstall ;;
    namespace-cleanup) phase_namespace_cleanup ;;
    observability-destroy) phase_observability_destroy ;;
    edge-infra-destroy) phase_edge_infra_destroy ;;
    data-destroy) phase_data_destroy ;;
    artifacts-destroy) phase_artifacts_destroy ;;
    eks-cluster-destroy) phase_eks_cluster_destroy ;;
    eks-tfbe-destroy) phase_eks_tfbe_destroy ;;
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

# Names of clusters this script must never touch: scripts/protected-clusters.txt (Straiker-internal, not in the customer bundle),
# ~/.straiker/protected-clusters and the comma-separated env STRAIKER_PROTECTED_CLUSTERS. There is no override flag.
cluster_is_protected() {
  local name=$1 f line script_dir
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  [[ -z "${name}" ]] && return 1
  for f in "${script_dir}/protected-clusters.txt" "${HOME}/.straiker/protected-clusters"; do
    [[ -f "${f}" ]] || continue
    while IFS= read -r line; do
      line="${line%%#*}"; line="${line//[[:space:]]/}"
      [[ -n "${line}" && "${line}" == "${name}" ]] && return 0
    done < "${f}"
  done
  [[ ",${STRAIKER_PROTECTED_CLUSTERS:-}," == *",${name},"* ]]
}

# Runs before any phase. Refuses (never just warns) when the target is a protected cluster, or when kubectl's current context is not
# the cluster this install state belongs to: helm-uninstall acts on whatever kubectl points at, so a leftover KUBECONFIG or context
# from another cluster (dl-test, a production cluster) would otherwise be uninstalled by mistake.
guard_target_cluster() {
  resolve_destroy_inputs
  if cluster_is_protected "${CLUSTER_NAME}"; then
    echo "REFUSED: '${CLUSTER_NAME}' is on the protected-clusters list (production, stage or dev). This script never acts on it." >&2
    exit 2
  fi
  [[ "${CLOUD_PROVIDER}" == "gke" ]] && return 0
  local server host expected exp_host
  server="$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)"
  [[ -z "${server}" ]] && return 0   # no kubectl context at all: nothing for the Helm steps to reach
  host="${server#*://}"; host="${host%%[:/]*}"
  command -v aws >/dev/null 2>&1 || { echo "REFUSED: aws CLI is needed to confirm kubectl points at '${CLUSTER_NAME}'." >&2; exit 2; }
  expected="$(aws eks describe-cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" --query 'cluster.endpoint' --output text 2>/dev/null || true)"
  exp_host=""
  if [[ -n "${expected}" && "${expected}" != "None" ]]; then exp_host="${expected#*://}"; exp_host="${exp_host%%[:/]*}"; fi
  if [[ "${host}" != "${exp_host}" ]]; then
    echo "REFUSED: kubectl points at ${server} (context '$(kubectl config current-context 2>/dev/null)', KUBECONFIG='${KUBECONFIG:-<default>}'), which is not cluster '${CLUSTER_NAME}' of this install (${expected:-not found in ${AWS_REGION}/profile '${AWS_PROFILE:-<default>}'})." >&2
    echo "Point kubectl at the right cluster, or remove the stale one, then re-run:" >&2
    echo "  unset KUBECONFIG; aws eks update-kubeconfig --name ${CLUSTER_NAME} --region ${AWS_REGION} ${AWS_PROFILE:+--profile ${AWS_PROFILE}}" >&2
    exit 2
  fi
}

main() {
  trap 'on_error $LINENO' ERR
  trap on_interrupt HUP INT TERM
  parse_args "$@"
  ensure_state_file

  if [[ "${PLAN_ONLY}" == true ]]; then
    show_plan
    exit 0
  fi

  if [[ "${STATUS_ONLY}" == true ]]; then
    show_state
    exit 0
  fi

  build_phase_list
  guard_target_cluster

  set_uninstall_status "in_progress" "Uninstaller started."
  update_state "${STATE_SECTION}" "" "in_progress" "namespace=${NAMESPACE}, release=${RELEASE_NAME:-<all>}"

  local phase
  for phase in "${RUN_PHASES[@]}"; do
    run_phase "${phase}"
    if [[ "${UNINSTALL_BLOCKED}" == true ]]; then
      log "Uninstaller paused: ${BLOCK_MESSAGE}"
      log "Fix prerequisites and rerun the uninstaller."
      exit 0
    fi
  done

  set_uninstall_status "done" "Uninstaller completed."
  log "Uninstall completed successfully."
  if [[ "${DESTROY_EKS}" != true ]]; then
    log "Note: --destroy-eks was not set — the EKS cluster and its cloud infrastructure were NOT touched, only the Helm release."
  fi
  log "State file: ${STATE_FILE}"
}

main "$@"
