#!/usr/bin/env bash
#
# Build the upstream completion-spec collection into a local store.
#
# This is a build-time step: it needs node and a network connection, and its
# output is what gets bundled into Figless.app. Running figless never invokes
# this — the app only ever reads the compiled store off disk.
#
# usage: build-specs.sh [--rev <ref>] [--latest] [--out <dir>] [--work <dir>]

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PIN_FILE="${REPO_ROOT}/specs/upstream.json"
OUT_DIR="${REPO_ROOT}/dist/specs"
WORK_DIR="${REPO_ROOT}/.upstream/withfig-autocomplete"
REV=""
USE_LATEST=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --rev) REV="$2"; shift 2 ;;
    --latest) USE_LATEST=1; shift ;;
    --out) OUT_DIR="$2"; shift 2 ;;
    --work) WORK_DIR="$2"; shift 2 ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) echo "build-specs: unknown argument '$1'" >&2; exit 2 ;;
  esac
done

die() { echo "build-specs: $*" >&2; exit 1; }

command -v node >/dev/null 2>&1 || die "node is required to build specs"
command -v git  >/dev/null 2>&1 || die "git is required to build specs"

json_field() {
  node -e "process.stdout.write(String(JSON.parse(require('fs').readFileSync('$1','utf8'))['$2'] ?? ''))"
}

REPO_URL="$(json_field "$PIN_FILE" repository)"
[[ -n "$REV" ]] || REV="$(json_field "$PIN_FILE" revision)"
EXPECTED_COUNT="$(json_field "$PIN_FILE" specCount)"

echo "==> upstream ${REPO_URL}"

if [[ ! -d "${WORK_DIR}/.git" ]]; then
  echo "==> cloning into ${WORK_DIR}"
  mkdir -p "$(dirname "$WORK_DIR")"
  git clone --filter=blob:none "$REPO_URL" "$WORK_DIR"
fi

git -C "$WORK_DIR" fetch --quiet origin

if [[ $USE_LATEST -eq 1 ]]; then
  REV="$(git -C "$WORK_DIR" rev-parse origin/HEAD)"
  echo "==> --latest resolved to ${REV}"
fi

echo "==> checking out ${REV}"
git -C "$WORK_DIR" checkout --quiet --detach "$REV"
RESOLVED_REV="$(git -C "$WORK_DIR" rev-parse HEAD)"
UPSTREAM_VERSION="$(node -p "require('${WORK_DIR}/package.json').version")"

echo "==> installing build dependencies"
# --ignore-scripts: the spec collection's dependencies have no legitimate need
# to run install hooks here, and this is the one place figless executes third
# party code at build time.
if command -v pnpm >/dev/null 2>&1; then
  (cd "$WORK_DIR" && pnpm install --ignore-scripts --silent)
else
  (cd "$WORK_DIR" && npm install --ignore-scripts --no-audit --no-fund --silent)
fi

echo "==> compiling specs"
(cd "$WORK_DIR" && npx --yes @withfig/autocomplete-tools compile)

BUILD_DIR="${WORK_DIR}/build"
[[ -f "${BUILD_DIR}/index.json" ]] || die "compile produced no index.json"

ACTUAL_COUNT="$(node -p "JSON.parse(require('fs').readFileSync('${BUILD_DIR}/index.json','utf8')).completions.length")"
echo "==> built ${ACTUAL_COUNT} specs (upstream ${UPSTREAM_VERSION})"

# A sharp drop means the compile half-failed. Installing that would silently
# take away most of the command support, so refuse instead.
if [[ -n "$EXPECTED_COUNT" ]] && (( ACTUAL_COUNT * 2 < EXPECTED_COUNT )); then
  die "only ${ACTUAL_COUNT} specs built, expected around ${EXPECTED_COUNT}; refusing to install"
fi

echo "==> installing into ${OUT_DIR}"
rm -rf "${OUT_DIR}.new"
mkdir -p "$(dirname "$OUT_DIR")"
cp -R "$BUILD_DIR" "${OUT_DIR}.new"

node - "$OUT_DIR.new" "$RESOLVED_REV" "$UPSTREAM_VERSION" "$ACTUAL_COUNT" <<'NODE'
const fs = require("fs");
const [dir, revision, version, specCount] = process.argv.slice(2);
fs.writeFileSync(
  `${dir}/figless-store.json`,
  JSON.stringify(
    { revision, version, installedAt: new Date().toISOString(), specCount: Number(specCount) },
    null,
    2
  ) + "\n"
);
NODE

rm -rf "$OUT_DIR"
mv "${OUT_DIR}.new" "$OUT_DIR"

if [[ "$REV" != "$(json_field "$PIN_FILE" revision)" ]]; then
  echo "==> updating the pin in ${PIN_FILE}"
  node - "$PIN_FILE" "$RESOLVED_REV" "$UPSTREAM_VERSION" "$ACTUAL_COUNT" <<'NODE'
const fs = require("fs");
const [file, revision, version, specCount] = process.argv.slice(2);
const pin = JSON.parse(fs.readFileSync(file, "utf8"));
pin.revision = revision;
pin.version = version;
pin.specCount = Number(specCount);
fs.writeFileSync(file, JSON.stringify(pin, null, 2) + "\n");
NODE
fi

echo "==> done: ${OUT_DIR}"
