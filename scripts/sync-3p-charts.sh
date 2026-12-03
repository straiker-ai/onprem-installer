#!/usr/bin/env bash
# Vendors the 3rd-party charts of straiker-ai/pathfinder (3rd-party/ingest-api and 3rd-party/agent-scanner,
# deploy/helm/<name>) into charts/platform-ingest-api and charts/platform-agent-scanner at a git ref; same idea as
# sync-pathfinder-chart.sh.
#
#   scripts/sync-3p-charts.sh <ref> [--app-version TAG] [--repo PATH] [chart ...]     (default: both)
#
# <ref> is a tag or branch of the pathfinder repo (default app version: the ref when it is an onprem-vYYYY.M.D[.N] tag, else
# "unreleased", which makes the installer refuse to deploy it). Per chart: drops values/ (Straiker's per-environment SaaS
# values: account IDs, hosts, ARNs - never shipped), blanks Straiker's ECR account in values.yaml, renames the chart to
# platform-<name>, and patches the templates for on-prem: existingSecret (the installer creates the Secret from platform
# secrets, so no credentials sit in the Helm release; the chart's own Secret is skipped).
# charts/platform-<name>/values-onprem.yaml is hand-maintained and never overwritten.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PF_REPO="${PATHFINDER_REPO:-${HOME}/Desktop/Git_Repo/pathfinder}"
ref=""; app_version=""; charts=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) PF_REPO="$2"; shift 2 ;;
    --app-version) app_version="$2"; shift 2 ;;
    -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
    -*) echo "unknown argument: $1" >&2; exit 1 ;;
    ingest-api|agent-scanner) charts+=("$1"); shift ;;
    *) ref="$1"; shift ;;
  esac
done
[[ -n "${ref}" ]] || { echo "usage: $0 <ref> [--app-version TAG] [--repo PATH] [ingest-api|agent-scanner ...]" >&2; exit 1; }
[[ ${#charts[@]} -gt 0 ]] || charts=(ingest-api agent-scanner)
git -C "${PF_REPO}" rev-parse --verify --quiet "${ref}^{commit}" >/dev/null \
  || { echo "ref ${ref} not found in ${PF_REPO}" >&2; exit 1; }
if [[ -z "${app_version}" ]]; then
  if [[ "${ref}" =~ ^onprem-v[0-9]{4}\.[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then app_version="${ref}"; else app_version="unreleased"; fi
fi
sha="$(git -C "${PF_REPO}" rev-parse --short "${ref}")"

for name in "${charts[@]}"; do
  case "${name}" in
    ingest-api) values_key="ingestapi" ;;
    agent-scanner) values_key="agentscanner" ;;
  esac
  src="3rd-party/${name}/deploy/helm/${name}"
  dest="${REPO_ROOT}/charts/platform-${name}"
  tmp="$(mktemp -d)"
  git -C "${PF_REPO}" archive "${ref}" "${src}" | tar -x -C "${tmp}"
  mkdir -p "${dest}"
  find "${dest}" -mindepth 1 -maxdepth 1 ! -name values-onprem.yaml -exec rm -rf {} +
  cp -R "${tmp}/${src}/." "${dest}/"
  rm -rf "${dest}/values"
  python3 - "${dest}" "${name}" "${values_key}" "${app_version}" "${sha}" <<'PY'
import re, sys
dest, name, key, app, sha = sys.argv[1:]
m = re.fullmatch(r"onprem-v(\d{4})\.(\d+)\.(\d+)(?:\.(\d+))?", app)
chart_version = f"{m[1]}.{m[2]}.{int(m[3]) * 100 + int(m[4] or 0)}" if m else "0.1.0"
p = dest + "/Chart.yaml"
s = open(p).read()
s = re.sub(r"(?m)^name:.*$", f"name: platform-{name}", s, count=1)
s = re.sub(r"(?m)^version:.*$", f'version: "{chart_version}"', s, count=1)
s = re.sub(r"(?m)^appVersion:.*\n", "", s)
s = re.sub(r"(?m)^(version:.*)$", rf'\1\nappVersion: "{app}"', s, count=1)
s = re.sub(r"(?m)^icon:.*$", "", s)
open(p, "w").write(s.rstrip() + f"\n# vendored from straiker-ai/pathfinder @ {sha} by scripts/sync-3p-charts.sh\n")
# No Straiker ECR account in the shipped defaults.
p = dest + "/values.yaml"
s = open(p).read()
s = re.sub(r"(?m)^(\s*registry:)\s*\d{12}\.dkr\.ecr\.[^\s]+$", r'\1 ""', s)
open(p, "w").write(s)
# existingSecret: skip the chart's Secret, point every envFrom at the installer-created one.
ref_old = 'name: {{ include "straiker.name" . }}-secrets'
ref_new = 'name: {{ .Values.straiker.%s.existingSecret | default (printf "%%s-secrets" (include "straiker.name" .)) }}' % key
import glob
n = 0
for f in glob.glob(dest + "/templates/02-*.yaml"):
    s = open(f).read()
    if "secretRef:" in s and ref_old in s:
        n += s.count(ref_old)
        open(f, "w").write(s.replace(ref_old, ref_new))
assert n >= 2, f"{name}: the secretRef names changed upstream: update the existingSecret patch"
p = dest + "/templates/05-secrets.yaml"
s = open(p).read()
open(p, "w").write("{{- if not .Values.straiker.%s.existingSecret }}\n" % key + s.rstrip() + "\n{{- end }}\n")
PY
  rm -rf "${tmp}"
  echo "synced ${name} @ ${ref} (${sha}), appVersion ${app_version} -> charts/platform-${name}"
done
