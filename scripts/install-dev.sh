#!/usr/bin/env bash
#
# Install figless from a checkout.
#
# Everything here is reversible with `figless uninstall`, and every step is
# idempotent: run it as often as you like.
#
#   1. build the app if it is not built
#   2. put the zsh integration where .zshrc will source it
#   3. link the `figless` CLI onto PATH
#   4. install the completion specs
#   5. add the block to .zshrc
#   6. start the app
#
# With --to-applications the built bundle is copied to ~/Applications first and
# everything else points there, so the checkout is only needed to build. Add
# --autostart to also start figless at login.
#
# usage: install-dev.sh [--no-build] [--no-start] [--link] [--rebuild-specs]
#                       [--to-applications] [--autostart]

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/figless"
BIN_DIR="${HOME}/.local/bin"
APP="${REPO_ROOT}/out/Figless.app"
DO_BUILD=1
DO_START=1
LINK_SHELL=0
REBUILD_SPECS=0
INSTALL_DIR=""
AUTOSTART=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-build) DO_BUILD=0; shift ;;
    --no-start) DO_START=0; shift ;;
    # Symlink the integration instead of copying it, so editing
    # shell/figless.zsh takes effect in the next new shell.
    --link) LINK_SHELL=1; shift ;;
    --rebuild-specs) REBUILD_SPECS=1; shift ;;
    # Copy the bundle out of the checkout, so nothing at runtime depends on it.
    --to-applications) INSTALL_DIR="${HOME}/Applications"; shift ;;
    --install-dir) INSTALL_DIR="${2:?--install-dir needs a directory}"; shift 2 ;;
    --autostart) AUTOSTART=1; shift ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *) echo "install-dev: unknown argument '$1'" >&2; exit 2 ;;
  esac
done

die() { echo "install-dev: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

# --- 1. build ---------------------------------------------------------------

if [[ $DO_BUILD -eq 1 ]]; then
  step "building"
  bash "${REPO_ROOT}/scripts/build.sh"
fi
[[ -d "$APP" ]] || die "Figless.app is not built. Run scripts/build.sh."

# --- 1b. copy the bundle out of the checkout --------------------------------
#
# ditto rather than cp -R: it preserves the code signature, and an app whose
# signature was mangled in transit loses its Accessibility grant.

if [[ -n "$INSTALL_DIR" ]]; then
  step "installing the app into ${INSTALL_DIR}"
  DEST="${INSTALL_DIR}/Figless.app"
  if [[ "$(cd "$(dirname "$DEST")" 2>/dev/null && pwd)/Figless.app" != "$APP" ]]; then
    # The running copy is the one being replaced often enough to be worth
    # handling: a live binary cannot be overwritten in place.
    if [[ -x "${DEST}/Contents/Helpers/figless" ]]; then
      "${DEST}/Contents/Helpers/figless" stop >/dev/null 2>&1 || true
    fi
    mkdir -p "$INSTALL_DIR"
    rm -rf "$DEST"
    ditto "$APP" "$DEST"
    APP="$DEST"
    echo "    ${DEST}"
  fi
fi

# --- 2. shell integration file ---------------------------------------------

step "installing the zsh integration"
mkdir -p "${DATA_DIR}/shell"
TARGET="${DATA_DIR}/shell/figless.zsh"
rm -f "$TARGET"
if [[ $LINK_SHELL -eq 1 ]]; then
  ln -s "${REPO_ROOT}/shell/figless.zsh" "$TARGET"
  echo "    linked ${TARGET} -> ${REPO_ROOT}/shell/figless.zsh"
else
  cp "${REPO_ROOT}/shell/figless.zsh" "$TARGET"
  echo "    copied to ${TARGET}"
fi

# --- 3. the CLI -------------------------------------------------------------

step "linking the figless CLI"
mkdir -p "$BIN_DIR"
ln -sf "${APP}/Contents/Helpers/figless" "${BIN_DIR}/figless"
echo "    ${BIN_DIR}/figless"
BIN_DIR_ON_PATH=1
case ":${PATH}:" in
  *":${BIN_DIR}:"*) ;;
  *) BIN_DIR_ON_PATH=0 ;;
esac

# --- 4. specs ---------------------------------------------------------------

step "installing completion specs"
if [[ $REBUILD_SPECS -eq 1 ]]; then
  bash "${REPO_ROOT}/scripts/update-specs.sh" --latest
else
  bash "${REPO_ROOT}/scripts/update-specs.sh" --force
fi

# --- 5. .zshrc --------------------------------------------------------------

step "updating .zshrc"
"${APP}/Contents/Helpers/figless" install

# --- 5b. start at login -----------------------------------------------------

if [[ $AUTOSTART -eq 1 ]]; then
  step "setting figless to start at login"
  "${APP}/Contents/Helpers/figless" autostart on
fi

# --- 6. start ---------------------------------------------------------------

# `figless autostart on` has already started it, through launchd.
if [[ $DO_START -eq 1 && $AUTOSTART -eq 0 ]]; then
  step "starting the app"
  "${APP}/Contents/Helpers/figless" stop >/dev/null 2>&1 || true
  open -a "$APP"
  sleep 1
fi

echo
if [[ -n "$INSTALL_DIR" ]]; then
  cat <<EOF
The app now lives at ${APP}, so the checkout is only needed to build it. macOS
may ask for Accessibility again, because the app moved.
EOF
fi
echo "Done. Open a new terminal tab, or run \`exec zsh\`, then type \`git \` and wait a beat."
echo
"${APP}/Contents/Helpers/figless" status || true

# Last, so it is the thing still on screen. The popup does not need this — that
# runs from .zshrc — but every `figless` command does, and a missing PATH entry
# otherwise looks like a broken install.
if [[ $BIN_DIR_ON_PATH -eq 0 ]]; then
  cat <<EOF

Warning: ${BIN_DIR} is not on your PATH, so the \`figless\` command will not run.
The popup itself does not need it. To fix:

  echo 'export PATH="\$HOME/.local/bin:\$PATH"' >> ~/.zshrc && exec zsh
EOF
fi
