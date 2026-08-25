#!/usr/bin/env bash
#
# Create a self-signed certificate for signing Figless.app locally.
#
# macOS ties an Accessibility grant to the app's *designated requirement*. For
# an ad-hoc signature that requirement is the code hash:
#
#     designated => cdhash H"68cc424d…"      build 1
#     designated => cdhash H"b79b5acb…"      build 2, after any change
#
# so every rebuild looks like a different app and the permission is revoked.
# Signed with a certificate, the requirement names the certificate instead:
#
#     designated => identifier "com.figless.app" and certificate leaf = H"7999…"
#
# which is the same for every build. That is the whole purpose of this script.
# The certificate is self-signed and local; it grants nothing and is trusted by
# nothing. `codesign` does not require it to be trusted, so this needs no sudo.
#
# Run once. `build.sh` finds the identity on its own afterwards.
#
# usage: make-signing-cert.sh [--keychain <path>] [--name <identity>] [--force]

set -euo pipefail

IDENTITY="${FIGLESS_SIGNING_IDENTITY:-figless local signing}"
KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"
FORCE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --keychain) KEYCHAIN="$2"; shift 2 ;;
    --name) IDENTITY="$2"; shift 2 ;;
    --force) FORCE=1; shift ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    *) echo "make-signing-cert: unknown argument '$1'" >&2; exit 2 ;;
  esac
done

die() { echo "make-signing-cert: $*" >&2; exit 1; }

# `find-identity -v` lists only *trusted* identities, and a self-signed one
# never is. Without -v it lists usable ones, which is what codesign needs.
has_identity() {
  security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null | grep -qF "\"${IDENTITY}\""
}

if [[ $FORCE -eq 0 ]] && has_identity; then
  echo "Already have a signing identity called '${IDENTITY}'."
  echo "build.sh will use it automatically."
  exit 0
fi

command -v openssl >/dev/null 2>&1 || die "openssl is required"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
chmod 700 "$WORK"

echo "==> generating a self-signed code-signing certificate"
openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
  -keyout "${WORK}/key.pem" -out "${WORK}/cert.pem" \
  -subj "/CN=${IDENTITY}" \
  -addext "basicConstraints=critical,CA:false" \
  -addext "keyUsage=critical,digitalSignature" \
  -addext "extendedKeyUsage=critical,codeSigning" \
  2>/dev/null

# OpenSSL 3 defaults to AES-256-CBC with a SHA-256 MAC, which Apple's Security
# framework refuses with "MAC verification failed during PKCS12 import (wrong
# password?)". The old SHA1/3DES algorithms are what it understands. `-legacy`
# is not used because it needs the legacy provider, which is often not loaded;
# naming the algorithms explicitly works with the default provider.
#
# The password is a real one for the same reason: an empty PKCS#12 password is
# another way to hit that import error.
PASSPHRASE="figless-import-$$"
echo "==> packaging the key and certificate"
openssl pkcs12 -export \
  -out "${WORK}/identity.p12" \
  -inkey "${WORK}/key.pem" -in "${WORK}/cert.pem" \
  -passout "pass:${PASSPHRASE}" \
  -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 \
  2>/dev/null || die "could not package the certificate"

echo "==> importing into ${KEYCHAIN}"
echo "    macOS may ask for your login password."
security import "${WORK}/identity.p12" -k "$KEYCHAIN" -P "$PASSPHRASE" \
  -T /usr/bin/codesign \
  || die "could not import the certificate into ${KEYCHAIN}"

# Lets codesign use the key without a confirmation dialog on every build. It
# needs the keychain password, so it is attempted and allowed to fail: the
# fallback is one "Always Allow" click on the first build.
PARTITION_SET=0
if security set-key-partition-list -S apple-tool:,apple:,codesign: -s \
     "$KEYCHAIN" >/dev/null 2>&1; then
  PARTITION_SET=1
fi

echo
if has_identity; then
  echo "Done. The identity is:"
  security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null | grep -F "\"${IDENTITY}\"" | sed 's/^/  /'
  echo
  echo "Note: it shows as untrusted, which is expected and fine — codesign does"
  echo "not require a self-signed certificate to be trusted."
  echo
  if [[ $PARTITION_SET -eq 0 ]]; then
    echo "The first build will ask for permission to use the key. Click"
    echo "'Always Allow' and it will not ask again."
    echo
  fi
  echo "Next: ./scripts/build.sh, then grant Accessibility once more."
  echo "From then on the grant survives rebuilds."
else
  die "the certificate imported but no code-signing identity appeared in ${KEYCHAIN}"
fi
