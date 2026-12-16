#!/usr/bin/env bash
# One command for the whole AWS "data layer" install: EKS + Karpenter, ECR + image/model sync, Aurora, MSK,
# ElastiCache, EFS, ClickHouse (2 replicas + Keeper), the platform services, Ascend and Defend, and the edge: an
# internet-facing ALB (ACM certificate, AWS WAF) for the console and the api-gateway.
#
#   scripts/install-data-layer.sh --cluster-name dl-test --region us-east-2 \
#       --customer-name acme --profile my-aws-profile --domain acme.example.com --route53 \
#       [--customer-key-file ./key.txt]
#
# It runs scripts/install-straiker.sh (all phases, in order) and re-runs it while a phase is only waiting on
# something running in the cluster (image/model sync Jobs, node launches). It stops, printing the installer's own
# message, when a phase is blocked on something a person has to fix. Phase state lives in ~/.straiker/install.json,
# so re-running this command (or Ctrl-C and re-running) resumes where it stopped; finished phases are skipped.
#
# Interactive on the first run only: the Straiker customer key (unless --customer-key-file is given) and, in
# bedrock mode, the Bedrock region/inference profile. Both are stored in the install state afterwards.
set -euo pipefail
export PATH="${HOME}/.straiker/bin:${HOME}/.local/bin:${PATH}"
export AWS_PAGER=""

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALLER="${STRAIKER_INSTALLER:-${REPO_ROOT}/scripts/install-straiker.sh}"
STATE_FILE="${STRAIKER_STATE_FILE:-${HOME}/.straiker/install.json}"
export STRAIKER_STATE_FILE="${STATE_FILE}" # the installer must use the very file this wrapper checks and reports on

CLUSTER_NAME=""
REGION=""
PROFILE="${AWS_PROFILE:-}"
CUSTOMER_NAME=""
CUSTOMER_KEY_FILE=""
NAMESPACE="straiker"
PROVISION_STRATEGY="min"
EDGE_TYPE="xalb"
EDGE_TYPE_EXPLICIT=false
DNS_MODE=""
PRIVATE_ZONE_ID=""
BEDROCK_VPC_ENDPOINT=false
CHECK_DNS=false
DOMAIN=""
CERT_ARN=""
ROUTE53=false
CREATE_ZONE=false
ALARM_EMAILS=()
GPU_FLEET=""
GPU_INSTANCE_TYPE=""
AVAILABILITY_ZONES=""
SKIP_CAPACITY_PROBE=""
ENABLE_VPC_FLOW_LOGS=""
FLOW_LOGS_TRAFFIC=""
ENABLE_CLOUDTRAIL=""
CLOUDTRAIL_MULTI_REGION=""
KMS_LAYOUT=""
CHARTS_FROM_ECR=""
RELEASE_DIR=""
AIRGAPPED=false
VPC_ENDPOINTS=""
ADMIN_EMAIL=""
ENABLE_OTEL=""
AURORA_LAYOUT=""
BIFROST_POSTGRES=""
ASCEND_ADJUSTMENT_WORKER=""
ENCRYPT_NODE_VOLUMES=""
NO_IRIS_GRADER_MINT=""
PRODUCTION_SIZING=""
EXTRA_FLAGS=() # SES / SSO flags, passed through to install-straiker.sh as given
SSO_TYPE=""
GPU_CAPACITY_RESERVATION=""
DEFEND_ENGINE=""
TF_PREFIX=""
PRODUCTS="ascend,defend"
AI_PROVIDER_MODE="bedrock"
EXPECT_ACCOUNT=""
TIMEOUT_MINUTES=240
POLL_SECONDS=30
ASSUME_YES=false
CHECK_ONLY=false
STATUS_ONLY=false
EXTRA_ARGS=()
MULTIARCH_SET=false
MULTIARCH_LIST=()

usage() {
  sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
  cat <<'EOF'

Required:
  --cluster-name NAME        EKS cluster name (created by the installer)
  --region REGION            AWS region; everything is created in this region only
  --customer-name NAME       Straiker customer name (the <name> of <name>@straiker.ai)

Options:
  --profile PROFILE          AWS profile (default: $AWS_PROFILE)
  --customer-key-file FILE   file holding the Straiker customer key (first run only). Without it the installer
                             prompts for the key once.
  --expect-account ID        stop unless the AWS account is ID (guards against the wrong profile)
  --namespace NS             Kubernetes namespace (default: straiker)
  --provision-strategy S     min | ha | max (default: min)
  --edge-type T              xalb | alb | internal | none | tailscale (default: xalb = internet-facing ALB with an ACM
                             certificate and AWS WAF; the console and the api-gateway share it)
  --domain D                 base domain for xalb/alb: straiker.D, straiker-ascend.D and api.D
  --route53                  the public Route53 zone for --domain is in this account: certificates and DNS records are
                             created automatically
  --create-zone              with --route53: Terraform creates the public Route53 zone for --domain (and the API gateway's
                             certificate) in this account (installer phase dns-zone), prints its name servers and the NS record
                             to add in the parent zone, and waits before anything costly is built until `dig` shows it.
                             Never deleted by teardown. --check only reports whether the zone exists and is delegated.
  --dns-mode public|private  public (default): as above. private: no public endpoint. Route 53 PRIVATE hosted zone + internal ALB
                             (implies --edge-type alb); needs --domain and --certificate-arn (your own certificate, imported into
                             ACM, covering straiker. and straiker-ascend. under D); not combinable with --route53.
                             Zone: --create-zone (a new private zone attached to the cluster's VPC), --private-zone-id (an
                             existing private zone in this account), or neither (the zone is in another account: the installer
                             prints the records to add and the VPC-association commands, then checks resolution from a pod).
                             The mode cannot change after the first run. The gateway is internal. Email uses Cognito's built-in
                             sender unless you pass --ses-identity-arn/--ses-from (a public domain is needed for --ses-domain).
  --ca-bundle-file FILE      PEM file with the CA certificate(s) that signed your --certificate-arn certificate. Pods trust only public CAs
                             by default; one that calls the console's own https name would fail with "certificate verify failed". The
                             frontend pod is given this CA on top of the public ones. CA certificates only (a private key is refused).
  --private-zone-id ID       with --dns-mode private: an existing private hosted zone in this account named like --domain
  --bedrock-vpc-endpoint     for a network with no outbound internet: create the bedrock-runtime VPC endpoint (private DNS) in the
                             cluster's VPC so Bedrock calls stay inside it (only with --edge-type alb/xalb or --dns-mode private)
  --check-dns                after a --dns-mode private install: print what is left for the owner of the DNS zone and test, from
                             a pod, that the console names resolve. Changes nothing. Needs --region and --cluster-name.
  --certificate-arn ARN      without --route53: your ACM certificate (this region) covering the console hosts; the
                             api.D certificate is still requested by the installer (it prints the DNS records to add)
  --products LIST            default: ascend,defend
  --ai-provider-mode M       own-keys | bedrock | trial-key (default: bedrock)
  --airgapped                no internet egress: install from --release-dir alone (see install-straiker.sh --help)
  --vpc-endpoints M          with --airgapped: create | existing (who provides the AWS service endpoints of the VPC)
  --release-dir DIR          a release downloaded from Distr with scripts/straiker-release.sh pull: images and models are
                             loaded from DIR into your ECR and S3 bucket (no copy from Straiker's registry). Needs oras.
  --saas-auth                sign-in as in SaaS: Cognito Lambda triggers, foundation behind an internal NLB, the gateway on Cognito (PAT exchange via CUSTOM_AUTH)
  --cognito-lambda-zip PATH  foundation's environment-api lambda.zip for --saas-auth (scripts/build-cognito-lambda-zip.sh builds it)
  --bridge-exposure M        with --pathfinder: private (default, internal NLB) or public (internet-facing) for the Skywalker bridge receiver;
                             name --bridge-domain (default sink.<--custom-domain>); the certificate is --bridge-cert-arn (yours) or issued by the
                             installer; public also --bridge-allowed-cidrs a,b
  --pathfinder               also create the AWS backends of the pathfinder suite as SaaS runs them: SQS queues, Kinesis streams,
                             S3 buckets and Pod Identity roles for pathfinder, ingest-api and agent-scanner (remembered)
  --surveyor                 also create surveyor's blob bucket, a "prism" database and Pod Identity roles, and install surveyor
                             (MCP server, model and skill scans) with the platform services (remembered)
  --multiarch-override R=U   image whose copy in your ECR lacks arm64, as <repo>:<tag>=<upstream> (repeatable).
                             Default: maximhq/bifrost at the tag pinned in charts/straiker-artifact, from Docker Hub.
                             Pass --multiarch-override none to disable.
  --gpu-fleet F              p4d (default for a new install, customers): the model servers on p4d.24xlarge nodes (2 for the full
                             fleet, pool up to 4; needs the EC2 P-instance quota). per-model: one g5/g6e-class node
                             per server (Straiker test installs). Unset: a new install gets p4d, an existing one
                             keeps what it runs
  --gpu-instance-type TYPE[,TYPE]  p4d fleet only (several same-GPU types, largest first, e.g. g6e.4xlarge,g6e.2xlarge,g6e.xlarge: capacity is per type): pack it onto this EC2 type instead of p4d.24xlarge (e.g. g6e.12xlarge,
                             4x L40S) — a stand-in while A100/p4d capacity is being arranged; checked against
                             whichever quota that type actually falls under
  --availability-zones A,B[,C]  The Availability Zones the cluster uses, in order (2 or 3); the first is the primary (the only
                             node AZ with --provision-strategy min). Fixed once the cluster exists.
  --ses-domain D             send Cognito mail (invitations, password resets) from SES on domain D (DNS records are created in Route53
                             when the zone is in this account); also --ses-route53-zone-id, --ses-identity-arn + --ses-from (your own
                             verified identity), --ses-configuration-set
  --connect-oauth-state-secret-file F | --connect-oauth-use-existing-secret
                             optional Slack/Teams OAuth for connect: a state secret (32+ characters) from a file, or already created
                             in Secrets Manager <cluster>/platform/connect-oauth. The URLs default from the domain; override with
                             --connect-oauth-redirect-url U / --connect-oauth-return-url U. Without a secret, OAuth stays off
                             (see install-straiker.sh --help)
  --sso-type T               federate the customer's identity provider into Cognito: google | facebook | amazon | apple | saml | oidc,
                             with --sso-domains a.com,b.com, --sso-client-id ID (secret: env SSO_CLIENT_SECRET, or a hidden prompt here),
                             and the type's other --sso-* flags (see install-straiker.sh --help)
  --production-sizing        production replica counts and HPAs (already on with --provision-strategy ha|max)
  --kms-layout L             single | split: own KMS keys for EFS, secrets and EBS (default: split on a fresh install, single on an existing one; never changes later)
  --charts-from-ecr          push the charts to the install's ECR (OCI) and deploy every release from there (needs the aws-artifacts phase)
  --otel                     opt-in OpenTelemetry: collector -> X-Ray traces + CloudWatch metrics (run with the observability phase)
  --aurora-layout L          single | split: a second Aurora cluster for iris (Ascend) and bifrost (default: split on a fresh install, single on an existing one; never changes later)
  --no-iris-grader-mint      do not create the iris-grader agent/key automatically (Ascend's Argus-based grading then stays off until you supply a key)
  --encrypt-node-volumes     encrypt node root volumes (system group and Karpenter nodes) with a customer-managed KMS key; fresh installs only (a running cluster would have every node replaced)
  --ascend-adjustment-worker run Ascend's FP adjustment worker (needs iris image onprem-v2026.11.18 or newer; always one replica)
  --bifrost-postgres         Bifrost keeps its config and request logs in Postgres (shared by its replicas)
  --vpc-flow-logs            opt-in audit: VPC Flow Logs into CloudWatch Logs (--flow-logs-traffic ALL|ACCEPT|REJECT)
  --cloudtrail               opt-in audit: a CloudTrail trail into a private S3 bucket (--cloudtrail-multi-region for all regions)
  --skip-capacity-probe      skip the brief real launch of the GPU instances that proves capacity right after the cluster is built
  --gpu-capacity-reservation IDS  EC2 Capacity Reservation / Capacity Block id(s) (cr-...) the GPU nodes launch into first
  --defend-engine v3         accepted and ignored: Argus v1 was removed, Argus v3 is the only detection engine (v1 is refused)
  --tf-prefix P              prefix of the Terraform state bucket and of the account-wide IAM role names (default s6r-onprem).
                             A second install in the same AWS account needs its own, e.g. --tf-prefix vb
  --alarm-email ADDR         subscribe ADDR to the CloudWatch alarm topic (repeatable; each confirms AWS's mail)
  --admin-email ADDR         the first admin of the console (needed by --airgapped, whose sign-in is Keycloak)
  --installer-arg ARG        extra argument for install-straiker.sh (repeatable)
  --timeout-minutes N        give up waiting after N minutes in total (default: 240)
  --poll-seconds N           seconds between checks while waiting (default: 30)
  --yes                      do not ask for confirmation before creating resources
  --check                    run the pre-flight checks only
  --status                   print the phase status and exit
  -h, --help
EOF
}

log() { printf '[install-data-layer] %s\n' "$*"; }
die() { printf '[install-data-layer] ERROR: %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cluster-name) CLUSTER_NAME="${2:-}"; shift 2 ;;
    --region) REGION="${2:-}"; shift 2 ;;
    --profile) PROFILE="${2:-}"; shift 2 ;;
    --customer-name) CUSTOMER_NAME="${2:-}"; shift 2 ;;
    --customer-key-file) CUSTOMER_KEY_FILE="${2:-}"; shift 2 ;;
    --expect-account) EXPECT_ACCOUNT="${2:-}"; shift 2 ;;
    --namespace) NAMESPACE="${2:-}"; shift 2 ;;
    --provision-strategy) PROVISION_STRATEGY="${2:-}"; shift 2 ;;
    --edge-type) EDGE_TYPE="${2:-}"; EDGE_TYPE_EXPLICIT=true; shift 2 ;;
    --dns-mode) DNS_MODE="${2:-}"; shift 2 ;;
    --private-zone-id) PRIVATE_ZONE_ID="${2:-}"; shift 2 ;;
    --bedrock-vpc-endpoint) BEDROCK_VPC_ENDPOINT=true; shift ;;
    --check-dns) CHECK_DNS=true; shift ;;
    --domain) DOMAIN="${2:-}"; shift 2 ;;
    --route53) ROUTE53=true; shift ;;
    --create-zone) CREATE_ZONE=true; shift ;;
    --certificate-arn) CERT_ARN="${2:-}"; shift 2 ;;
    --alarm-email) ALARM_EMAILS+=("${2:-}"); shift 2 ;;
    --gpu-fleet) GPU_FLEET="${2:-}"; shift 2 ;;
    --gpu-instance-type) GPU_INSTANCE_TYPE="${2:-}"; shift 2 ;;
    --availability-zones) AVAILABILITY_ZONES="${2:-}"; shift 2 ;;
    --skip-capacity-probe) SKIP_CAPACITY_PROBE=true; shift ;;
    --vpc-flow-logs) ENABLE_VPC_FLOW_LOGS=true; shift ;;
    --flow-logs-traffic) FLOW_LOGS_TRAFFIC="${2:-}"; shift 2 ;;
    --cloudtrail) ENABLE_CLOUDTRAIL=true; shift ;;
    --cloudtrail-multi-region) CLOUDTRAIL_MULTI_REGION=true; shift ;;
    --production-sizing) PRODUCTION_SIZING=true; shift ;;
    --kms-layout) KMS_LAYOUT="${2:-}"; shift 2 ;;
    --charts-from-ecr) CHARTS_FROM_ECR=true; shift ;;
    --release-dir) RELEASE_DIR="${2:-}"; shift 2 ;;
    --airgapped) AIRGAPPED=true; shift ;;
    --vpc-endpoints) VPC_ENDPOINTS="${2:-}"; shift 2 ;;
    --admin-email) ADMIN_EMAIL="${2:-}"; shift 2 ;;
    --otel) ENABLE_OTEL=true; shift ;;
    --aurora-layout) AURORA_LAYOUT="${2:-}"; shift 2 ;;
    --bifrost-postgres) BIFROST_POSTGRES=true; shift ;;
    --ascend-adjustment-worker) ASCEND_ADJUSTMENT_WORKER=true; shift ;;
    --encrypt-node-volumes) ENCRYPT_NODE_VOLUMES=true; shift ;;
    --no-iris-grader-mint) NO_IRIS_GRADER_MINT=true; shift ;;
    --pathfinder | --surveyor | --saas-auth | --no-saas-auth | --saas-auth-skip-admin-check) EXTRA_FLAGS+=("$1"); shift ;;
    --cognito-lambda-zip | --bridge-exposure | --bridge-cert-arn | --bridge-domain | --bridge-allowed-cidrs) EXTRA_FLAGS+=("$1" "${2:-}"); shift 2 ;;
    --ses-domain | --ses-route53-zone-id | --ses-identity-arn | --ses-from | --ses-configuration-set | --sso-name | --sso-domains \
      | --sso-client-id | --sso-oidc-issuer | --sso-oidc-client-id | --sso-saml-metadata-url | --sso-saml-metadata-file | --sso-email-claim \
      | --sso-apple-team-id | --sso-apple-key-id | --sso-apple-private-key-file | --ca-bundle-file \
      | --connect-oauth-redirect-url | --connect-oauth-return-url | --connect-oauth-state-secret-file) EXTRA_FLAGS+=("$1" "${2:-}"); shift 2 ;;
    --connect-oauth-use-existing-secret) EXTRA_FLAGS+=("$1"); shift ;;
    --sso-type) SSO_TYPE="${2:-}"; EXTRA_FLAGS+=("$1" "${2:-}"); shift 2 ;;
    --gpu-capacity-reservation) GPU_CAPACITY_RESERVATION="${2:-}"; shift 2 ;;
    --defend-engine) DEFEND_ENGINE="${2:-}"; shift 2 ;;
    --tf-prefix) TF_PREFIX="${2:-}"; shift 2 ;;
    --products) PRODUCTS="${2:-}"; shift 2 ;;
    --ai-provider-mode) AI_PROVIDER_MODE="${2:-}"; shift 2 ;;
    --multiarch-override) MULTIARCH_SET=true; [[ "${2:-}" == "none" ]] || MULTIARCH_LIST+=("${2:-}"); shift 2 ;;
    --installer-arg) EXTRA_ARGS+=("${2:-}"); shift 2 ;;
    --timeout-minutes) TIMEOUT_MINUTES="${2:-}"; shift 2 ;;
    --poll-seconds) POLL_SECONDS="${2:-}"; shift 2 ;;
    --yes) ASSUME_YES=true; shift ;;
    --check) CHECK_ONLY=true; shift ;;
    --status) STATUS_ONLY=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done

[[ -x "${INSTALLER}" ]] || die "installer not found or not executable: ${INSTALLER}"

installer_base_args() {
  local a=(--aws-region "${REGION}" --cluster-name "${CLUSTER_NAME}" --namespace "${NAMESPACE}")
  [[ -n "${PROFILE}" ]] && a+=(--aws-profile "${PROFILE}")
  # --status and --check-dns reach the installer through here: without the prefix they would look for the images under the default one.
  [[ -n "${TF_PREFIX}" ]] && a+=(--tf-prefix "${TF_PREFIX}")
  printf '%s\n' "${a[@]}"
}

if [[ "${STATUS_ONLY}" == true ]]; then
  [[ -n "${REGION}" && -n "${CLUSTER_NAME}" ]] || die "--status needs --region and --cluster-name"
  args=()
  while IFS= read -r l; do args+=("$l"); done < <(installer_base_args)
  exec "${INSTALLER}" "${args[@]}" --status
fi

if [[ "${CHECK_DNS}" == true ]]; then
  [[ -n "${REGION}" && -n "${CLUSTER_NAME}" ]] || die "--check-dns needs --region and --cluster-name"
  args=()
  while IFS= read -r l; do args+=("$l"); done < <(installer_base_args)
  exec "${INSTALLER}" "${args[@]}" --check-dns
fi

[[ -n "${CLUSTER_NAME}" ]] || die "--cluster-name is required (see --help)"
[[ -n "${REGION}" ]] || die "--region is required"
[[ "${CLUSTER_NAME}" =~ ^[a-z]([a-z0-9-]{0,22}[a-z0-9])?$ ]] || die "--cluster-name '${CLUSTER_NAME}' is not usable: the data tier names S3 buckets, the Cognito domain, OpenSearch, Aurora and ElastiCache after it, which allow only lowercase letters, digits and hyphens (start with a letter, no trailing hyphen, at most 24 characters)"
[[ ! "${CLUSTER_NAME}" =~ (aws|amazon|cognito) ]] || die "--cluster-name '${CLUSTER_NAME}' is not usable: it names the Cognito sign-in domain, which may not contain 'aws', 'amazon' or 'cognito'"
[[ -n "${CUSTOMER_NAME}" ]] || die "--customer-name is required"
[[ "${PROVISION_STRATEGY}" =~ ^(min|ha|max)$ ]] || die "--provision-strategy must be min, ha or max"
# --airgapped has no public DNS or public certificates: private mode is the only one it can use.
[[ "${AIRGAPPED}" != true || -n "${DNS_MODE}" ]] || DNS_MODE=private
[[ -z "${DNS_MODE}" || "${DNS_MODE}" =~ ^(public|private)$ ]] || die "--dns-mode must be public or private"
if [[ "${DNS_MODE}" == "private" ]]; then
  if [[ "${EDGE_TYPE_EXPLICIT}" == true && "${EDGE_TYPE}" != "alb" ]]; then die "--dns-mode private needs --edge-type alb (an internal load balancer), not ${EDGE_TYPE}"; fi
  EDGE_TYPE="alb"
  [[ "${ROUTE53}" != true ]] || die "--route53 cannot be used with --dns-mode private: it requests a public certificate, and a public CA cannot validate a private name. Import your own certificate and pass --certificate-arn"
  [[ -n "${CERT_ARN}" ]] || die "--dns-mode private needs --certificate-arn: your own ACM certificate (this region) covering straiker., straiker-ascend. and api. under --domain"
  [[ "${CREATE_ZONE}" != true || -z "${PRIVATE_ZONE_ID}" ]] || die "--create-zone and --private-zone-id are alternatives (a new private zone, or an existing one): pass only one"
elif [[ -n "${PRIVATE_ZONE_ID}" ]]; then
  die "--private-zone-id only applies with --dns-mode private"
fi
if [[ "${EDGE_TYPE}" == "xalb" || "${EDGE_TYPE}" == "alb" ]]; then
  [[ -n "${DOMAIN}" ]] || die "--edge-type ${EDGE_TYPE} needs --domain (or pick another --edge-type)"
  [[ "${ROUTE53}" == true || -n "${CERT_ARN}" ]] || die "--edge-type ${EDGE_TYPE} needs --route53 (zone in this account) or --certificate-arn"
fi
if [[ "${CREATE_ZONE}" == true ]]; then
  [[ "${ROUTE53}" == true || "${DNS_MODE}" == "private" ]] || die "--create-zone needs --route53 (the zone is created in this account)"
  [[ "${DOMAIN}" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] || die "--create-zone needs --domain as a lowercase DNS name, e.g. onprem.example.com"
fi
[[ "${TIMEOUT_MINUTES}" =~ ^[0-9]+$ && "${POLL_SECONDS}" =~ ^[0-9]+$ ]] || die "--timeout-minutes and --poll-seconds must be numbers"
if [[ -n "${CUSTOMER_KEY_FILE}" && ! -r "${CUSTOMER_KEY_FILE}" ]]; then die "cannot read --customer-key-file ${CUSTOMER_KEY_FILE}"; fi

if [[ -n "${RELEASE_DIR}" ]]; then
  [[ -s "${RELEASE_DIR}/release.json" ]] || die "--release-dir ${RELEASE_DIR} has no release.json (run scripts/straiker-release.sh pull first)"
  RELEASE_DIR="$(cd "${RELEASE_DIR}" && pwd)"
  MULTIARCH_SET=true # the release already carries the multi-arch bifrost; nothing is copied from Docker Hub
fi

# Default multi-arch fix: the bifrost image the Straiker mirror carries is amd64-only, but the shared node pool is
# arm64, so bifrost dies with "exec format error". Copy the multi-arch upstream into this account's ECR.
if [[ "${MULTIARCH_SET}" != true ]]; then
  bifrost_tag="$(awk '/onprem-base\/maximhq\/bifrost/{f=1;next} f&&/tag:/{print $2; exit}' "${REPO_ROOT}/charts/straiker-artifact/values.yaml" 2>/dev/null || true)"
  [[ -n "${bifrost_tag}" ]] && MULTIARCH_LIST+=("maximhq/bifrost:${bifrost_tag}=docker.io/maximhq/bifrost:${bifrost_tag}")
fi
MULTIARCH_OVERRIDES=""
if [[ ${#MULTIARCH_LIST[@]} -gt 0 ]]; then MULTIARCH_OVERRIDES="${MULTIARCH_LIST[*]}"; fi
export MULTIARCH_OVERRIDES

# ------------------------------------------------------------------ pre-flight
preflight() {
  local missing=() t
  for t in aws kubectl helm python3 curl; do command -v "${t}" >/dev/null 2>&1 || missing+=("${t}"); done
  if [[ -n "${RELEASE_DIR}" ]] && ! command -v oras >/dev/null 2>&1; then missing+=("oras (scripts/straiker-release.sh tools)"); fi
  if [[ -n "${MULTIARCH_OVERRIDES}" ]] && ! command -v crane >/dev/null 2>&1; then missing+=("crane (brew install crane)"); fi
  [[ ${#missing[@]} -eq 0 ]] || die "missing tools: ${missing[*]}"

  [[ -n "${PROFILE}" ]] && export AWS_PROFILE="${PROFILE}"
  export AWS_REGION="${REGION}" AWS_DEFAULT_REGION="${REGION}"

  local ident
  if ! ident="$(aws sts get-caller-identity --query '[Account,Arn]' --output text 2>&1)"; then
    printf '%s\n' "${ident}" >&2
    die "AWS credentials are not usable. For SSO: aws sso login --profile ${PROFILE:-<profile>}"
  fi
  ACCOUNT_ID="$(printf '%s' "${ident}" | awk '{print $1}')"
  log "AWS account ${ACCOUNT_ID}, region ${REGION}, profile ${PROFILE:-<default>}"
  if [[ -n "${EXPECT_ACCOUNT}" && "${ACCOUNT_ID}" != "${EXPECT_ACCOUNT}" ]]; then
    die "AWS account is ${ACCOUNT_ID} but --expect-account is ${EXPECT_ACCOUNT}; refusing to continue."
  fi
}

# ------------------------------------------------------------------ state
# prints: <install.status>|<install.message>
state_summary() {
  python3 - "${STATE_FILE}" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))["install"]
except Exception:
    print("none|")
    sys.exit(0)
print("%s|%s" % (d.get("status", "none"), (d.get("message") or "").replace("\n", " ")))
PY
}

# Is the recorded state for this cluster? (a stale state file from another cluster must not be resumed blindly)
state_cluster() {
  python3 - "${STATE_FILE}" <<'PY'
import json, sys
try:
    print(json.load(open(sys.argv[1]))["install"]["metadata"].get("cluster_name", ""))
except Exception:
    print("")
PY
}

# A blocked state that only means "wait": something is running in the cluster and will finish by itself.
is_waiting_message() {
  case "$1" in
    *"still running in-cluster"*|*"survives this command exiting"*) return 0 ;;
    *) return 1 ;;
  esac
}

# Node count + known hourly rate for a packed-fleet instance type, for the default 10-server fleet (5 models x 2
# replicas, ascend+defend). Must stay in sync with install-straiker.sh's gpu_instance_spec()/known rates — this
# script doesn't source that one (standalone wrapper), so the figures are duplicated here, not shared.
gpu_plan_packed_summary() {
  local itype="${1:-p4d.24xlarge}" gpus_per_node rate
  case "${itype}" in
    p4d.24xlarge | p4de.24xlarge | p5.48xlarge) gpus_per_node=8 ;;
    g6e.xlarge | g6e.2xlarge | g6e.4xlarge | g6e.8xlarge | g6e.16xlarge) gpus_per_node=1 ;;
    g6e.12xlarge) gpus_per_node=4 ;;
    g6e.48xlarge | g5.48xlarge | g6.48xlarge) gpus_per_node=8 ;;
    *) gpus_per_node=8 ;; # unknown type: same guess install-straiker.sh's quota check falls back to
  esac
  case "${itype}" in
    p4d.24xlarge) rate=32.77 ;;
    g6e.12xlarge) rate=10.49 ;;
    g6e.4xlarge) rate=3.00 ;;
    g6e.2xlarge) rate=2.24 ;;
    g6e.xlarge) rate=1.86 ;;
    *) rate="" ;;
  esac
  local nodes=$(( (10 + gpus_per_node - 1) / gpus_per_node ))
  if [[ -n "${rate}" ]]; then
    printf '%s (%dx %s, ~%s USD/hour; pool grows to %d)' "${itype}" "${nodes}" "${itype}" "${rate}" "${GPU_MAX_NODES:-4}"
  else
    printf '%s (%dx %s; pool grows to %d — check the AWS pricing calculator for this type)' "${itype}" "${nodes}" "${itype}" "${GPU_MAX_NODES:-4}"
  fi
}

report_plan() {
  local packed_itype packed_summary packed_hourly
  packed_itype="${GPU_INSTANCE_TYPE:-p4d.24xlarge}"
  packed_itype="${packed_itype%%,*}" # a list: the first (largest) type is the basis
  packed_summary="$(gpu_plan_packed_summary "${packed_itype}")"
  local zone_line=""
  if [[ "${CREATE_ZONE}" == true && "${DNS_MODE}" == "private" ]]; then
    zone_line="  DNS zone ....... ${DOMAIN}: a private Route 53 zone created by Terraform and attached to the cluster's VPC (internal ALB, no public endpoint)
"
  elif [[ "${CREATE_ZONE}" == true ]]; then
    zone_line="  DNS zone ....... ${DOMAIN}: created by Terraform (phase dns-zone, state in the install bucket), then you add one NS record in the parent zone and confirm
"
  fi
  case "${packed_itype}" in
    p4d.24xlarge) packed_hourly="70-75" ;;
    g6e.12xlarge) packed_hourly="30-35" ;;
    g6e.4xlarge) packed_hourly="33-38" ;;
    g6e.2xlarge) packed_hourly="25-28" ;;
    g6e.xlarge) packed_hourly="21-23" ;;
    *) packed_hourly="see above" ;;
  esac
  cat <<EOF

About to install into AWS account ${ACCOUNT_ID}, region ${REGION}:
  cluster ........ ${CLUSTER_NAME} (namespace ${NAMESPACE}), strategy ${PROVISION_STRATEGY}
  customer ....... ${CUSTOMER_NAME}, products ${PRODUCTS}, AI provider ${AI_PROVIDER_MODE}, edge ${EDGE_TYPE}${DOMAIN:+ (${DOMAIN})}
${zone_line}  creates ........ VPC + EKS + Karpenter, ECR, Aurora PostgreSQL, MSK, ElastiCache, EFS, ClickHouse (2 + Keeper),
                   the platform services, Ascend and Defend, GPU nodes for the inference models, and
                   for xalb/alb an Application Load Balancer with AWS WAF, and CloudWatch (Container
                   Insights, container logs, alarms)
  GPU fleet ...... $(case "${GPU_FLEET}" in
                       per-model) echo "per-model (one g5/g6e-class node per model server)" ;;
                       p4d) echo "p4d: ${packed_summary}" ;;
                       *) echo "p4d for a new install: ${packed_summary}; an existing install keeps its fleet" ;;
                     esac)
  time / cost .... about 1.5-2 hours; roughly $([[ "${GPU_FLEET}" == per-model ]] && echo "6-8" || echo "${packed_hourly}") USD per hour while it runs (GPU nodes dominate)
EOF
}


# ------------------------------------------------------------------ DNS zone for --domain (--create-zone)
# --create-zone is passed to the installer: its dns-zone phase (terraform/aws/dns) creates the public zone and the API gateway's
# certificate, prints the NS record to add in the parent zone and waits, before any cost, until DNS shows the delegation. This wrapper
# only reports the current state in --check (read-only: nothing is created here).
zone_ids_for_domain() {
  aws route53 list-hosted-zones-by-name --dns-name "${DOMAIN}." \
    --query "HostedZones[?Name=='${DOMAIN}.' && Config.PrivateZone==\`false\`].Id" --output text 2>/dev/null | tr '\t' '\n' | sed '/^$/d' || true
}

zone_name_servers() { # <zone id>: the zone's own NS values, sorted, one per line, no trailing dot
  aws route53 list-resource-record-sets --hosted-zone-id "$1" \
    --query "ResourceRecordSets[?Type=='NS' && Name=='${DOMAIN}.'].ResourceRecords[].Value" --output text \
    | tr '\t' '\n' | sed 's/\.$//' | tr 'A-Z' 'a-z' | sed '/^$/d' | sort
}

live_name_servers() { # [resolver]: what the internet currently says the NS of DOMAIN are, sorted, no trailing dot
  local at=()
  [[ -n "${1:-}" ]] && at=("@$1")
  if command -v dig >/dev/null 2>&1; then
    dig +short +time=5 +tries=1 NS "${DOMAIN}" ${at[@]+"${at[@]}"} 2>/dev/null
  elif command -v nslookup >/dev/null 2>&1; then
    nslookup -type=NS "${DOMAIN}" ${1:-} 2>/dev/null | sed -n 's/.*nameserver = //p'
  elif command -v curl >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
    # no dig/nslookup (a fresh Amazon Linux has neither): ask Google's DNS-over-HTTPS
    curl -fsS --max-time 10 "https://dns.google/resolve?name=${DOMAIN}&type=NS" 2>/dev/null \
      | python3 -c 'import json,sys; [print(a["data"]) for a in json.load(sys.stdin).get("Answer", []) if a.get("type") == 2]' 2>/dev/null || true
  fi | sed 's/\.$//' | tr 'A-Z' 'a-z' | sed '/^$/d' | sort
}

zone_delegated() { # <expected NS list, newline separated>: true when a resolver already returns exactly those
  local want="$1" r got
  for r in "" 8.8.8.8 1.1.1.1; do
    got="$(live_name_servers "${r}")"
    [[ -n "${got}" && "${got}" == "${want}" ]] && return 0
  done
  return 1
}

report_domain_zone() {
  local ids zone want
  ids="$(zone_ids_for_domain)"
  case "$(printf '%s' "${ids}" | grep -c .)" in
    0) log "zone ${DOMAIN}: not found in account ${ACCOUNT_ID}; the install's dns-zone phase will create it with Terraform" ;;
    1)
      zone="${ids##*/}"
      want="$(zone_name_servers "${zone}" || true)"
      if zone_delegated "${want}"; then
        log "zone ${DOMAIN} (${zone}): exists and is delegated"
      else
        log "zone ${DOMAIN} (${zone}): exists but is NOT delegated yet (the install waits for it; dig +short NS ${DOMAIN})"
      fi
      ;;
    *) log "WARNING: more than one public Route53 zone named ${DOMAIN} in account ${ACCOUNT_ID}; delete the extra one" ;;
  esac
}

# ------------------------------------------------------------------ main
preflight
# The SSO client secret is read from the environment, never from a flag (it would show up in `ps` and shell history).
case "${SSO_TYPE}" in
  google | facebook | amazon | oidc)
    if [[ -z "${SSO_CLIENT_SECRET:-}" ]]; then
      if [[ -t 0 ]]; then
        printf '[install-data-layer] SSO client secret for %s (input hidden): ' "${SSO_TYPE}" >&2
        read -rs SSO_CLIENT_SECRET < /dev/tty || SSO_CLIENT_SECRET=""
        printf '\n' >&2
        export SSO_CLIENT_SECRET
      fi
      [[ -n "${SSO_CLIENT_SECRET:-}" ]] || die "--sso-type ${SSO_TYPE} needs the client secret: export SSO_CLIENT_SECRET (read -rs SSO_CLIENT_SECRET && export SSO_CLIENT_SECRET) and run again."
    fi
    ;;
esac

if [[ "${CHECK_ONLY}" == true ]]; then
  [[ "${CREATE_ZONE}" == true && "${DNS_MODE}" != "private" ]] && report_domain_zone
  log "pre-flight OK"
  exit 0
fi

prev_cluster="$(state_cluster)"
if [[ -n "${prev_cluster}" && "${prev_cluster}" != "${CLUSTER_NAME}" ]]; then
  die "${STATE_FILE} belongs to cluster '${prev_cluster}', not '${CLUSTER_NAME}'. Give this cluster its own state file: STRAIKER_STATE_FILE=~/.straiker/install-${CLUSTER_NAME}.json scripts/install-data-layer.sh ... (same prefix on every command for it)."
fi

if [[ "${ASSUME_YES}" != true ]]; then
  report_plan
  printf '\nContinue? [y/N] '
  read -r answer < /dev/tty || answer=""
  [[ "${answer}" =~ ^[Yy]$ ]] || die "aborted"
fi

base_args=()
while IFS= read -r l; do base_args+=("$l"); done < <(installer_base_args)
run_args=("${base_args[@]}" --install-eks --data-layer --provision-strategy "${PROVISION_STRATEGY}"
  --straiker-customer-name "${CUSTOMER_NAME}" --products "${PRODUCTS}" --ai-provider-mode "${AI_PROVIDER_MODE}"
  --edge-type "${EDGE_TYPE}" --yes)
[[ -n "${GPU_FLEET}" ]] && run_args+=(--gpu-fleet "${GPU_FLEET}")
[[ -n "${GPU_INSTANCE_TYPE}" ]] && run_args+=(--gpu-instance-type "${GPU_INSTANCE_TYPE}")
[[ "${SKIP_CAPACITY_PROBE}" == true ]] && run_args+=(--skip-capacity-probe)
[[ "${ENABLE_VPC_FLOW_LOGS}" == true ]] && run_args+=(--vpc-flow-logs)
[[ -n "${FLOW_LOGS_TRAFFIC}" ]] && run_args+=(--flow-logs-traffic "${FLOW_LOGS_TRAFFIC}")
[[ "${ENABLE_CLOUDTRAIL}" == true ]] && run_args+=(--cloudtrail)
[[ "${CLOUDTRAIL_MULTI_REGION}" == true ]] && run_args+=(--cloudtrail-multi-region)
[[ "${PRODUCTION_SIZING}" == true ]] && run_args+=(--production-sizing)
[[ -n "${KMS_LAYOUT}" ]] && run_args+=(--kms-layout "${KMS_LAYOUT}")
[[ "${CHARTS_FROM_ECR}" == true ]] && run_args+=(--charts-from-ecr)
[[ -n "${RELEASE_DIR}" ]] && run_args+=(--release-dir "${RELEASE_DIR}")
[[ "${AIRGAPPED}" == true ]] && run_args+=(--airgapped)
[[ -n "${VPC_ENDPOINTS}" ]] && run_args+=(--vpc-endpoints "${VPC_ENDPOINTS}")
[[ -n "${ADMIN_EMAIL}" ]] && run_args+=(--admin-email "${ADMIN_EMAIL}")
[[ "${ENABLE_OTEL}" == true ]] && run_args+=(--otel)
[[ -n "${AURORA_LAYOUT}" ]] && run_args+=(--aurora-layout "${AURORA_LAYOUT}")
[[ "${BIFROST_POSTGRES}" == true ]] && run_args+=(--bifrost-postgres)
[[ "${ASCEND_ADJUSTMENT_WORKER}" == true ]] && run_args+=(--ascend-adjustment-worker)
[[ "${ENCRYPT_NODE_VOLUMES}" == true ]] && run_args+=(--encrypt-node-volumes)
[[ "${NO_IRIS_GRADER_MINT}" == true ]] && run_args+=(--no-iris-grader-mint)
[[ -n "${AVAILABILITY_ZONES}" ]] && run_args+=(--availability-zones "${AVAILABILITY_ZONES}")
[[ -n "${GPU_CAPACITY_RESERVATION}" ]] && run_args+=(--gpu-capacity-reservation "${GPU_CAPACITY_RESERVATION}")
[[ ${#EXTRA_FLAGS[@]} -gt 0 ]] && run_args+=("${EXTRA_FLAGS[@]}")
[[ -n "${DEFEND_ENGINE}" ]] && run_args+=(--defend-engine "${DEFEND_ENGINE}")
[[ -n "${TF_PREFIX}" ]] && run_args+=(--tf-prefix "${TF_PREFIX}")
command -v tofu >/dev/null 2>&1 || run_args+=(--install-tofu)
if [[ -n "${DOMAIN}" ]]; then
  run_args+=(--custom-domain "${DOMAIN}")
  [[ "${EDGE_TYPE}" == "xalb" ]] && run_args+=(--gateway-domain "api.${DOMAIN}")
fi
[[ "${CREATE_ZONE}" == true ]] && run_args+=(--create-zone)
[[ -n "${DNS_MODE}" ]] && run_args+=(--dns-mode "${DNS_MODE}")
[[ -n "${PRIVATE_ZONE_ID}" ]] && run_args+=(--private-zone-id "${PRIVATE_ZONE_ID}")
[[ "${BEDROCK_VPC_ENDPOINT}" == true ]] && run_args+=(--bedrock-vpc-endpoint)
if [[ "${ROUTE53}" == true ]]; then
  [[ "${EDGE_TYPE}" == "xalb" ]] && run_args+=(--xalb-route53)
  [[ "${EDGE_TYPE}" == "alb" ]] && run_args+=(--alb-route53)
fi
[[ -n "${CERT_ARN}" ]] && run_args+=(--alb-certificate-arn "${CERT_ARN}")
for a in ${ALARM_EMAILS[@]+"${ALARM_EMAILS[@]}"}; do run_args+=(--alarm-email "${a}"); done
if [[ ${#EXTRA_ARGS[@]} -gt 0 ]]; then run_args+=("${EXTRA_ARGS[@]}"); fi

# The customer key is stored in the install state after the first pass, so only the first run needs it.
first_run_key_args=()
if [[ -n "${CUSTOMER_KEY_FILE}" ]]; then
  first_run_key_args=(--straiker-customer-key "$(tr -d '[:space:]' < "${CUSTOMER_KEY_FILE}")")
fi

# --rerun-phase (passed with --installer-arg) means "redo these phases once". Re-applying it on every pass would restart a phase that is
# waiting on something in the cluster (for example artifacts-sync's jobs) from its beginning each time, so it would never get past the
# wait. Passes after the first resume without it.
resume_args=()
for a in "${run_args[@]}"; do [[ "${a}" == "--rerun-phase" ]] || resume_args+=("${a}"); done

start_epoch="$(date +%s)"
deadline=$(( start_epoch + TIMEOUT_MINUTES * 60 ))
pass=0
while true; do
  pass=$(( pass + 1 ))
  log "installer pass ${pass}"
  if [[ ${pass} -eq 1 && ${#first_run_key_args[@]} -gt 0 ]]; then
    "${INSTALLER}" "${run_args[@]}" "${first_run_key_args[@]}" || die "installer exited with an error (see above). Fix it and re-run this command to resume."
  elif [[ ${pass} -eq 1 ]]; then
    "${INSTALLER}" "${run_args[@]}" || die "installer exited with an error (see above). Fix it and re-run this command to resume."
  else
    STRAIKER_RESUME_PASS=1 "${INSTALLER}" "${resume_args[@]}" || die "installer exited with an error (see above). Fix it and re-run this command to resume."
  fi

  summary="$(state_summary)"
  status="${summary%%|*}"
  message="${summary#*|}"
  case "${status}" in
    done)
      log "all phases finished."
      break
      ;;
    blocked)
      if is_waiting_message "${message}"; then
        now="$(date +%s)"
        if (( now >= deadline )); then
          die "still waiting after ${TIMEOUT_MINUTES} minutes: ${message}. Re-run this command to keep going."
        fi
        log "waiting: ${message}"
        log "next check in ${POLL_SECONDS}s ($(( (deadline - now) / 60 )) minutes of patience left)"
        sleep "${POLL_SECONDS}"
        continue
      fi
      echo >&2
      die "a phase needs attention: ${message}
After fixing it, re-run this same command; it resumes at that phase."
      ;;
    failed)
      die "the install failed: ${message}. After fixing it, re-run this same command; it resumes at that phase."
      ;;
    *)
      # in_progress / none: the installer returned without finishing (e.g. interrupted). Run it again.
      now="$(date +%s)"
      (( now < deadline )) || die "gave up after ${TIMEOUT_MINUTES} minutes (state: ${status})."
      log "state '${status}'; running the installer again"
      ;;
  esac
done

echo
"${INSTALLER}" "${base_args[@]}" --status || true
if [[ "${EDGE_TYPE}" != "internal" ]]; then
  echo "Done. The URLs are in the installer's access summary above."
  exit 0
fi
cat <<EOF

Done. To reach the product from this machine:
  echo '127.0.0.1  app.straiker.internal ascend.straiker.internal' | sudo tee -a /etc/hosts
  kubectl -n ${NAMESPACE} port-forward svc/straiker-edge 8443:8443
  open https://app.straiker.internal:8443/        (self-signed certificate)
Bootstrap admin: admin@straiker.internal. Password:
  kubectl get secret straiker-secrets -n ${NAMESPACE} -o jsonpath='{.data.BOOTSTRAP_ADMIN_PASSWORD}' | base64 -d; echo
EOF
