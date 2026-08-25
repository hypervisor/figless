#!/usr/bin/env bash
#
# Build Figless.app.
#
# Assembles the bundle by hand rather than through Xcode: the app is one
# executable plus a directory of resources, and a project file would only add
# something else to keep in sync.
#
# usage: build.sh [--debug] [--skip-ui] [--skip-specs] [--universal]

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${REPO_ROOT}/out"
APP="${OUT_DIR}/Figless.app"
CONFIGURATION=release
SKIP_UI=0
SKIP_SPECS=0
UNIVERSAL=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --debug) CONFIGURATION=debug; shift ;;
    --skip-ui) SKIP_UI=1; shift ;;
    --skip-specs) SKIP_SPECS=1; shift ;;
    --universal) UNIVERSAL=1; shift ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) echo "build: unknown argument '$1'" >&2; exit 2 ;;
  esac
done

die() { echo "build: $*" >&2; exit 1; }

# Is this spec store actually usable?
#
# `index.json` is generated from the upstream source tree, so build-specs.sh
# writes it whether or not a single spec compiled. Its presence says nothing
# about whether anything can complete, and a store with an index and no specs
# behind it produces a popup that comes up empty. Only the files answer this.
specs_usable() {
  local dir="$1"
  [[ -f "${dir}/index.json" ]] || return 1
  # The store's own entry point and the dynamic/ generator runtime are not
  # specs. -quit stops at the first real one, so this stays cheap.
  local found
  found="$(find "$dir" -name '*.js' \
    ! -path "${dir}/index.js" ! -path "${dir}/dynamic/*" -print -quit 2>/dev/null)"
  [[ -n "$found" ]]
}

cd "$REPO_ROOT"

# --- the popup UI -----------------------------------------------------------

if [[ $SKIP_UI -eq 0 ]]; then
  command -v pnpm >/dev/null 2>&1 || die "pnpm is required to build the popup UI"
  echo "==> building the autocomplete UI"
  pnpm install --frozen-lockfile --silent 2>/dev/null || pnpm install --silent
  pnpm run build
fi
[[ -f "${REPO_ROOT}/packages/autocomplete/dist/index.html" ]] \
  || die "the popup UI is not built (packages/autocomplete/dist/index.html is missing)"

# --- the completion specs ---------------------------------------------------

if [[ $SKIP_SPECS -eq 0 ]]; then
  if specs_usable "${REPO_ROOT}/dist/specs"; then
    echo "==> completion specs already built"
  else
    if [[ -e "${REPO_ROOT}/dist/specs" ]]; then
      # Checking only for index.json here is what let an empty store survive
      # every rebuild and every reinstall.
      echo "==> dist/specs holds no specs; rebuilding it"
      rm -rf "${REPO_ROOT}/dist/specs"
    else
      echo "==> building the completion specs"
    fi
    bash "${REPO_ROOT}/scripts/build-specs.sh"
  fi
fi

# --- the host ---------------------------------------------------------------

echo "==> building the host (${CONFIGURATION})"
SWIFT_FLAGS=(--configuration "$CONFIGURATION" --package-path host)
if [[ $UNIVERSAL -eq 1 ]]; then
  SWIFT_FLAGS+=(--arch arm64 --arch x86_64)
fi
swift build "${SWIFT_FLAGS[@]}"

BIN_DIR="$(swift build "${SWIFT_FLAGS[@]}" --show-bin-path)"

# --- assemble ---------------------------------------------------------------

echo "==> assembling ${APP}"
rm -rf "$APP"
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources"

cp "${BIN_DIR}/figless-app" "${APP}/Contents/MacOS/Figless"
# The CLI goes in Helpers, not MacOS: the volume is case-insensitive by default,
# so `figless` next to `Figless` is the same file and one silently replaces the
# other.
mkdir -p "${APP}/Contents/Helpers"
cp "${BIN_DIR}/figless" "${APP}/Contents/Helpers/figless"

cp -R "${REPO_ROOT}/packages/autocomplete/dist" "${APP}/Contents/Resources/autocomplete"
cp -R "${REPO_ROOT}/assets/icons" "${APP}/Contents/Resources/icons"
mkdir -p "${APP}/Contents/Resources/shell" "${APP}/Contents/Resources/scripts"
cp "${REPO_ROOT}/shell/figless.zsh" "${APP}/Contents/Resources/shell/"
cp "${REPO_ROOT}/scripts/update-specs.sh" "${REPO_ROOT}/scripts/build-specs.sh" \
   "${APP}/Contents/Resources/scripts/"
cp "${REPO_ROOT}/specs/upstream.json" "${APP}/Contents/Resources/scripts/../"

if specs_usable "${REPO_ROOT}/dist/specs"; then
  cp -R "${REPO_ROOT}/dist/specs" "${APP}/Contents/Resources/specs"
elif [[ -f "${REPO_ROOT}/dist/specs/index.json" ]]; then
  # Reachable with --skip-specs. Bundling this would install a store that looks
  # healthy everywhere and completes nothing, so refuse.
  die "dist/specs has an index but no spec files, so nothing would complete. Run scripts/build-specs.sh."
else
  echo "build: warning: no specs bundled; run scripts/build-specs.sh" >&2
fi

VERSION="$(sed -n 's/.*static let current = "\(.*\)"/\1/p' \
  "${REPO_ROOT}/host/Sources/FiglessCore/Version.swift" | head -1)"

cat > "${APP}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Figless</string>
  <key>CFBundleDisplayName</key><string>Figless</string>
  <key>CFBundleIdentifier</key><string>com.figless.app</string>
  <key>CFBundleExecutable</key><string>Figless</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <!-- No Dock icon, no menu bar, no app switcher entry: figless is a
       background helper that owns one floating panel. -->
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticTermination</key><false/>
  <key>NSSupportsSuddenTermination</key><false/>
</dict>
</plist>
PLIST

# --- sign -------------------------------------------------------------------
#
# macOS ties an accessibility grant to the code signature. An ad-hoc signature
# changes with every build, so the permission has to be granted again after
# each rebuild. Set CODESIGN_IDENTITY to a stable self-signed or Developer ID
# certificate to keep the grant across builds.

# `find-identity -v` lists only trusted identities, and a self-signed one never
# is — so the check deliberately omits -v. codesign does not require trust.
LOCAL_IDENTITY="${FIGLESS_SIGNING_IDENTITY:-figless local signing}"
if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
  IDENTITY="$CODESIGN_IDENTITY"
elif security find-identity -p codesigning 2>/dev/null | grep -qF "\"${LOCAL_IDENTITY}\""; then
  IDENTITY="$LOCAL_IDENTITY"
else
  IDENTITY="-"
fi

echo "==> signing with identity '${IDENTITY}'"
codesign --force --deep --sign "$IDENTITY" \
  --identifier com.figless.app \
  --options runtime \
  "$APP" 2>/dev/null || codesign --force --deep --sign "$IDENTITY" \
  --identifier com.figless.app "$APP"

if [[ "$IDENTITY" == "-" ]]; then
  cat <<'NOTE'

Note: signed ad-hoc, so macOS will ask for Accessibility permission again after
every rebuild — the signature changes each time and the grant goes with it.

  ./scripts/make-signing-cert.sh

makes a stable local certificate once, after which the grant survives rebuilds.
NOTE
fi

echo
echo "Built ${APP}"
echo "Install the shell integration with: make install"
