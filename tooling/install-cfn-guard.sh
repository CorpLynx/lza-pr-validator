#!/usr/bin/env bash
#
# LZA Config Validator - cfn-guard bootstrap (trusted tooling)
#
# Published to s3://<SourceS3BucketName>/tooling/install-cfn-guard.sh and staged by the
# ConfigValidatorProject's inline buildspec ahead of its `install` phase. Installs the
# cfn-guard binary that Layer 4 of scripts/validate-config-pr.sh depends on.
#
# This replaces the previous one-liner in buildspec.yml, which piped the installer from
# the mutable `main` branch into `sh` and ended in `|| echo "cfn-guard install skipped"`.
# That made a network failure silently convert the policy-compliance gate into a no-op.
# This script pins the installer to a release tag, verifies its SHA-256 against the
# digest recorded below before executing it, and exits non-zero on any failure so the
# build fails rather than passing with Layer 4 unevaluated.
#
# Requirements: 8.4 (installation SHALL NOT swallow its own failure),
#               15.3 (installer fetched from a pinned release tag, checksum verified).
#
# Residual gap, recorded deliberately: the upstream installer itself downloads a release
# tarball from GitHub over TLS without verifying it. Upstream publishes no checksum file
# for its release assets, so that download cannot be pinned from here without vendoring
# per-platform digests for every architecture. Verifying the installer closes the
# "arbitrary script piped into a shell from a mutable ref" hole, which is the finding
# this task addresses.
#
set -euo pipefail

# ---------------------------------------------------------------------------
# Pinned inputs
#
# CFN_GUARD_PINNED_VERSION is the aws-cloudformation/cloudformation-guard release tag.
# It is also the value the inline buildspec declares as CFN_GUARD_VERSION; the two are
# cross-checked below so they cannot drift apart silently.
#
# CFN_GUARD_INSTALLER_SHA256 is the SHA-256 of install-guard.sh as published at that tag
# (tag 3.1.2 -> commit de26750fa2d97099272156238041968abeb3b95b).
#
# To re-pin after a version bump, update CFN_GUARD_PINNED_VERSION and then:
#
#   curl -fsSL --proto '=https' --tlsv1.2 \
#     "https://raw.githubusercontent.com/aws-cloudformation/cloudformation-guard/<TAG>/install-guard.sh" \
#     | sha256sum
#
# Record the resulting digest here and review the installer diff between the two tags in
# the same change. Upstream does not publish a checksum for install-guard.sh, so this
# digest is derived from the tagged artifact rather than from an upstream manifest: it
# pins the exact bytes reviewed at pin time and makes any later retag detectable.
# ---------------------------------------------------------------------------
readonly CFN_GUARD_PINNED_VERSION='3.1.2'
readonly CFN_GUARD_INSTALLER_SHA256='cf270058b57b4f7e7bfc96417bd219ff4da2024c4de74b40eaa08ddd78175fa2'
readonly CFN_GUARD_INSTALLER_URL="https://raw.githubusercontent.com/aws-cloudformation/cloudformation-guard/${CFN_GUARD_PINNED_VERSION}/install-guard.sh"

# Directory the cfn-guard symlink is placed in. Must already exist and be on PATH, so
# that `command -v cfn-guard` in validate-config-pr.sh resolves. Overridable for local
# use, where /usr/local/bin is typically not writable without sudo.
LINK_DIR="${CFN_GUARD_LINK_DIR:-/usr/local/bin}"

# The upstream installer symlinks its binary here.
GUARD_BIN="${HOME}/.guard/bin/cfn-guard"

WORK_DIR=''

die() {
  echo "ERROR: $*" >&2
  exit 1
}

cleanup() {
  if [ -n "${WORK_DIR}" ] && [ -d "${WORK_DIR}" ]; then
    rm -rf "${WORK_DIR}"
  fi
}
trap cleanup EXIT INT TERM

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command '$1' not found on PATH."
}

# Emits the SHA-256 of "$1" as a bare lowercase hex digest.
sha256_of() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${file}" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "${file}" | awk '{print $1}'
  else
    die "neither 'sha256sum' nor 'shasum' is available; cannot verify the installer."
  fi
}

# ---------------------------------------------------------------------------
# Preconditions
# ---------------------------------------------------------------------------
require_cmd curl
require_cmd awk
require_cmd ln
require_cmd mktemp
require_cmd tar

# The inline buildspec sets CFN_GUARD_VERSION. If it is set it must agree with the
# version this script has a digest for, otherwise the checksum below would be verifying
# the wrong artifact. Fail closed rather than installing an unpinned version.
if [ -n "${CFN_GUARD_VERSION:-}" ] && [ "${CFN_GUARD_VERSION}" != "${CFN_GUARD_PINNED_VERSION}" ]; then
  die "CFN_GUARD_VERSION='${CFN_GUARD_VERSION}' does not match the version pinned in
  this script ('${CFN_GUARD_PINNED_VERSION}'). The expected installer SHA-256 is tied to
  the pinned version. Update CFN_GUARD_PINNED_VERSION and CFN_GUARD_INSTALLER_SHA256
  together, then set CFN_GUARD_VERSION to match."
fi

[ -d "${LINK_DIR}" ] || die "link directory '${LINK_DIR}' does not exist. Set CFN_GUARD_LINK_DIR to an existing directory on PATH."
[ -w "${LINK_DIR}" ] || die "link directory '${LINK_DIR}' is not writable. Run as a user that can write it, or set CFN_GUARD_LINK_DIR to a writable directory on PATH."

# ---------------------------------------------------------------------------
# Fetch, verify, execute
# ---------------------------------------------------------------------------
WORK_DIR="$(mktemp -d)"
readonly INSTALLER="${WORK_DIR}/install-guard.sh"

echo "==> Fetching cfn-guard installer (pinned tag ${CFN_GUARD_PINNED_VERSION})"
curl --fail --silent --show-error --location \
  --proto '=https' --tlsv1.2 \
  --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 120 \
  --output "${INSTALLER}" \
  "${CFN_GUARD_INSTALLER_URL}" \
  || die "failed to download the cfn-guard installer from ${CFN_GUARD_INSTALLER_URL}."

echo "==> Verifying installer SHA-256"
ACTUAL_SHA256="$(sha256_of "${INSTALLER}")"
if [ "${ACTUAL_SHA256}" != "${CFN_GUARD_INSTALLER_SHA256}" ]; then
  echo "  expected: ${CFN_GUARD_INSTALLER_SHA256}" >&2
  echo "  actual:   ${ACTUAL_SHA256}" >&2
  die "cfn-guard installer checksum mismatch. Refusing to execute it. Either the
  upstream tag was moved or the download was tampered with. Investigate before
  re-pinning the digest."
fi
echo "    OK: ${ACTUAL_SHA256}"

echo "==> Running verified installer for cfn-guard ${CFN_GUARD_PINNED_VERSION}"
sh "${INSTALLER}" -v "${CFN_GUARD_PINNED_VERSION}" \
  || die "the cfn-guard installer exited non-zero."

[ -x "${GUARD_BIN}" ] || die "installer completed but ${GUARD_BIN} is missing or not executable."

# ---------------------------------------------------------------------------
# Expose on PATH and confirm the binary runs
# ---------------------------------------------------------------------------
ln -sf "${GUARD_BIN}" "${LINK_DIR}/cfn-guard" \
  || die "failed to symlink ${GUARD_BIN} into ${LINK_DIR}."

command -v cfn-guard >/dev/null 2>&1 \
  || die "cfn-guard is not resolvable on PATH after linking into ${LINK_DIR}."

cfn-guard --version || die "cfn-guard is installed but did not run successfully."

echo "==> cfn-guard ${CFN_GUARD_PINNED_VERSION} installed at ${LINK_DIR}/cfn-guard"
