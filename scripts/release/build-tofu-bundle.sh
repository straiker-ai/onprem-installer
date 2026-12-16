#!/usr/bin/env bash
# Builds the offline OpenTofu bundle an air-gapped install runs from (install-straiker.sh --airgapped): the tofu binary, a provider
# filesystem mirror, and each Terraform unit's module cache and provider lock. Run it on a machine WITH internet (the publisher).
#
#   scripts/release/build-tofu-bundle.sh --output <dir> [--platforms linux_amd64,linux_arm64,darwin_arm64] [--tofu-version 1.11.6]
#
# Needs: tofu, jq, curl, unzip, tar (and sha256sum or shasum). It downloads providers and modules from the OpenTofu registry and
# GitHub, and the tofu binaries from GitHub releases (checked against the release's SHA256SUMS).
#
# Layout written to <dir> (read by install-straiker.sh airgap_*; pulled to ${RELEASE_DIR}/tofu by straiker-release.sh pull):
#   manifest.json                     tofu version, platforms, units, providers
#   bin/<os>_<arch>/tofu              OpenTofu binary per platform
#   providers/                        filesystem mirror (tofu providers mirror), every unit's providers on every platform
#   modules/<unit>/                   each unit's .terraform/modules (modules.json + sources); <unit> = aws-eks, aws-data, ...
#   locks/<unit>.terraform.lock.hcl   provider lock per unit (zh: hashes of the mirrored zips, all platforms)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
INSTALLER_SH="${REPO_ROOT}/scripts/install-straiker.sh"

OUT=""
PLATFORMS="linux_amd64,linux_arm64,darwin_arm64,darwin_amd64"
TOFU_VERSION="$(sed -n 's/^TOFU_VERSION="\(.*\)"$/\1/p' "${INSTALLER_SH}" | head -1)"
# The units install-straiker.sh runs `tofu init` in (EKS_DIR, DATA_DIR ...): one directory each under terraform/aws.
UNITS="tfbe eks artifacts data edge dns observability"

usage() { sed -n 2,19p "$0" | sed 's/^# \{0,1\}//'; }
log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() { echo "ERROR: $*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --output) OUT="${2:-}"; shift 2 ;;
    --platforms) PLATFORMS="${2:-}"; shift 2 ;;
    --tofu-version) TOFU_VERSION="${2:-}"; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) die "unknown option '$1'" ;;
  esac
done
[[ -n "${OUT}" ]] || die "--output <dir> is required."
[[ -n "${TOFU_VERSION}" ]] || die "could not read TOFU_VERSION from ${INSTALLER_SH}; pass --tofu-version."
for c in tofu jq curl unzip tar; do command -v "${c}" >/dev/null 2>&1 || die "'${c}' is required."; done
sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

have_ver="$(tofu version -json 2>/dev/null | jq -r '.terraform_version // empty' || true)"
if [[ -n "${have_ver}" && "${have_ver}" != "${TOFU_VERSION}" ]]; then
  echo "WARNING: this machine's tofu is ${have_ver}, the bundle ships ${TOFU_VERSION}. Modules, mirrors and locks are written by ${have_ver}; use ${TOFU_VERSION} to build for it exactly." >&2
fi

OUT="$(mkdir -p "${OUT}" && cd "${OUT}" && pwd)"
rm -rf "${OUT:?}/providers" "${OUT:?}/modules" "${OUT:?}/locks" "${OUT:?}/bin" "${OUT:?}/manifest.json"
mkdir -p "${OUT}/providers" "${OUT}/modules" "${OUT}/locks" "${OUT}/bin"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

plat_args=()
IFS=',' read -r -a plats <<<"${PLATFORMS}"
for p in "${plats[@]}"; do plat_args+=("-platform=${p}"); done

# ---------------------------------------------------------------- providers, modules, locks per unit
for d in "${REPO_ROOT}"/terraform/aws/*/; do
  d="$(basename "${d}")"
  ls "${REPO_ROOT}/terraform/aws/${d}"/*.tf >/dev/null 2>&1 || continue
  [[ " ${UNITS} " == *" ${d} "* ]] || echo "WARNING: terraform/aws/${d} is not in UNITS: an air-gapped install of it would fail at init. Add it to UNITS if the installer runs tofu there." >&2
done
for u in ${UNITS}; do
  src="${REPO_ROOT}/terraform/aws/${u}"
  [[ -d "${src}" ]] || die "terraform/aws/${u} not found."
  dir="${WORK}/aws-${u}"
  mkdir -p "${dir}"
  cp -f "${src}"/*.tf "${dir}/"
  cp -f "${src}"/*.json "${dir}/" 2>/dev/null || true
  log "unit aws-${u}: init (providers and modules from the registry)"
  tofu -chdir="${dir}" init -backend=false -input=false >/dev/null
  log "unit aws-${u}: mirror providers for ${PLATFORMS}"
  tofu -chdir="${dir}" providers mirror "${plat_args[@]}" "${OUT}/providers" >/dev/null
  if [[ -d "${dir}/.terraform/modules" && -s "${dir}/.terraform/modules/modules.json" ]]; then
    cp -R "${dir}/.terraform/modules" "${OUT}/modules/aws-${u}"
  fi
  # Lock from the mirror itself, so its hashes match the zips an offline init installs, on every platform.
  rm -f "${dir}/.terraform.lock.hcl"
  tofu -chdir="${dir}" providers lock -fs-mirror="${OUT}/providers" "${plat_args[@]}" >/dev/null
  cp "${dir}/.terraform.lock.hcl" "${OUT}/locks/aws-${u}.terraform.lock.hcl"
done

# ---------------------------------------------------------------- tofu binaries
base="https://github.com/opentofu/opentofu/releases/download/v${TOFU_VERSION}"
sums="${WORK}/SHA256SUMS"
curl -fsSL --retry 3 -o "${sums}" "${base}/tofu_${TOFU_VERSION}_SHA256SUMS"
for p in "${plats[@]}"; do
  zip="tofu_${TOFU_VERSION}_${p}.zip"
  log "tofu ${TOFU_VERSION} ${p}"
  curl -fsSL --retry 3 -o "${WORK}/${zip}" "${base}/${zip}"
  want="$(awk -v f="${zip}" '$2 == f {print $1}' "${sums}")"
  [[ -n "${want}" && "$(sha256_of "${WORK}/${zip}")" == "${want}" ]] || die "${zip} does not match the release's SHA256SUMS."
  mkdir -p "${OUT}/bin/${p}"
  unzip -p "${WORK}/${zip}" tofu > "${OUT}/bin/${p}/tofu"
  chmod +x "${OUT}/bin/${p}/tofu"
done

# ---------------------------------------------------------------- manifest
providers_json="$(cd "${OUT}/providers" && find . -name 'terraform-provider-*.zip' | sed 's|^\./||' | sort | jq -R -s 'split("\n") | map(select(length > 0))')"
units_json="$(printf 'aws-%s\n' ${UNITS} | jq -R -s 'split("\n") | map(select(length > 0))')"
jq -n --arg v "${TOFU_VERSION}" --arg p "${PLATFORMS}" --argjson prov "${providers_json}" --argjson units "${units_json}" \
  '{tofuVersion: $v, platforms: ($p | split(",")), units: $units, providers: $prov, createdAt: (now | todate)}' > "${OUT}/manifest.json"
# Every unit must have a lock, and every module cache must carry its modules.json: the installer relies on both.
for u in ${UNITS}; do [[ -s "${OUT}/locks/aws-${u}.terraform.lock.hcl" ]] || die "no lock for aws-${u}."; done
log "bundle written to ${OUT} ($(du -sh "${OUT}" | cut -f1)); $(jq '.providers | length' "${OUT}/manifest.json") provider packages, $(ls "${OUT}/modules" | wc -l | tr -d ' ') unit module caches."
