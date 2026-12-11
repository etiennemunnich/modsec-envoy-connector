#!/usr/bin/env bash
# Open or update the pin pull request for a stable-candidate that already
# passed on both arches. Stdout is a short markdown note. A tag that is not
# newer than the pin prints "nothing-to-bump" details and does not push.
#
#   ./scripts/open-pin-pr.sh <axis> <tag> [issue-number]
#
# Requires GH_TOKEN, GITHUB_REPOSITORY, and a "## ✅" comment on the
# stable-candidate issue. Refuses to push without that recorded pass.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

axis="${1:-}"
tag="${2:-}"
issue="${3:-}"
[[ -n "${axis}" && -n "${tag}" ]] || { echo "usage: open-pin-pr.sh <axis> <tag> [issue]" >&2; exit 2; }
: "${GH_TOKEN:?}" "${GITHUB_REPOSITORY:?}"

cd "${ROOT}"
case "${axis}" in
  envoy) key=ENVOY_PIN ;;
  modsecurity) key=MODSECURITY_PIN ;;
  crs) key=CRS_TAG ;;
  *) echo "open-pin-pr: unknown axis '${axis}'" >&2; exit 2 ;;
esac
title="stable-candidate: ${axis} ${tag}"
branch="pin/${axis}-${tag}"
export TITLE="${title}"

if [[ -z "${issue}" ]]; then
  issue="$(gh issue list --repo "${GITHUB_REPOSITORY}" --state all --limit 20 \
    --search "\"${title}\" in:title" --json number,title \
    --jq '.[] | select(.title == env.TITLE) | .number' | head -1)"
fi
[[ "${issue}" =~ ^[0-9]+$ ]] || { echo "open-pin-pr: no issue for ${title}" >&2; exit 1; }
passed="$(gh issue view "${issue}" --repo "${GITHUB_REPOSITORY}" --json comments \
  --jq '[.comments[].body] | map(select(startswith("## ✅"))) | length')"
[[ "${passed}" -ge 1 ]] || { echo "open-pin-pr: ${title} has no passing result, not bumping" >&2; exit 1; }

# Commit on a pin branch from the current HEAD (the commit the candidate tested).
git checkout -B "${branch}"
out="$(./scripts/bump-pin.sh "${axis}" "${tag}")"
if [[ "${out}" == nothing-to-bump\ * ]]; then
  echo "${out}"
  exit 0
fi
if [[ "${axis}" == "envoy" ]]; then
  command -v cargo >/dev/null || { echo "open-pin-pr: cargo is required to move the Envoy SDK pin" >&2; exit 1; }
  cargo update -p envoy-proxy-dynamic-modules-rust-sdk
  grep -q "tag=${tag}#" Cargo.lock || { echo "open-pin-pr: Cargo.lock did not move to ${tag}" >&2; exit 1; }
fi

while IFS= read -r rel; do
  git add -- "${rel}"
done < <(./scripts/bump-pin.sh --files "${axis}")
leftover="$(git diff --name-only)"
[[ -z "${leftover}" ]] || { echo "open-pin-pr: changes outside the pin file list: ${leftover}" >&2; exit 1; }
staged="$(git diff --cached --name-only)"
[[ -n "${staged}" ]] || { echo "open-pin-pr: pin bump produced no commit" >&2; exit 1; }
while IFS= read -r rel; do
  ./scripts/bump-pin.sh --file-ok "${rel}" || { echo "open-pin-pr: refusing to commit ${rel}" >&2; exit 1; }
done <<<"${staged}"

git -c user.name="github-actions[bot]" \
  -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
  commit -s -m "$(printf '%s\n\n%s' \
    "chore: bump ${key} to ${tag}" \
    "stable-candidate passed on both arches. ci on the pull request is the gate.")"

git -c "http.extraheader=AUTHORIZATION: bearer ${GH_TOKEN}" \
  push --force origin "HEAD:refs/heads/${branch}"

body="$(mktemp)"
cat >"${body}" <<EOF
## Summary

\`${key}\` moves to \`${tag}\` because stable-candidate passed on both arches. The other axes stay at their pins.

## Test plan

- [x] stable-candidate passed (issue #${issue})
- [ ] \`ci-ok\` green on this pull request, both arches
- [x] Pin files only: \`versions.lock.md\`, the install-script fallback, and the sentences that quote the current pin

\`ci\` on this pull request is the gate. It squash-merges when \`ci-ok\` is green.

Closes #${issue}
EOF

if gh pr view "${branch}" --repo "${GITHUB_REPOSITORY}" --json url,state >"${body}.pr" 2>"${body}.err"; then
  url="$(gh pr view "${branch}" --repo "${GITHUB_REPOSITORY}" --json url,state --jq 'select(.state=="OPEN") | .url')"
  if [[ -z "${url}" ]]; then
    url="$(gh pr create --repo "${GITHUB_REPOSITORY}" --base main --head "${branch}" \
      --title "chore: bump ${key} to ${tag}" --body-file "${body}")"
  fi
else
  url="$(gh pr create --repo "${GITHUB_REPOSITORY}" --base main --head "${branch}" \
    --title "chore: bump ${key} to ${tag}" --body-file "${body}")"
fi
rm -f "${body}" "${body}.pr" "${body}.err"

gh workflow run ci.yml --repo "${GITHUB_REPOSITORY}" --ref "${branch}"
note="$(printf '### Pin pull request\n\nBoth architectures passed with `%s=%s`. Pin pull request: %s\n\n`ci` on that pull request is the gate. It squash-merges when `ci-ok` is green.\n' \
  "${key}" "${tag}" "${url}")"
gh issue comment "${issue}" --repo "${GITHUB_REPOSITORY}" --body "${note}"
printf '%s\n' "${note}"
