#!/usr/bin/env bash
# Move one pin in versions.lock.md and the sentences and fallbacks that quote it.
#
#   ./scripts/bump-pin.sh crs v4.31.0
#   ./scripts/bump-pin.sh --files crs          # files that axis may change
#   ./scripts/bump-pin.sh --file-ok PATH       # exit 0 if a pin pull request may touch PATH
#
# Refuses a tag that is not the stable pattern for that axis, and a tag that
# is not newer than the pin (prints "nothing-to-bump" and exits 0).
# Env: BUMP_ROOT (tests point it at a fixture tree).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="${BUMP_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"

file_ok() {
  case "$1" in
    versions.lock.md|README.md|CHANGELOG.md|Cargo.lock|\
      docs/deploy.md|docs/crs-and-envoy-limits.md|\
      demo/scripts/install-envoy.sh|demo/scripts/install-crs.sh|\
      demo/scripts/install-libmodsecurity.sh|\
      scripts/install-libmodsecurity-ubuntu.sh|\
      crates/modsec-dm/Cargo.toml) return 0 ;;
    *) return 1 ;;
  esac
}

files_for() {
  case "$1" in
    envoy)
      printf '%s\n' versions.lock.md demo/scripts/install-envoy.sh README.md \
        docs/deploy.md docs/crs-and-envoy-limits.md CHANGELOG.md \
        crates/modsec-dm/Cargo.toml Cargo.lock
      ;;
    modsecurity)
      printf '%s\n' versions.lock.md demo/scripts/install-libmodsecurity.sh \
        scripts/install-libmodsecurity-ubuntu.sh README.md docs/deploy.md \
        docs/crs-and-envoy-limits.md CHANGELOG.md
      ;;
    crs)
      printf '%s\n' versions.lock.md demo/scripts/install-crs.sh README.md \
        docs/deploy.md docs/crs-and-envoy-limits.md CHANGELOG.md
      ;;
    *) echo "bump-pin: unknown axis '$1' (envoy|modsecurity|crs)" >&2; return 2 ;;
  esac
}

if [[ "${1:-}" == "--file-ok" ]]; then
  if file_ok "${2:-}"; then exit 0; fi
  exit 1
fi
if [[ "${1:-}" == "--files" ]]; then
  files_for "${2:-}"
  exit 0
fi

axis="${1:-}"
tag="${2:-}"
[[ -n "${axis}" && -n "${tag}" ]] || { echo "usage: bump-pin.sh <envoy|modsecurity|crs> <tag>" >&2; exit 2; }
"${SCRIPT_DIR}/stable-releases.sh" valid "${axis}" "${tag}" \
  || { echo "bump-pin: '${tag}' is not a stable ${axis} tag" >&2; exit 1; }

case "${axis}" in
  envoy) key=ENVOY_PIN; label="ENVOY_PIN" ;;
  modsecurity) key=MODSECURITY_PIN; label="MODSECURITY_PIN" ;;
  crs) key=CRS_TAG; label="CRS_TAG" ;;
  *) echo "bump-pin: unknown axis '${axis}'" >&2; exit 2 ;;
esac

lock="${ROOT}/versions.lock.md"
old="$(grep -E "^${key}=" "${lock}" | head -1 | cut -d= -f2 || true)"
[[ -n "${old}" ]] || { echo "bump-pin: no ${key}= in ${lock}" >&2; exit 1; }
if [[ "${tag}" == "${old}" || "$(printf '%s\n%s\n' "${tag}" "${old}" | sort -V | tail -1)" != "${tag}" ]]; then
  echo "nothing-to-bump ${key} ${old}"
  exit 0
fi

while IFS= read -r rel; do
  [[ -f "${ROOT}/${rel}" ]] || { echo "bump-pin: missing ${rel}" >&2; exit 1; }
done < <(files_for "${axis}")

python3 - "${ROOT}" "${axis}" "${old}" "${tag}" "${label}" <<'PY'
import pathlib, re, sys
root, axis, old, new, label = sys.argv[1:]
root = pathlib.Path(root)

def replace_tag(text, where):
    pattern = re.compile(re.escape(old) + r"(?![0-9])")
    count = len(pattern.findall(text))
    if count < 1:
        sys.exit(f"bump-pin: {old} not found in {where}")
    return pattern.sub(new, text), count

def write(rel, text):
    path = root / rel
    path.write_text(text)

lock_path = root / "versions.lock.md"
lock_text, _ = replace_tag(lock_path.read_text(), "versions.lock.md")
if axis == "envoy":
    if f"DYNAMIC_MODULES_SDK_REV={new}" not in lock_text or f"ENVOY_PIN={new}" not in lock_text:
        sys.exit("bump-pin: envoy bump did not move ENVOY_PIN and DYNAMIC_MODULES_SDK_REV together")
write("versions.lock.md", lock_text)

installs = {
    "envoy": ["demo/scripts/install-envoy.sh"],
    "modsecurity": [
        "demo/scripts/install-libmodsecurity.sh",
        "scripts/install-libmodsecurity-ubuntu.sh",
    ],
    "crs": ["demo/scripts/install-crs.sh"],
}[axis]
for rel in installs:
    text, _ = replace_tag((root / rel).read_text(), rel)
    write(rel, text)

for rel in ("README.md", "docs/deploy.md"):
    text, _ = replace_tag((root / rel).read_text(), rel)
    write(rel, text)

limits = (root / "docs/crs-and-envoy-limits.md").read_text().splitlines(keepends=True)
found = 0
pin_line = re.compile(re.escape(old) + r"(?![0-9])")
for i, line in enumerate(limits):
    if line.startswith("**Pins:**"):
        if not pin_line.search(line):
            sys.exit("bump-pin: current pin is not on the Pins line")
        limits[i] = pin_line.sub(new, line)
        found += 1
if found != 1:
    sys.exit(f"bump-pin: expected one Pins line, found {found}")
write("docs/crs-and-envoy-limits.md", "".join(limits))

if axis == "envoy":
    cargo = (root / "crates/modsec-dm/Cargo.toml").read_text()
    needle = f'tag = "{old}"'
    count = cargo.count(needle)
    if count != 2:
        sys.exit(f"bump-pin: expected 2 SDK tag pins in Cargo.toml, found {count}")
    write("crates/modsec-dm/Cargo.toml", cargo.replace(needle, f'tag = "{new}"'))

changelog = (root / "CHANGELOG.md").read_text()
bullet = (
    f"- **{label} `{new}`.** A green stable-candidate on both arches moved this pin.\n"
)
marker = "### Changed\n"
idx = changelog.find(marker)
if idx < 0:
    sys.exit("bump-pin: CHANGELOG.md has no ### Changed section")
end = changelog.find("\n## [", idx + 1)
section = changelog if end < 0 else changelog[:end]
if bullet not in section:
    insert_at = idx + len(marker)
    if changelog.startswith("\n", insert_at):
        insert_at += 1
    changelog = changelog[:insert_at] + bullet + changelog[insert_at:]
    write("CHANGELOG.md", changelog)
PY

echo "bump-pin: ${key} ${old} -> ${tag}" >&2
