#!/usr/bin/env bash
# Vendors the surveyor chart (straiker-ai/surveyor, deploy/helm) into charts/platform-surveyor at a git ref;
# same idea as sync-pathfinder-chart.sh.
#
#   scripts/sync-surveyor-chart.sh <ref> [--app-version TAG] [--repo PATH]
#
# <ref> is a tag or branch of the surveyor repo (default app version: the ref when it is an onprem-vYYYY.M.D[.N] tag,
# else "unreleased", which makes the installer refuse to deploy it). Keeps templates/ and values.yaml; drops the
# per-environment values-*.yaml (Straiker's account IDs, buckets, caches) and the python chart tests, blanks the account
# IDs in values.yaml comments, renames the chart to platform-surveyor. The chart is already single-namespace capable
# (workerNamespace empty = release namespace). charts/platform-surveyor/values-onprem.yaml is hand-maintained and never
# overwritten.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SV_REPO="${SURVEYOR_REPO:-${HOME}/Desktop/Git_Repo/surveyor}"
ref=""; app_version=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) SV_REPO="$2"; shift 2 ;;
    --app-version) app_version="$2"; shift 2 ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    -*) echo "unknown argument: $1" >&2; exit 1 ;;
    *) ref="$1"; shift ;;
  esac
done
[[ -n "${ref}" ]] || { echo "usage: $0 <ref> [--app-version TAG] [--repo PATH]" >&2; exit 1; }
git -C "${SV_REPO}" rev-parse --verify --quiet "${ref}^{commit}" >/dev/null \
  || { echo "ref ${ref} not found in ${SV_REPO}" >&2; exit 1; }
if [[ -z "${app_version}" ]]; then
  if [[ "${ref}" =~ ^onprem-v[0-9]{4}\.[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then app_version="${ref}"; else app_version="unreleased"; fi
fi

src="deploy/helm"
dest="${REPO_ROOT}/charts/platform-surveyor"
tmp="$(mktemp -d)"
git -C "${SV_REPO}" archive "${ref}" "${src}" | tar -x -C "${tmp}"
mkdir -p "${dest}"
find "${dest}" -mindepth 1 -maxdepth 1 ! -name values-onprem.yaml -exec rm -rf {} +
cp -R "${tmp}/${src}/." "${dest}/"
# Drop the per-environment values files (Straiker's account IDs, buckets, caches) but keep our hand-maintained values-onprem.yaml
# (a plain values-*.yaml glob removed it too).
rm -rf "${dest}/tests"
find "${dest}" -maxdepth 1 -name 'values-*.yaml' ! -name values-onprem.yaml -delete
sha="$(git -C "${SV_REPO}" rev-parse --short "${ref}")"

python3 - "${dest}" "${app_version}" "${sha}" <<'PY'
import re, sys
dest, app, sha = sys.argv[1:]
m = re.fullmatch(r"onprem-v(\d{4})\.(\d+)\.(\d+)(?:\.(\d+))?", app)
chart_version = f"{m[1]}.{m[2]}.{int(m[3]) * 100 + int(m[4] or 0)}" if m else "0.1.0"
p = dest + "/Chart.yaml"
s = open(p).read()
s = re.sub(r"(?m)^name:.*$", "name: platform-surveyor", s, count=1)
s = re.sub(r"(?m)^version:.*$", f'version: "{chart_version}"\nappVersion: "{app}"', s, count=1)
open(p, "w").write(s.rstrip() + f"\n# vendored from straiker-ai/surveyor @ {sha} by scripts/sync-surveyor-chart.sh\n")
p = dest + "/values.yaml"
s = open(p).read()
s = re.sub(r"\b\d{12}\b", "<account>", s)
open(p, "w").write(s)
PY
rm -rf "${tmp}"
echo "synced surveyor @ ${ref} (${sha}), appVersion ${app_version} -> charts/platform-surveyor"
