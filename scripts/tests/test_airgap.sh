#!/usr/bin/env bash
# Tests for the air-gapped mode of scripts/install-straiker.sh (ENG-563), with no AWS and no network:
#   1. the endpoint list in the installer matches terraform/aws/eks/endpoints.tf
#   2. airgap_apply_defaults: what --airgapped implies, and every conflict it refuses
#   3. airgap_seed_tofu_dir: module cache and lock come from the release bundle
#   4. airgap_check_vpc_endpoints: reports exactly the endpoints a VPC lacks
#   5. the Karpenter node classes name the instance profile (helm template)
# Run: scripts/tests/test_airgap.sh
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
INSTALLER="${ROOT}/scripts/install-straiker.sh"
fails=0
pass() { printf '  ok    %s\n' "$*"; }
fail() { printf '  FAIL  %s\n' "$*"; fails=$((fails + 1)); }

# Pulls named functions (and nothing else) out of the installer, so they run without its main().
extract() {
  local name
  for name in "$@"; do
    awk -v n="${name}" '$0 ~ "^"n"\\(\\) \\{" {p=1} p {print} p && /^}/ {exit}' "${INSTALLER}"
  done
}
ENV_VARS='AIRGAPPED=true; CLOUD_PROVIDER=aws; RELEASE_DIR=/rel; IDENTITY=""; DNS_MODE=""; EDGE_TYPE=""; AI_PROVIDER_MODE=""; VPC_ID=""; VPC_ENDPOINTS=""; VPC_ENDPOINTS_EXPLICIT=false
INSTALL_TOFU=false; BEDROCK_VPC_ENDPOINT=false; CLUSTER_PUBLIC_ACCESS=true; CLUSTER_ENDPOINT_EXPLICIT=false; CLUSTER_API_ALLOWED_CIDRS=""; SSO_TYPE=""; SURVEYOR=false; ALB_PROVISION_BASTION=""'

echo "== 1. endpoint list matches terraform/aws/eks/endpoints.tf"
tf_list="$(awk '/interface_endpoint_services = setsubtract\(toset\(concat\(\[/ {p=1; next} p && /\], var\./ {exit} p {gsub(/[ ",]/, ""); if ($0 != "") print}' "${ROOT}/terraform/aws/eks/endpoints.tf" | sort | tr '\n' ' ')"
sh_list="$(bash -c "$(extract airgap_on); $(sed -n '/^AIRGAP_INTERFACE_ENDPOINTS=/p' "${INSTALLER}"); for s in \${AIRGAP_INTERFACE_ENDPOINTS}; do [ \$s = bedrock-runtime ] || echo \$s; done" | sort | tr '\n' ' ')"
[[ -n "${tf_list}" && "${tf_list}" == "${sh_list}" ]] && pass "interface endpoints equal (${sh_list% })" || fail "installer: ${sh_list} / terraform: ${tf_list}"
tf_gw="$(sed -n 's/.*gateway_endpoint_services = setsubtract(toset(\[\(.*\)\]), .*/\1/p' "${ROOT}/terraform/aws/eks/endpoints.tf" | tr -d '" ,' | sed 's/s3dynamodb/s3 dynamodb/')"
sh_gw="$(sed -n 's/^AIRGAP_GATEWAY_ENDPOINTS="\(.*\)"/\1/p' "${INSTALLER}")"
[[ "${tf_gw}" == "${sh_gw}" ]] && pass "gateway endpoints equal (${sh_gw})" || fail "gateway endpoints differ: installer '${sh_gw}' terraform '${tf_gw}'"

echo "== 2. airgap_apply_defaults"
run_defaults() { # <assignments> -> prints "rc|IDENTITY|DNS_MODE|AI|VPC_ENDPOINTS|PUBLIC|stderr"
  bash -c "${ENV_VARS}; $1; $(extract airgap_on airgap_apply_defaults); airgap_apply_defaults 2>/tmp/airgap-test-err; rc=\$?; echo \"\${rc}|\${IDENTITY}|\${DNS_MODE}|\${AI_PROVIDER_MODE}|\${VPC_ENDPOINTS}|\${CLUSTER_PUBLIC_ACCESS}|\${BEDROCK_VPC_ENDPOINT}|\${CLUSTER_API_ALLOWED_CIDRS}\""
}
out="$(run_defaults ':')"
[[ "${out}" == "0|keycloak|private|bedrock||false|true|" ]] && pass "defaults for a new VPC (endpoints are created: the mode is decided later)" || fail "defaults: ${out}"
out="$(run_defaults 'VPC_ID=vpc-1')"
[[ "${out}" == 0\|keycloak\|private\|bedrock\|existing\|* ]] && pass "--vpc-id defaults to existing endpoints" || fail "byo defaults: ${out}"
out="$(run_defaults 'VPC_ID=vpc-1; VPC_ENDPOINTS=none; VPC_ENDPOINTS_EXPLICIT=true')"
[[ "${out}" == 0\|*\|none\|false\|false\|* ]] && pass "--vpc-endpoints none is kept and creates no bedrock endpoint either" || fail "none: ${out}"
out="$(run_defaults 'VPC_ID=vpc-1; VPC_ENDPOINTS=create')"
[[ "${out}" == 0\|*\|create\|* ]] && pass "--vpc-id --vpc-endpoints create is kept" || fail "byo create: ${out}"
for bad in 'IDENTITY=cognito' 'DNS_MODE=public' 'EDGE_TYPE=tailscale' 'AI_PROVIDER_MODE=trial-key' 'AI_PROVIDER_MODE=own-keys' 'SURVEYOR=true' 'SSO_TYPE=google' 'CLOUD_PROVIDER=gke' 'RELEASE_DIR=""' 'VPC_ENDPOINTS=existing; VPC_ENDPOINTS_EXPLICIT=true' 'VPC_ENDPOINTS=none; VPC_ENDPOINTS_EXPLICIT=true' 'ALB_PROVISION_BASTION=true'; do
  out="$(run_defaults "${bad}")"
  [[ "${out}" == 1\|* ]] && pass "refuses ${bad}" || fail "should refuse ${bad}: ${out}"
done
RT="$(mktemp -d)"; mkdir -p "${RT}/rel"
out="$(cd "${RT}" && bash -c "${ENV_VARS}; RELEASE_DIR=rel; $(extract airgap_on airgap_apply_defaults); airgap_apply_defaults 2>/dev/null; echo \"\${RELEASE_DIR}\"")"
[[ "${out}" == /*/rel ]] && pass "a relative --release-dir becomes absolute" || fail "relative release dir: ${out}"
rm -rf "${RT}"
out="$(run_defaults 'AIRGAPPED=false; IDENTITY=cognito')"
[[ "${out}" == 0\|cognito\|\|* ]] && pass "does nothing without --airgapped" || fail "no-op: ${out}"

echo "== 3. airgap_seed_tofu_dir"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
mkdir -p "${T}/rel/tofu/modules/aws-eks" "${T}/rel/tofu/locks" "${T}/work/aws/eks" "${T}/work/aws/data"
echo '{}' > "${T}/rel/tofu/manifest.json"; echo '{"Modules":[]}' > "${T}/rel/tofu/modules/aws-eks/modules.json"; echo "vpc" > "${T}/rel/tofu/modules/aws-eks/marker"
echo '# lock' > "${T}/rel/tofu/locks/aws-eks.terraform.lock.hcl"
seed() { bash -c "RELEASE_DIR='${T}/rel'; TF_WORK_ROOT='${T}/work'; $(extract airgap_tofu_dir airgap_seed_tofu_dir); airgap_seed_tofu_dir '$1'"; }
seed "${T}/work/aws/eks"
[[ -f "${T}/work/aws/eks/.terraform/modules/modules.json" && -f "${T}/work/aws/eks/.terraform/modules/marker" && -f "${T}/work/aws/eks/.terraform.lock.hcl" ]] && pass "eks unit seeded (modules + lock)" || fail "eks not seeded"
seed "${T}/work/aws/data"
[[ ! -e "${T}/work/aws/data/.terraform" && ! -e "${T}/work/aws/data/.terraform.lock.hcl" ]] && pass "unit without a bundle entry is left alone" || fail "data unit was touched"
echo '{"v":1}' > "${T}/rel/tofu/manifest.json"; seed "${T}/work/aws/eks"; echo "# mine" > "${T}/work/aws/eks/.terraform.lock.hcl"; seed "${T}/work/aws/eks"
[[ "$(cat "${T}/work/aws/eks/.terraform.lock.hcl")" == "# mine" ]] && pass "the same bundle is not seeded twice" || fail "lock overwritten by the same bundle"
echo '{"v":2}' > "${T}/rel/tofu/manifest.json"; echo "stale" > "${T}/work/aws/eks/.terraform/modules/stale"; seed "${T}/work/aws/eks"
[[ "$(cat "${T}/work/aws/eks/.terraform.lock.hcl")" == "# lock" && ! -e "${T}/work/aws/eks/.terraform/modules/stale" ]] && pass "a new release re-seeds the module cache and lock" || fail "not re-seeded for a new bundle"

echo "== 4. airgap_check_vpc_endpoints"
check() { # <aws output file> -> message, rc
  bash -c "AWS_REGION=eu-central-1; $(sed -n '/^AIRGAP_INTERFACE_ENDPOINTS=/p;/^AIRGAP_GATEWAY_ENDPOINTS=/p' "${INSTALLER}"); aws() { cat '$1'; }; $(extract airgap_check_vpc_endpoints); airgap_check_vpc_endpoints vpc-1; echo rc=\$?"
}
{ for s in ecr.api ecr.dkr sts eks eks-auth ec2 ssm sqs elasticloadbalancing autoscaling logs monitoring secretsmanager kms elasticfilesystem xray kinesis-streams tagging bedrock; do printf 'com.amazonaws.eu-central-1.%s\tInterface\tTrue\n' "${s}"; done
  printf 'com.amazonaws.eu-central-1.s3\tGateway\tFalse\ncom.amazonaws.eu-central-1.dynamodb\tGateway\tFalse\n'; } > "${T}/all.txt"
out="$(check "${T}/all.txt")"; [[ "${out}" == "rc=0" ]] && pass "complete VPC passes" || fail "complete VPC: ${out}"
grep -v 'secretsmanager\|dynamodb' "${T}/all.txt" > "${T}/some.txt"; sed -i.bak 's/\tTrue$/\tTrue/' "${T}/some.txt"
out="$(check "${T}/some.txt")"; [[ "${out}" == *"secretsmanager"* && "${out}" == *"dynamodb"* && "${out}" == *"rc=1" ]] && pass "missing secretsmanager and dynamodb reported" || fail "missing: ${out}"
sed 's/^\(com.amazonaws.eu-central-1.sts\tInterface\)\tTrue/\1\tFalse/' "${T}/all.txt" > "${T}/nodns.txt"
out="$(check "${T}/nodns.txt")"; [[ "${out}" == *" sts"* && "${out}" == *"rc=1" ]] && pass "an interface endpoint without private DNS counts as missing" || fail "private dns: ${out}"

echo "== 5. Karpenter node classes use the instance profile"
if command -v helm >/dev/null 2>&1; then
  C="${T}/sys"; cp -R "${ROOT}/charts/straiker-system" "${C}"
  python3 - "${C}" <<'PY'
import re, glob, sys
c = sys.argv[1]
p = c + "/Chart.yaml"; s = open(p).read(); open(p, "w").write(re.sub(r"dependencies:.*", "", s, flags=re.S))
for f in glob.glob(c + "/templates/karpenter-*-eks.yaml"):
    t = open(f).read(); open(f, "w").write(re.sub(r"\{\{-\s*if not \(lookup[^\n]*\n\s*\{\{-\s*fail[^\n]*\n\{\{-\s*end \}\}", "", t))
PY
  base=(--set cloudProvider=eks --set clusterName=c --set postgres.storage.storageClassName=gp3)
  n="$(helm template t "${C}" "${base[@]}" --set eks.nodeInstanceProfile=prof 2>&1 | grep -c '^  instanceProfile: "prof"')"
  [[ "${n}" == 5 ]] && pass "instanceProfile in all 5 node classes (no nodeRole needed)" || fail "instanceProfile count ${n}"
  n="$(helm template t "${C}" "${base[@]}" --set eks.nodeRole=arn:aws:iam::1:role/r 2>&1 | grep -c '^  role: "arn:aws:iam::1:role/r"')"
  [[ "${n}" == 5 ]] && pass "role in all 5 node classes (default, unchanged)" || fail "role count ${n}"
else
  echo "  skip  helm not installed"
fi

echo "== 6. tofu init reuses a seeded module cache with no network, and -upgrade does not"
if command -v tofu >/dev/null 2>&1; then
  M="${T}/mod"; mkdir -p "${M}/.terraform/modules/m" "${M}/.terraform/modules/m.sub"
  printf 'module "m" {\n  source  = "terraform-aws-modules/vpc/aws"\n  version = "~> 5.0"\n}\n' > "${M}/main.tf"
  printf 'module "sub" {\n  source  = "terraform-aws-modules/kms/aws"\n  version = "~> 2.0"\n}\n' > "${M}/.terraform/modules/m/main.tf"
  echo 'output "y" { value = 2 }' > "${M}/.terraform/modules/m.sub/main.tf"
  echo '{"Modules":[{"Key":"","Source":"","Dir":"."},{"Key":"m","Source":"registry.opentofu.org/terraform-aws-modules/vpc/aws","Version":"5.1.0","Dir":".terraform/modules/m"},{"Key":"m.sub","Source":"registry.opentofu.org/terraform-aws-modules/kms/aws","Version":"2.1.0","Dir":".terraform/modules/m.sub"}]}' > "${M}/.terraform/modules/modules.json"
  dead=(env HTTPS_PROXY=http://127.0.0.1:9 HTTP_PROXY=http://127.0.0.1:9 CHECKPOINT_DISABLE=1)
  if "${dead[@]}" tofu -chdir="${M}" init -backend=false -input=false >/dev/null 2>&1; then pass "init succeeds from the seeded cache (nested module included)"; else fail "init from the seeded cache failed"; fi
  if "${dead[@]}" tofu -chdir="${M}" init -backend=false -input=false -upgrade >/dev/null 2>&1; then fail "-upgrade should have needed the registry"; else pass "-upgrade needs the registry (so the installer drops it)"; fi
else
  echo "  skip  tofu not installed"
fi

echo "== 7. endpoint mode and the existing-endpoint list"
mode() { # <stored> <cluster applied: yes|no> <VPC_ID> <explicit flag value or ""> -> the mode. The phase is "in_progress" while it runs.
  bash -c "
    store='$1'; VPC_ID='$3'; VPC_ENDPOINTS='$4'; VPC_ENDPOINTS_EXPLICIT=false; [ -n '$4' ] && VPC_ENDPOINTS_EXPLICIT=true
    get_metadata() { case \$1 in eks_applied) [ '$2' = yes ] && echo true;; *) printf '%s' \"\${store}\";; esac; }
    set_metadata() { [ \$1 = vpc_endpoints_mode ] && store=\$2; return 0; }
    get_phase_status() { echo in_progress; }
    $(extract eks_cluster_exists airgap_endpoints_mode)
    m=\$(airgap_endpoints_mode 2>/dev/null); echo \"\${m}\"" 
}
[[ "$(mode '' no '' '')" == create ]] && pass "new VPC: create" || fail "new VPC mode"
[[ "$(mode '' no vpc-1 '')" == existing ]] && pass "BYO VPC: existing by default" || fail "byo default"
[[ "$(mode existing no vpc-1 create)" == create ]] && pass "before the cluster exists, --vpc-endpoints create replaces a stored 'existing'" || fail "stuck on existing"
[[ "$(mode existing yes vpc-1 create)" == existing ]] && pass "once the cluster exists the stored mode wins" || fail "mode flipped after the cluster"
[[ "$(mode create yes vpc-1 existing)" == create ]] && pass "an explicit flag cannot flip the mode of a running cluster (phase in_progress)" || fail "flipped"
[[ "$(mode existing no vpc-1 none)" == none ]] && pass "--vpc-endpoints none is accepted before the cluster exists" || fail "none mode"
[[ "$(mode create no '' '')" == create ]] && pass "a re-run without --vpc-id keeps the stored mode" || fail "re-run flipped the mode"

ex() { # <aws behaviour: ok|fail> -> output, rc
  bash -c "AWS_REGION=eu-central-1; CLUSTER_NAME=c1
    aws() { if [ '$1' = fail ]; then echo throttled >&2; return 1; fi; cat '${T}/eps.json'; }
    $(extract airgap_existing_endpoint_services); airgap_existing_endpoint_services vpc-1; echo rc=\$?" 2>/dev/null
}
cat > "${T}/eps.json" <<'JSON'
{"VpcEndpoints": [
 {"ServiceName":"com.amazonaws.eu-central-1.ssm","State":"available","VpcEndpointType":"Interface","PrivateDnsEnabled":true},
 {"ServiceName":"com.amazonaws.eu-central-1.sts","State":"available","VpcEndpointType":"Interface","PrivateDnsEnabled":false},
 {"ServiceName":"com.amazonaws.eu-central-1.kms","State":"failed","VpcEndpointType":"Interface","PrivateDnsEnabled":true},
 {"ServiceName":"com.amazonaws.eu-central-1.s3","State":"available","VpcEndpointType":"Gateway"},
 {"ServiceName":"com.amazonaws.eu-central-1.ec2","State":"available","VpcEndpointType":"Interface","PrivateDnsEnabled":true,"Tags":[{"Key":"project","Value":"c1"}]}
]}
JSON
out="$(ex ok)"; [[ "${out}" == '["s3", "ssm"]'$'\n'rc=0 ]] && pass "only working endpoints that this install did not create are listed" || fail "existing list: ${out}"
out="$(ex fail)"; [[ "${out}" == "rc=1" ]] && pass "a failed describe is an error, with no output" || fail "failed describe: ${out}"

echo
[[ "${fails}" == 0 ]] && echo "RESULT: all passed" || { echo "RESULT: ${fails} failed"; exit 1; }
