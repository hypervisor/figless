"""Tests for the local signing certificate.

This file exists because the first version of `make-signing-cert.sh` was
shipped untested and did not work: OpenSSL 3 writes PKCS#12 with AES-256-CBC
and a SHA-256 MAC, which Apple's Security framework rejects outright.

What actually needs to hold is one property — that two builds of the app
produce the *same* designated requirement, because that is what macOS ties an
Accessibility grant to:

    ad-hoc:      designated => cdhash H"68cc…"          different every build
    certificate: designated => identifier "…" and certificate leaf = H"7999…"

Everything here runs against a throwaway keychain, which is deleted afterwards;
the login keychain is never touched.
"""

from __future__ import annotations

import os
import plistlib
import shutil
import subprocess
import tempfile

import pytest

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(REPO_ROOT, "scripts", "make-signing-cert.sh")
IDENTITY = "figless test signing (pytest)"
KEYCHAIN_PASSWORD = "figless-test"

pytestmark = pytest.mark.skipif(
    not shutil.which("security") or not shutil.which("codesign"),
    reason="needs the macOS security and codesign tools",
)


def run(*args: str, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(args, capture_output=True, text=True, check=check)


@pytest.fixture
def keychain():
    """A throwaway keychain, added to the search list so codesign can see it."""
    directory = tempfile.mkdtemp(prefix="figless-signing-")
    path = os.path.join(directory, "test.keychain-db")

    original = [
        line.strip().strip('"')
        for line in run("security", "list-keychains", "-d", "user").stdout.splitlines()
        if line.strip()
    ]

    run("security", "create-keychain", "-p", KEYCHAIN_PASSWORD, path)
    run("security", "unlock-keychain", "-p", KEYCHAIN_PASSWORD, path)
    run("security", "list-keychains", "-d", "user", "-s", *original, path)
    try:
        yield path
    finally:
        run("security", "list-keychains", "-d", "user", "-s", *original, check=False)
        run("security", "delete-keychain", path, check=False)
        shutil.rmtree(directory, ignore_errors=True)


def identities(keychain: str) -> str:
    return run(
        "security", "find-identity", "-p", "codesigning", keychain, check=False
    ).stdout


def make_cert(keychain: str) -> subprocess.CompletedProcess:
    return run("bash", SCRIPT, "--keychain", keychain, "--name", IDENTITY, check=False)


def allow_codesign(keychain: str) -> None:
    """Skip the interactive 'allow access' dialog, which a test cannot click."""
    run(
        "security", "set-key-partition-list",
        "-S", "apple-tool:,apple:,codesign:",
        "-s", "-k", KEYCHAIN_PASSWORD, keychain,
        check=False,
    )


# --- the certificate --------------------------------------------------------


def test_the_script_creates_a_usable_identity(keychain):
    result = make_cert(keychain)
    assert result.returncode == 0, result.stdout + result.stderr
    assert IDENTITY in identities(keychain)


def test_running_it_twice_is_a_no_op(keychain):
    assert make_cert(keychain).returncode == 0
    second = make_cert(keychain)
    assert second.returncode == 0
    assert "Already have a signing identity" in second.stdout
    # And exactly one, not two.
    assert identities(keychain).count(IDENTITY) == 1


def test_the_certificate_is_for_code_signing(keychain):
    make_cert(keychain)
    dump = run(
        "security", "find-certificate", "-c", IDENTITY, "-p", keychain, check=False
    ).stdout
    assert "BEGIN CERTIFICATE" in dump

    text = subprocess.run(
        ["openssl", "x509", "-noout", "-text"],
        input=dump, capture_output=True, text=True,
    ).stdout
    assert "Code Signing" in text
    assert "CA:FALSE" in text


def test_it_does_not_need_sudo(keychain):
    """codesign does not require a self-signed certificate to be trusted."""
    result = make_cert(keychain)
    assert "sudo" not in result.stdout.lower()
    # It is reported as untrusted, and that is fine.
    assert "CSSMERR_TP_NOT_TRUSTED" in identities(keychain)


# --- what it is actually for ------------------------------------------------


def sign(app: str, identity: str) -> subprocess.CompletedProcess:
    return run(
        "codesign", "--force", "--sign", identity,
        "--identifier", "com.figless.signtest", app,
        check=False,
    )


def designated_requirement(app: str) -> str:
    result = run("codesign", "-d", "-r-", app, check=False)
    for line in (result.stdout + result.stderr).splitlines():
        if "designated =>" in line:
            return line.split("designated =>", 1)[1].strip()
    raise AssertionError(f"no designated requirement for {app}")


@pytest.fixture
def app_bundle():
    directory = tempfile.mkdtemp(prefix="figless-signme-")
    app = os.path.join(directory, "SignMe.app")
    os.makedirs(os.path.join(app, "Contents", "MacOS"))
    shutil.copy("/bin/echo", os.path.join(app, "Contents", "MacOS", "SignMe"))
    with open(os.path.join(app, "Contents", "Info.plist"), "wb") as f:
        plistlib.dump(
            {
                "CFBundleIdentifier": "com.figless.signtest",
                "CFBundleExecutable": "SignMe",
            },
            f,
        )
    try:
        yield app
    finally:
        shutil.rmtree(directory, ignore_errors=True)


def test_codesign_can_use_the_identity(keychain, app_bundle):
    make_cert(keychain)
    allow_codesign(keychain)

    assert sign(app_bundle, IDENTITY).returncode == 0
    assert run("codesign", "--verify", app_bundle, check=False).returncode == 0


def test_the_designated_requirement_survives_a_rebuild(keychain, app_bundle):
    """
    The property the whole certificate exists for. If this fails, macOS will
    revoke the Accessibility grant on every rebuild.
    """
    make_cert(keychain)
    allow_codesign(keychain)

    assert sign(app_bundle, IDENTITY).returncode == 0
    first = designated_requirement(app_bundle)

    # Rebuild: a different binary, same certificate.
    shutil.copy("/bin/ls", os.path.join(app_bundle, "Contents", "MacOS", "SignMe"))
    assert sign(app_bundle, IDENTITY).returncode == 0
    second = designated_requirement(app_bundle)

    assert first == second, "the requirement changed, so the grant would be revoked"
    assert "certificate leaf" in first
    assert "cdhash" not in first


def test_an_ad_hoc_signature_does_not_survive_a_rebuild(app_bundle):
    """The behaviour the certificate is there to avoid. No keychain needed."""
    assert sign(app_bundle, "-").returncode == 0
    first = designated_requirement(app_bundle)

    shutil.copy("/bin/ls", os.path.join(app_bundle, "Contents", "MacOS", "SignMe"))
    assert sign(app_bundle, "-").returncode == 0
    second = designated_requirement(app_bundle)

    assert first != second
    assert "cdhash" in first


# --- build.sh's half of the contract ----------------------------------------


def test_build_script_detects_the_identity_without_requiring_trust(keychain):
    """
    `security find-identity -v` lists only trusted identities, so build.sh must
    not use -v — that was one of the original bugs.
    """
    make_cert(keychain)

    with open(os.path.join(REPO_ROOT, "scripts", "build.sh")) as f:
        build = f.read()
    assert "find-identity -v -p codesigning" not in build, "build.sh must not filter to trusted"

    detected = subprocess.run(
        ["bash", "-c",
         f'security find-identity -p codesigning 2>/dev/null | grep -qF \'"{IDENTITY}"\''],
        capture_output=True,
    )
    assert detected.returncode == 0
