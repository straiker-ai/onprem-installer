#!/usr/bin/env bash
# Vendors the Skywalker bridge chart (straiker-ai/skywalker, scout/bridge/deploy/helm/bridge) into
# charts/platform-bridge at a git ref; same idea as sync-pathfinder-chart.sh.
#
#   scripts/sync-bridge-chart.sh <ref> [--app-version TAG] [--repo PATH]
#
# <ref> is a tag or branch of the skywalker repo (default app version: the ref when it is an
# onprem-vYYYY.M.D[.N] / onprem-vX.Y.Z tag, else "unreleased", which makes the installer refuse to deploy it).
# Drops values/ (Straiker's per-environment SaaS values: account IDs, hosts, ARNs - never shipped),
# renames the chart to platform-bridge, and patches it for on-prem:
#   - values.yaml defaults naming Straiker's own ECR account and dev console URL are blanked;
#   - existingSecret: the installer creates the Secret (gateway client, console key), so no credentials sit
#     in the Helm release (the chart's own Secret is skipped).
# charts/platform-bridge/values-onprem.yaml is hand-maintained and never overwritten.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SW_REPO="${SKYWALKER_REPO:-${HOME}/Desktop/Git_Repo/skywalker}"
ref=""; app_version=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) SW_REPO="$2"; shift 2 ;;
    --app-version) app_version="$2"; shift 2 ;;
    -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
    -*) echo "unknown argument: $1" >&2; exit 1 ;;
    *) ref="$1"; shift ;;
  esac
done
[[ -n "${ref}" ]] || { echo "usage: $0 <ref> [--app-version TAG] [--repo PATH]" >&2; exit 1; }
git -C "${SW_REPO}" rev-parse --verify --quiet "${ref}^{commit}" >/dev/null \
  || { echo "ref ${ref} not found in ${SW_REPO}" >&2; exit 1; }
if [[ -z "${app_version}" ]]; then
  if [[ "${ref}" =~ ^onprem-v[0-9]+(\.[0-9]+)+$ ]]; then app_version="${ref}"; else app_version="unreleased"; fi
fi

src="scout/bridge/deploy/helm/bridge"
dest="${REPO_ROOT}/charts/platform-bridge"
tmp="$(mktemp -d)"
git -C "${SW_REPO}" archive "${ref}" "${src}" | tar -x -C "${tmp}"
mkdir -p "${dest}"
find "${dest}" -mindepth 1 -maxdepth 1 ! -name values-onprem.yaml -exec rm -rf {} +
cp -R "${tmp}/${src}/." "${dest}/"
rm -rf "${dest}/values"
sha="$(git -C "${SW_REPO}" rev-parse --short "${ref}")"

python3 - "${dest}" "${app_version}" "${sha}" <<'PY'
import re, sys
dest, app, sha = sys.argv[1:]
m = re.fullmatch(r"onprem-v(\d+)\.(\d+)\.(\d+)(?:\.(\d+))?", app)
chart_version = f"{m[1]}.{m[2]}.{int(m[3]) * 100 + int(m[4] or 0)}" if m else "0.1.0"

p = dest + "/Chart.yaml"
s = open(p).read()
s = re.sub(r"(?m)^name:.*$", "name: platform-bridge", s, count=1)
s = re.sub(r"(?m)^version:.*$", f'version: "{chart_version}"', s, count=1)
s = re.sub(r"(?m)^appVersion:.*\n", "", s)
s = re.sub(r"(?m)^(version:.*)$", rf'\1\nappVersion: "{app}"', s, count=1)
open(p, "w").write(s.rstrip() + f"\n# vendored from straiker-ai/skywalker @ {sha} by scripts/sync-bridge-chart.sh\n")

# values.yaml: no Straiker ECR account or dev console URL in the shipped defaults.
p = dest + "/values.yaml"
s = open(p).read()
s = re.sub(r"(?m)^(\s*registry:)\s*\d{12}\.dkr\.ecr\.[^\s]+$", r'\1 ""', s)
s = re.sub(r"(?m)^(\s*service:)\s*https://app\.dev\.straiker\.ai\s*$", r'\1 ""', s)
open(p, "w").write(s)

# existingSecret: skip the chart's Secret, point envFrom at the installer-created one.
p = dest + "/templates/05-secrets.yaml"
s = open(p).read()
open(p, "w").write("{{- if not .Values.straiker.bridge.existingSecret }}\n" + s.rstrip() + "\n{{- end }}\n")
p = dest + "/templates/02-deployment.yaml"
s = open(p).read()
old = "            - secretRef:\n                name: {{ include \"straiker.name\" . }}-secrets\n"
assert old in s, "02-deployment.yaml changed upstream: update the existingSecret patch"
s = s.replace(old, "            - secretRef:\n                name: {{ .Values.straiker.bridge.existingSecret | default (printf \"%s-secrets\" (include \"straiker.name\" .)) }}\n")
open(p, "w").write(s)
PY
rm -rf "${tmp}"
echo "synced bridge @ ${ref} (${sha}), appVersion ${app_version} -> charts/platform-bridge"
