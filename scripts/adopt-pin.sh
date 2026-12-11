#!/usr/bin/env bash
# Squash-merge a pin pull request after ci succeeded on that commit.
# main only accepts pull requests, so the pin lands here and not by a direct push.
#
#   HEAD_BRANCH=pin/crs-v4.31.0 HEAD_SHA=<sha> ./scripts/adopt-pin.sh
#   ./scripts/adopt-pin.sh --branch-ok pin/crs-v4.31.0
#
# The pull request may only touch the pin file list. Its lock line for that
# axis must be the tag in the branch name. A fork pull request is refused.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

branch_ok() {
  [[ "${1:-}" =~ ^pin/(envoy|modsecurity|crs)-v[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

if [[ "${1:-}" == "--branch-ok" ]]; then
  if branch_ok "${2:-}"; then exit 0; fi
  exit 1
fi

: "${HEAD_BRANCH:?}" "${HEAD_SHA:?}" "${GITHUB_REPOSITORY:?}" "${GH_TOKEN:?}"
branch_ok "${HEAD_BRANCH}" || { echo "adopt-pin: ${HEAD_BRANCH} is not a pin branch" >&2; exit 1; }

axis="${HEAD_BRANCH#pin/}"
axis="${axis%%-*}"
tag="${HEAD_BRANCH#pin/${axis}-}"
case "${axis}" in
  envoy) key=ENVOY_PIN ;;
  modsecurity) key=MODSECURITY_PIN ;;
  crs) key=CRS_TAG ;;
  *) echo "adopt-pin: unknown axis '${axis}'" >&2; exit 2 ;;
esac

"${SCRIPT_DIR}/stable-releases.sh" valid "${axis}" "${tag}" \
  || { echo "adopt-pin: ${tag} is not a stable ${axis} tag" >&2; exit 1; }

pr_json="$(gh pr list --repo "${GITHUB_REPOSITORY}" --head "${HEAD_BRANCH}" --state all \
  --json number,state,headRefOid,isCrossRepository)"
row="$(HEAD_SHA="${HEAD_SHA}" python3 -c '
import json, os, sys
want = os.environ["HEAD_SHA"]
items = json.load(sys.stdin)
match = [i for i in items if i.get("headRefOid") == want]
if not match:
    sys.exit(0)
item = match[0]
print(item["number"], item.get("state") or "", "true" if item.get("isCrossRepository") else "false")
' <<<"${pr_json}")"
[[ -n "${row}" ]] || { echo "adopt-pin: no pull request for ${HEAD_BRANCH} at ${HEAD_SHA}" >&2; exit 1; }
number="${row%% *}"
rest="${row#* }"
state="${rest%% *}"
cross="${rest#* }"
[[ "${number}" =~ ^[0-9]+$ ]] || { echo "adopt-pin: bad pull request row '${row}'" >&2; exit 1; }
if [[ "${state}" == "MERGED" ]]; then
  echo "adopt-pin: #${number} already merged"
  exit 0
fi
[[ "${state}" == "OPEN" ]] || { echo "adopt-pin: #${number} is ${state}" >&2; exit 1; }
[[ "${cross}" == "false" ]] || { echo "adopt-pin: #${number} is from a fork" >&2; exit 1; }

while IFS= read -r rel; do
  [[ -n "${rel}" ]] || continue
  "${SCRIPT_DIR}/bump-pin.sh" --file-ok "${rel}" \
    || { echo "adopt-pin: #${number} touches ${rel}" >&2; exit 1; }
done < <(gh pr diff "${number}" --repo "${GITHUB_REPOSITORY}" --name-only)
names="$(gh pr diff "${number}" --repo "${GITHUB_REPOSITORY}" --name-only)"
[[ -n "${names}" ]] || { echo "adopt-pin: #${number} has an empty diff" >&2; exit 1; }

lock="$(gh api -H "Accept: application/vnd.github.raw" \
  "repos/${GITHUB_REPOSITORY}/contents/versions.lock.md?ref=${HEAD_SHA}")"
grep -q "^${key}=${tag}$" <<<"${lock}" \
  || { echo "adopt-pin: ${HEAD_SHA} does not set ${key}=${tag}" >&2; exit 1; }
if [[ "${axis}" == "envoy" ]]; then
  grep -q "^DYNAMIC_MODULES_SDK_REV=${tag}$" <<<"${lock}" \
    || { echo "adopt-pin: ${HEAD_SHA} does not set DYNAMIC_MODULES_SDK_REV=${tag}" >&2; exit 1; }
fi

gh pr merge "${number}" --repo "${GITHUB_REPOSITORY}" --squash
echo "adopt-pin: squash-merged #${number} (${key}=${tag})"
