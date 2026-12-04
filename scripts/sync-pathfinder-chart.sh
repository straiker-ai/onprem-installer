#!/usr/bin/env bash
# Vendors the pathfinder chart (straiker-ai/pathfinder, pathfinder/deploy/helm/pathfinder) into
# charts/platform-pathfinder at a git ref; same idea as sync-api-gateway-chart.sh.
#
#   scripts/sync-pathfinder-chart.sh <ref> [--app-version TAG] [--repo PATH]
#
# <ref> is a tag or branch of the pathfinder repo (default app version: the ref when it is an
# onprem-vYYYY.M.D[.N] tag, else "unreleased", which makes the installer refuse to deploy it).
# Drops values/ (Straiker's per-environment SaaS values: account IDs, hosts, ARNs - never shipped),
# renames the chart to platform-pathfinder, and patches the templates for on-prem:
#   - s2s.gatewayUrl / s2s.compassUrl become values (hard-coded to api-gateway.public in SaaS; an
#     empty compassUrl is allowed: compass is not deployed on-prem);
#   - values.yaml defaults that name Straiker's own GCP project/pool and ECR account are blanked;
#   - values.yaml defaults naming Straiker's own GCP project, workload identity pool and ECR account are blanked;
#   - existingSecret: the installer creates the Secret from platform secrets, so no credentials sit
#     in the Helm release (the chart's own Secret is skipped).
# charts/platform-pathfinder/values-onprem.yaml is hand-maintained and never overwritten.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PF_REPO="${PATHFINDER_REPO:-${HOME}/Desktop/Git_Repo/pathfinder}"
ref=""; app_version=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) PF_REPO="$2"; shift 2 ;;
    --app-version) app_version="$2"; shift 2 ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    -*) echo "unknown argument: $1" >&2; exit 1 ;;
    *) ref="$1"; shift ;;
  esac
done
[[ -n "${ref}" ]] || { echo "usage: $0 <ref> [--app-version TAG] [--repo PATH]" >&2; exit 1; }
git -C "${PF_REPO}" rev-parse --verify --quiet "${ref}^{commit}" >/dev/null \
  || { echo "ref ${ref} not found in ${PF_REPO}" >&2; exit 1; }
if [[ -z "${app_version}" ]]; then
  if [[ "${ref}" =~ ^onprem-v[0-9]{4}\.[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then app_version="${ref}"; else app_version="unreleased"; fi
fi

src="pathfinder/deploy/helm/pathfinder"
dest="${REPO_ROOT}/charts/platform-pathfinder"
tmp="$(mktemp -d)"
git -C "${PF_REPO}" archive "${ref}" "${src}" | tar -x -C "${tmp}"
mkdir -p "${dest}"
find "${dest}" -mindepth 1 -maxdepth 1 ! -name values-onprem.yaml -exec rm -rf {} +
cp -R "${tmp}/${src}/." "${dest}/"
rm -rf "${dest}/values"
sha="$(git -C "${PF_REPO}" rev-parse --short "${ref}")"

python3 - "${dest}" "${app_version}" "${sha}" <<'PY'
import re, sys
dest, app, sha = sys.argv[1:]
m = re.fullmatch(r"onprem-v(\d{4})\.(\d+)\.(\d+)(?:\.(\d+))?", app)
chart_version = f"{m[1]}.{m[2]}.{int(m[3]) * 100 + int(m[4] or 0)}" if m else "0.1.0"

p = dest + "/Chart.yaml"
s = open(p).read()
s = re.sub(r"(?m)^name:.*$", "name: platform-pathfinder", s, count=1)
s = re.sub(r"(?m)^version:.*$", f'version: "{chart_version}"', s, count=1)
s = re.sub(r"(?m)^appVersion:.*\n", "", s)
s = re.sub(r"(?m)^(version:.*)$", rf'\1\nappVersion: "{app}"', s, count=1)
s = re.sub(r"(?m)^icon:.*$", "", s)   # the upstream icon URL is a private repo asset
open(p, "w").write(s.rstrip() + f"\n# vendored from straiker-ai/pathfinder @ {sha} by scripts/sync-pathfinder-chart.sh\n")

# values.yaml: no Straiker GCP project, workload identity pool or ECR account in the shipped defaults.
p = dest + "/values.yaml"
s = open(p).read()
s = re.sub(r"(?m)^(\s*projectId:).*$", r'\1 ""', s)
s = re.sub(r"(?m)^(\s*gcpSATokenAudience:).*$", r'\1 ""', s)
s = re.sub(r"(?m)^(\s*registry:)\s*\d{12}\.dkr\.ecr\.[^\s]+$", r'\1 ""', s)
open(p, "w").write(s)

# s2s gateway/compass URLs as values.
p = dest + "/templates/04-config.yaml"
s = open(p).read()
gw_old = "      gatewayUrl: http://api-gateway.public:443\n"
cp_old = "      compassUrl: http://api-gateway.public:443/internal/compass/v1\n"
assert gw_old in s and cp_old in s, "04-config.yaml changed upstream: update the s2s patch"
s = s.replace(gw_old, '      gatewayUrl: {{ if hasKey .Values.straiker.pathfinder.s2s "gatewayUrl" }}{{ .Values.straiker.pathfinder.s2s.gatewayUrl }}{{ else }}http://api-gateway.public:443{{ end }}\n')
s = s.replace(cp_old, '      compassUrl: {{ if hasKey .Values.straiker.pathfinder.s2s "compassUrl" }}{{ .Values.straiker.pathfinder.s2s.compassUrl | quote }}{{ else }}http://api-gateway.public:443/internal/compass/v1{{ end }}\n')
open(p, "w").write(s)

# existingSecret: skip the chart's Secret, point envFrom at the installer-created one.
p = dest + "/templates/05-secrets.yaml"
s = open(p).read()
open(p, "w").write("{{- if not .Values.straiker.pathfinder.existingSecret }}\n" + s.rstrip() + "\n{{- end }}\n")
p = dest + "/templates/02-deployment.yaml"
s = open(p).read()
old = "            - secretRef:\n                name: {{ include \"straiker.name\" . }}-secrets\n"
assert old in s, "02-deployment.yaml changed upstream: update the existingSecret patch"
s = s.replace(old, "            - secretRef:\n                name: {{ .Values.straiker.pathfinder.existingSecret | default (printf \"%s-secrets\" (include \"straiker.name\" .)) }}\n")
open(p, "w").write(s)
PY
rm -rf "${tmp}"
echo "synced pathfinder @ ${ref} (${sha}), appVersion ${app_version} -> charts/platform-pathfinder"
