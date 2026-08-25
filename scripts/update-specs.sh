#!/usr/bin/env bash
#
# Install or refresh the completion-spec store that figless reads at runtime.
#
# Called by `figless update-specs`. Two modes:
#
#   no arguments   install the collection bundled inside Figless.app. No network,
#                  no node, no compilation — a straight copy of what shipped.
#   --rev / --latest
#                  fetch and rebuild from upstream. Needs node and a network
#                  connection, and is the only thing in figless that ever
#                  reaches out.
#
# The store lands in ~/.local/share/figless/specs and is swapped in atomically,
# so an interrupted update leaves the previous collection working.

set -euo pipefail

DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/figless"
STORE_DIR="${DATA_DIR}/specs"
REBUILD=0
BUILD_ARGS=()
FORCE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --rev) REBUILD=1; BUILD_ARGS+=(--rev "$2"); shift 2 ;;
    --latest) REBUILD=1; BUILD_ARGS+=(--latest); shift ;;
    --force|-f) FORCE=1; shift ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *) echo "update-specs: unknown argument '$1'" >&2; exit 2 ;;
  esac
done

die() { echo "update-specs: $*" >&2; exit 1; }

# Where a bundled copy lives, whether we are running from an installed app or
# from a checkout.
find_bundled() {
  local here script_dir
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  for here in \
    "${script_dir}/../specs" \
    "${script_dir}/../../Resources/specs" \
    "${script_dir}/../dist/specs" \
    "/Applications/Figless.app/Contents/Resources/specs" \
    "${HOME}/Applications/Figless.app/Contents/Resources/specs"
  do
    if [[ -f "${here}/index.json" ]]; then
      (cd "$here" && pwd)
      return 0
    fi
  done
  return 1
}

install_from() {
  local source="$1" origin="$2" count="an unknown number of"
  if command -v node >/dev/null 2>&1; then
    count="$(node -p "JSON.parse(require('fs').readFileSync('${source}/index.json','utf8')).completions.length" 2>/dev/null || echo "an unknown number of")"
  fi

  echo "==> installing ${count} specs from ${origin}"
  mkdir -p "$DATA_DIR"
  rm -rf "${STORE_DIR}.new"
  cp -R "$source" "${STORE_DIR}.new"

  # Swap in place: a reader that opens a spec during the update either sees the
  # old store or the new one, never a half-copied directory.
  if [[ -d "$STORE_DIR" ]]; then
    rm -rf "${STORE_DIR}.old"
    mv "$STORE_DIR" "${STORE_DIR}.old"
  fi
  mv "${STORE_DIR}.new" "$STORE_DIR"
  rm -rf "${STORE_DIR}.old"

  echo "==> spec store is at ${STORE_DIR}"
}

if [[ $REBUILD -eq 1 ]]; then
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  builder="${script_dir}/build-specs.sh"
  [[ -x "$builder" || -f "$builder" ]] || die "build-specs.sh is not available; rebuilding needs a figless checkout"
  command -v node >/dev/null 2>&1 || die "rebuilding specs needs node; omit --rev/--latest to install the bundled collection"

  work="${DATA_DIR}/upstream/autocomplete"
  out="${DATA_DIR}/build/specs"
  mkdir -p "$(dirname "$work")" "$(dirname "$out")"
  bash "$builder" --work "$work" --out "$out" "${BUILD_ARGS[@]}"
  install_from "$out" "upstream"
  exit 0
fi

if [[ -f "${STORE_DIR}/index.json" && $FORCE -eq 0 ]]; then
  echo "Specs are already installed at ${STORE_DIR}."
  if [[ -f "${STORE_DIR}/figless-store.json" ]]; then
    cat "${STORE_DIR}/figless-store.json"
  fi
  echo
  echo "Use --force to reinstall the bundled collection, or --latest to rebuild from upstream."
  exit 0
fi

if bundled="$(find_bundled)"; then
  install_from "$bundled" "the app bundle"
else
  die "no bundled specs found. Run scripts/build-specs.sh from a checkout, or reinstall figless."
fi
