#!/usr/bin/env bash
#
# Build the fixture the visual tests run their generators against.
#
# Screenshotting `git switch` or `npm run` against whatever directory happens
# to be current would produce a different picture on every machine. This makes
# a small repository with known branches and a known package.json so the
# reference images stay meaningful.
#
# Regenerated rather than committed: a nested .git inside the repo would need
# either a submodule or a packed fixture, and both are more trouble than a
# fifteen-line script.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIXTURE="${REPO_ROOT}/tests/visual/fixture-repo"

rm -rf "$FIXTURE"
mkdir -p "$FIXTURE/src" "$FIXTURE/docs" "$FIXTURE/scripts"

cat > "${FIXTURE}/package.json" <<'JSON'
{
  "name": "fixture",
  "version": "1.0.0",
  "private": true,
  "scripts": {
    "build": "echo build",
    "test": "echo test",
    "lint": "echo lint",
    "start": "echo start"
  }
}
JSON

cat > "${FIXTURE}/README.md" <<'MD'
Fixture for the visual tests. Regenerate with scripts/make-visual-fixture.sh.
MD

touch "${FIXTURE}/src/index.ts" "${FIXTURE}/docs/guide.md" "${FIXTURE}/scripts/deploy.sh"

git -C "$FIXTURE" init -q -b main
git -C "$FIXTURE" -c user.email=fixture@figless -c user.name=fixture \
  commit -q --allow-empty -m "fixture"
for branch in feature/popup-styling release/1.0 bugfix/cursor-position; do
  git -C "$FIXTURE" branch "$branch"
done

echo "fixture ready at ${FIXTURE}"
git -C "$FIXTURE" branch --list
