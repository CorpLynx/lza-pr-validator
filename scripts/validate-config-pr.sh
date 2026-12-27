#!/usr/bin/env bash
#
# LZA Config Validator - pre-merge configuration validation
#
# Mirrors the Landing Zone Accelerator pipeline's `prepare-stage.sh`: it runs the
# accelerator's own `yarn validate-config` against a configuration directory, wrapped
# with additional YAML linting and concurrent CDK synthesis for defense in depth.
#
# Published to s3://<SourceS3BucketName>/tooling/validate-config-pr.sh and invoked from
# the ConfigValidatorProject's template-owned inline buildspec in lza-config-validator.yaml.
# Environment variables use the ACCELERATOR_* vocabulary to match LZA's conventions.
#
# Trust model (design.md §2). The project is NO_SOURCE: there is no CodeBuild checkout,
# and the pull request arrives as an S3 object that this script downloads as data. Three
# directories, three trust levels, and the distinction is the point:
#
#   PR_WORK_DIR    untrusted. The extracted pull request. Linted, validated and synthesized,
#                  never a source of commands, lint rules, guard rules or tooling.
#   LZA_WORK_DIR   trusted after verification. The pre-built LZA bundle, digest-checked
#                  before extraction.
#   TOOLING_DIR    trusted. Staged by the buildspec from the platform-owned `tooling/`
#                  prefix of the source bucket, which only the publisher can write.
#
# Nothing under PR_WORK_DIR may be executed, sourced, or read as configuration for the
# validator itself. Every input the validator trusts comes from TOOLING_DIR.
#
# -E (errtrace) is not decoration. Almost every check in this script lives in a function
# that is called bare so that errexit applies to its body, and most of those functions are
# called from another function: intake calls inspect_pr_archive, bundle intake calls
# verify_bundle_digest, the version gate calls read_bundle_version. Without -E the ERR trap
# is not inherited by shell functions, so a failure originating one call deep exited with
# the right status but printed no trap line - so a digest mismatch, a zip-slip rejection or
# a symlink rejection produced no "Validation failed at line N", while a version-gate
# failure in the top-level body did. An inconsistent trap is worse than no trap: it invites
# reading "no trap line" as "nothing failed". With -E the trap fires once, in the frame of
# the failing command, on every path.
set -Eeuo pipefail

# ---------------------------------------------------------------------------
# Working directories (design.md §2)
#
# Fixed and readonly rather than environment-overridable: the buildspec stages tooling
# to /tmp/tooling, and an overridable TOOLING_DIR would let anything that can set an
# environment variable on the build move the trusted-input boundary.
# ---------------------------------------------------------------------------
readonly PR_WORK_DIR=/tmp/pr-config        # untrusted, data only
readonly LZA_WORK_DIR=/tmp/lza-validation  # trusted
readonly TOOLING_DIR=/tmp/tooling          # trusted

# The downloaded archive and the entry listing taken from it. Both are untrusted content,
# both live outside PR_WORK_DIR so that extraction cannot overwrite them, and the listing
# is deliberately left in place after a rejection so an operator can see what was refused.
readonly PR_ZIP_FILE=/tmp/pr.zip
readonly PR_ZIP_LISTING=/tmp/pr-zip-entries.txt

# The LZA bundle and its entry listing. The bundle is downloaded to a *file* rather than
# piped into tar (Requirement 9.2) for one reason: a pipe extracts as it reads, so by the
# time a digest could be computed the archive is already unpacked and, at Layer 3, already
# executing. Verification after extraction is not verification. Both paths live outside
# LZA_WORK_DIR/lza-source so that extraction cannot overwrite the artifact it was checked
# against, and the listing is left in place after a rejection as a diagnostic.
readonly LZA_BUNDLE_FILE=/tmp/lza-bundle.tar.gz
readonly LZA_BUNDLE_LISTING=/tmp/lza-bundle-entries.txt

# The configuration under validation is the extracted archive. There is no positional
# argument and no CODEBUILD_SRC_DIR any more: under NO_SOURCE neither exists, and a
# caller-supplied path was a way to point the validator at a directory nobody reviewed.
readonly CONFIG_DIR="${PR_WORK_DIR}"

# ---------------------------------------------------------------------------
# Inputs (ACCELERATOR_* env vars, aligned with LZA)
#
# Every optional input is given an explicit default here because `set -u`
# (Requirement 9.6) makes an unset variable a fatal error, and CodeBuild only sets the
# variables the template declares. A default means "definite value, so -u cannot trip";
# it does not mean "safe when absent". Each consumer validates its own input.
# ---------------------------------------------------------------------------
ACCELERATOR_VERSION="${ACCELERATOR_VERSION:-v1.16.0}"
ACCELERATOR_SOURCE_BUCKET="${ACCELERATOR_SOURCE_BUCKET:-}"
ACCELERATOR_SYNTH_ROLE_ARN="${ACCELERATOR_SYNTH_ROLE_ARN:-}"
ACCELERATOR_PIPELINE_VERSION="${ACCELERATOR_PIPELINE_VERSION:-}"

# SHA-256 the source builder published for the bundle it uploaded, delivered as a
# PARAMETER_STORE environment variable from ${AcceleratorSsmPrefix}/config-validator/source-digest.
#
# The `:-` default exists only so that `set -u` cannot trip on it; empty is not a licence to
# skip. `verify_bundle_digest` treats an empty or malformed value as a hard failure
# (Requirement 9.2), because "no digest published" and "digest deliberately removed" look
# identical from here, and the second is exactly the state an attacker who can write SSM
# would arrange if absence meant "trust the object".
ACCELERATOR_SOURCE_DIGEST="${ACCELERATOR_SOURCE_DIGEST:-}"

# Archive intake inputs. Defaulted to empty rather than to a working value: an absent
# bucket, key, version-id or size limit means this script is not running inside
# ConfigValidatorProject, and guessing any of them would validate the wrong object or
# validate it without a bound. `validate_intake_inputs` rejects each empty value by name.
ACCELERATOR_VALIDATION_BUCKET="${ACCELERATOR_VALIDATION_BUCKET:-}"
PR_ZIP_KEY="${PR_ZIP_KEY:-}"
PR_ZIP_VERSION_ID="${PR_ZIP_VERSION_ID:-}"
MAX_PR_ZIP_MB="${MAX_PR_ZIP_MB:-}"

# Layer 4 policy posture, from the GuardRulesRequired stack parameter (Requirement 8.6).
#
# 'false' is the default because that is the template's default and because an absent rule
# set is a legitimate state for a team that has not adopted Layer 4 (Requirement 8.3,
# design D4). It is *not* a general licence to skip: it governs the "no rules configured"
# case only. Rules present with no cfn-guard binary, or with no synth output, fail the
# build whatever this is set to - see the Layer 4 truth table.
ACCELERATOR_GUARD_RULES_REQUIRED="${ACCELERATOR_GUARD_RULES_REQUIRED:-false}"

# Whether the synth role may assume a role in member accounts, from the EnableCrossAccountLookups
# stack parameter (Requirement 1.7). Read for one purpose only - the Layer 3 notice below - and
# it changes no behaviour: the grant either exists on the role or it does not, and this variable
# only decides whether the operator is told what to expect because of that.
#
# 'false' is the default because it is the template's default and the secure posture Phase 1
# established. An absent value therefore produces the notice, which is the right way round: the
# cost of an unnecessary notice is a paragraph in a log, and the cost of a missing one is an
# operator "fixing" an expected error line by re-enabling the escalation path.
ACCELERATOR_ENABLE_CROSS_ACCOUNT_LOOKUPS="${ACCELERATOR_ENABLE_CROSS_ACCOUNT_LOOKUPS:-false}"

PARTITION="${PARTITION:-aws}"
AWS_DEFAULT_REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}"
START_TIME=$(date +%s)

# ---------------------------------------------------------------------------
# Layer 1 rules (Requirements 17.1, 17.2)
#
# One checked-in file, never an inline rule string and never anything from the
# configuration under validation. The trusted copy is published to the source bucket as
# `tooling/yamllint.yml` and staged into TOOLING_DIR by the buildspec.
#
# The checkout fallback is *conditional on not being the published copy*. It exists so
# that `bash scripts/validate-config-pr.sh` in a clone reads the same rules the build
# does - `.yamllint.yml` at the repository root is the file `make publish-tooling`
# uploads as `tooling/yamllint.yml`, so local and CI Layer 1 results agree, which is the
# divergence Requirement 17.1 was written about.
#
# But inside the build the script *is* the published copy: the buildspec stages it to
# ${TOOLING_DIR}/validate-config-pr.sh and runs it from there, so SCRIPT_DIR is
# TOOLING_DIR and the fallback would resolve to /tmp/.yamllint.yml - a path in a
# world-writable directory, outside the tooling prefix, with no publisher behind it.
# Nothing writes it today, and that is exactly the kind of "nothing writes it today"
# that a later change turns into a way to choose the lint rules. So when the two
# directories are the same, there is no fallback: missing tooling is a failure
# (Requirement 17.2 - the file is delivered from the source bucket, or not at all).
#
# Paths are compared after resolution because SCRIPT_DIR comes back from `pwd` with
# symlinks resolved. On macOS /tmp is a symlink to /private/tmp, so the literal strings
# would differ for the same directory and a local run would be judged to be the
# published copy.
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOOLING_DIR_RESOLVED="${TOOLING_DIR}"
if [ -d "${TOOLING_DIR}" ]; then
  TOOLING_DIR_RESOLVED="$(cd "${TOOLING_DIR}" && pwd)"
fi

YAMLLINT_CONFIG="${TOOLING_DIR}/yamllint.yml"
if [ ! -f "${YAMLLINT_CONFIG}" ]; then
  if [ "${SCRIPT_DIR}" = "${TOOLING_DIR_RESOLVED}" ]; then
    echo "ERROR: no yamllint configuration at ${TOOLING_DIR}/yamllint.yml." >&2
    echo "This script is running as the published tooling copy, so its Layer 1 rules must" >&2
    echo "come from the trusted tooling prefix and there is no fallback. Run" >&2
    echo "'make publish-tooling' so the build can stage tooling/yamllint.yml." >&2
    exit 1
  fi
  YAMLLINT_CONFIG="${SCRIPT_DIR}/../.yamllint.yml"
  if [ ! -f "${YAMLLINT_CONFIG}" ]; then
    echo "ERROR: no yamllint configuration found at ${TOOLING_DIR}/yamllint.yml or" >&2
    echo "${SCRIPT_DIR}/../.yamllint.yml. Run this from a repository checkout, or publish" >&2
    echo "the tooling bundle to the source bucket so the build can stage it." >&2
    exit 1
  fi
fi

# ---------------------------------------------------------------------------
# The Layer 4 posture switch is validated here, at the top, rather than at Layer 4 where
# it is read. It decides whether a missing rule set fails the build, so a value that is
# neither 'true' nor 'false' leaves that undecided - and a two-state switch read with
# `= "true"` fails *open* on anything it does not recognise ('True', 'yes', '1', a value
# with a trailing space all become "not required"). Silently downgrading the policy gate
# because of a typo is the class of defect Requirement 8 exists to remove.
#
# Early, because the alternative is discovering a misconfigured policy gate after Layers
# 1 to 3 have run - twenty minutes of synthesis to report a bad parameter value. The
# template constrains this to AllowedValues ['true','false'], so an invalid value here
# means the script is running outside ConfigValidatorProject, and telling the operator
# immediately is strictly better than telling them at the end.
# ---------------------------------------------------------------------------
case "${ACCELERATOR_GUARD_RULES_REQUIRED}" in
  true|false) ;;
  *)
    echo "ERROR: ACCELERATOR_GUARD_RULES_REQUIRED must be 'true' or 'false'." >&2
    echo "It is set from the GuardRulesRequired stack parameter, whose AllowedValues are" >&2
    echo "exactly those two, so an out-of-range value means this script is not running in" >&2
    echo "ConfigValidatorProject. Failing closed: this switch decides whether an absent" >&2
    echo "cfn-guard rule set fails the build, and an unrecognized value must not be read" >&2
    echo "as 'not required'." >&2
    exit 1
    ;;
esac

# ---------------------------------------------------------------------------
# The cross-account posture switch, validated here for the same reason and in the same place
# as the switch above: it is a two-state value read with `= "true"`, so anything it does not
# recognise ('True', 'yes', '1', a trailing space) silently becomes one of the two states.
#
# Failing rather than defaulting, because both possible defaults are wrong when the value is
# not one of the two. Treating an unrecognised value as 'false' prints a notice saying LZA's
# central-log KMS error line is expected - on a build where cross-account lookups may in fact
# be enabled, which tells the operator to ignore a real AccessDenied. Treating it as 'true'
# suppresses the notice on a build where the error line *is* expected, which is the misreading
# Requirement 1.7 exists to prevent. Neither is a safe guess, so the value is refused.
#
# The template constrains this to AllowedValues ['true','false'], so an out-of-range value
# means the script is running outside ConfigValidatorProject.
# ---------------------------------------------------------------------------
case "${ACCELERATOR_ENABLE_CROSS_ACCOUNT_LOOKUPS}" in
  true|false) ;;
  *)
    echo "ERROR: ACCELERATOR_ENABLE_CROSS_ACCOUNT_LOOKUPS must be 'true' or 'false'." >&2
    echo "It is set from the EnableCrossAccountLookups stack parameter, whose AllowedValues are" >&2
    echo "exactly those two, so an out-of-range value means this script is not running in" >&2
    echo "ConfigValidatorProject. It decides whether Layer 3 explains LZA's central-log KMS" >&2
    echo "error line as expected, and guessing either way misinforms the operator about" >&2
    echo "whether that line is a real failure." >&2
    exit 1
    ;;
esac

# ---------------------------------------------------------------------------
# The synth role, validated here with the two switches above and for the same reason.
#
# What was here before was `if [ -n "${ACCELERATOR_SYNTH_ROLE_ARN}" ]` around the
# assume-role: empty meant "skip it and carry on", silently. That is the fail-open shape
# Requirement 7.7 removed from the version gate, and the consequence is larger. The LZA
# bundle is *executed* at Layers 2 and 3, and with the assume-role skipped it executes with
# ConfigValidatorProject's own role rather than the narrower ConfigValidatorSynthRole -
# broader credentials than the design gives that code, with nothing in the log to say so.
#
# The template always sets this from `!GetAtt ConfigValidatorSynthRole.Arn`, so an empty
# value means the script is not running in ConfigValidatorProject. There is no useful
# guess: fabricating an ARN fails at sts:AssumeRole and carrying on is the defect above.
#
# Early, for the reason the two switches are early: this decides which identity runs the
# bundle, so discovering it after Layer 1 has linted the submission wastes a build.
#
# Shape is checked because the value is interpolated into an `aws sts assume-role`
# argument. The `case` runs first and tests the whole value, for the reason recorded on
# verify_bundle_digest: `grep` matches line by line, so a multi-line value could satisfy
# an anchored pattern while carrying arbitrary text on another line.
# ---------------------------------------------------------------------------
if [ -z "${ACCELERATOR_SYNTH_ROLE_ARN}" ]; then
  echo "ERROR: ACCELERATOR_SYNTH_ROLE_ARN is empty." >&2
  echo "ConfigValidatorProject sets it from !GetAtt ConfigValidatorSynthRole.Arn, so an empty" >&2
  echo "value means this script is not running in that project. Failing closed: an empty value" >&2
  echo "used to skip the assume-role silently, and Layers 2 and 3 then executed the LZA bundle" >&2
  echo "with this build's own role instead of the narrower synth role." >&2
  exit 1
fi
case "${ACCELERATOR_SYNTH_ROLE_ARN}" in
  *[!A-Za-z0-9:/+=,.@_-]*)
    echo "ERROR: ACCELERATOR_SYNTH_ROLE_ARN contains characters no IAM role ARN carries." >&2
    echo "Refusing to assume it. The value is not echoed here: it is outside the expected" >&2
    echo "alphabet, so it is not an ARN and may not be safe to print. Inspect the" >&2
    echo "ConfigValidatorSynthRole output of the validator stack." >&2
    exit 1
    ;;
esac
if ! printf '%s' "${ACCELERATOR_SYNTH_ROLE_ARN}" \
     | grep -Eq '^arn:aws[a-z0-9-]*:iam::[0-9]{12}:role/[A-Za-z0-9+=,.@_/-]+$'; then
  echo "ERROR: ACCELERATOR_SYNTH_ROLE_ARN is not an IAM role ARN:" >&2
  echo "  '${ACCELERATOR_SYNTH_ROLE_ARN}'" >&2
  echo "Expected arn:<partition>:iam::<account-id>:role/<name>. It is set from" >&2
  echo "!GetAtt ConfigValidatorSynthRole.Arn, so a value of another shape means this script" >&2
  echo "is not running in ConfigValidatorProject." >&2
  exit 1
fi

print_time() {
  local END_TIME
  END_TIME=$(date +%s)
  echo "--> Elapsed time: $((END_TIME - START_TIME))s"
}

# ---------------------------------------------------------------------------
# Layer reporting (Requirement 16.5, design D5)
#
# Divergence, recorded deliberately: Requirement 16.5 asks for machine-readable layer
# results in a *file*. design.md D5 chose stdout markers instead, because a file would
# have to reach the workflow through S3 - which means `s3:PutObject` for the build role
# and `s3:GetObject` for the CI identity, two surfaces this spec is narrowing. The
# workflow's summary step (.github/workflows/validate-pr.yml) already parses the marker
# below out of the log it streams, so no new permission is needed either side.
#
#   ##LAYER|<n>|<name>|<status>|<seconds>
#
# Fields are pipe-delimited, so arguments must not contain '|'. The workflow strips
# anything outside [A-Za-z0-9 ._-] from the name and [A-Za-z_] from the status and
# treats any status matching /FAIL/ as the failing layer; keep the values here inside
# that alphabet so the rendered summary matches what the log says.
#
# The three variables below track which band the script is *in*, so that a failure which
# exits before its band reaches its own layer_result call still produces a row
# (Requirement 16.3). Two such bands existed: the archive intake, which runs before Layer
# 1's banner, and the bundle download, digest verification and version gate, which sit
# under Layer 2's banner but ahead of `layer_result 2`. A digest mismatch therefore left
# the summary with no failing layer at all and the workflow fell back to the log tail.
#
# Layer 0 is the intake. Numbering it 0 rather than folding it into Layer 1 keeps the
# distinction the log already draws - nothing has been linted yet when it fails - and the
# workflow renders it as an ordinary row.
#
# LAYER_START_TIME starts at START_TIME, not 0, because an intake failure reports a
# duration before any layer_begin has run and `now - 0` would print the epoch.
# ---------------------------------------------------------------------------
LAYER_START_TIME=${START_TIME}
LAYER_NUMBER=0
LAYER_NAME=archive-intake
LAYER_REPORTED=0

# layer_begin <number> <banner> <marker-name>
#
# Prints the layer banner and starts this layer's clock. The third argument is the short
# name used in the marker - the banner text carries '&' and other characters the workflow
# strips, so the two are kept separate rather than derived from one another.
layer_begin() {
  LAYER_START_TIME=$(date +%s)
  LAYER_NUMBER="$1"
  LAYER_NAME="$3"
  LAYER_REPORTED=0
  echo "=========================================================="
  echo "LAYER $1: $2"
  echo "=========================================================="
}

# layer_result <number> <name> <status>
# Emits the machine-readable marker for the layer that layer_begin last opened.
layer_result() {
  local seconds
  seconds=$(( $(date +%s) - LAYER_START_TIME ))
  LAYER_REPORTED=1
  printf '##LAYER|%s|%s|%s|%s\n' "$1" "$2" "$3" "${seconds}"
}

# validation_failed <line> - the ERR trap's body.
#
# Prints the diagnostic, then emits a FAIL marker for the current band unless that band has
# already reported its own result. The guard is what keeps the marker stream one-row-per-
# layer: every explicit `layer_result ... FAIL` in the layers below is followed by `exit 1`,
# and `exit` does not run the ERR trap, so the two mechanisms cannot both fire for the same
# layer - and a failure after a band has already reported PASS cannot append a contradicting
# FAIL row for it.
#
# With errtrace the trap is also inherited by command substitutions. A marker emitted inside
# one is captured rather than logged, and every substitution in this script whose command can
# fail either discards its value on failure or propagates the failure to the main shell,
# where the trap fires again and the marker does reach the log.
validation_failed() {
  echo "ERROR: Validation failed at line $1. See logs above for details." >&2
  if [ "${LAYER_REPORTED}" -eq 0 ]; then
    layer_result "${LAYER_NUMBER}" "${LAYER_NAME}" FAIL
  fi
}

# Installed here rather than beside the input validation above because the handler needs the
# layer-reporting helpers. Nothing between the two points but function definitions, and the
# early input validation reports its own failures and exits.
trap 'validation_failed $LINENO' ERR

# ---------------------------------------------------------------------------
# Archive intake (design.md §2, Requirements 2.3 and 3.4)
#
# The pull request is data from end to end: it is sized before it is fetched, inspected
# before it is written, and extracted into PR_WORK_DIR, which nothing trusted reads from.
#
# Every S3 read is pinned to ${PR_ZIP_VERSION_ID}, the version that triggered this build.
# Design D2 option B collapses all pull requests onto one fixed key, so reading "the
# current version" would race with any concurrent pull request writing that key, and the
# build could validate one submission while the workflow reported the result on another.
# ---------------------------------------------------------------------------

# Bound on declared uncompressed size, as a multiple of MAX_PR_ZIP_MB. The head-object
# check bounds the *compressed* archive only, and a 50 MB deflate stream can expand to
# tens of gigabytes: that fills the build's ephemeral disk rather than failing a layer,
# so the failure is a timeout with no diagnostic instead of a clear rejection.
#
# Honest about what this catches. The uncompressed sizes come from the archive's own
# central directory, so they are attacker-supplied; a crafted bomb can understate them.
# This stops the naive and the accidental case, and the real backstops for a lying archive
# remain the ephemeral disk and the project's TimeoutInMinutes. Verifying the sizes would
# mean decompressing the archive twice, which buys little for a configuration repository
# of YAML and JSON - 20x the *maximum permitted* archive size is already generous for one.
readonly PR_ZIP_MAX_EXPANSION=20

# Validates the four intake inputs. `set -u` guarantees they are defined; defined is not
# the same as valid, and three of the four are interpolated into an AWS API argument.
# The buildspec's pre_build phase already gates the version-id and the key, but this script
# is also run from a developer workstation and could be run from another project, so it
# validates rather than assumes.
validate_intake_inputs() {
  if [ -z "${ACCELERATOR_VALIDATION_BUCKET}" ]; then
    echo "ERROR: ACCELERATOR_VALIDATION_BUCKET is empty." >&2
    echo "ConfigValidatorProject sets it from !Ref ValidationBucket, so an empty value means" >&2
    echo "this script is not running in that project. There is no archive to fetch." >&2
    return 1
  fi
  if ! printf '%s' "${ACCELERATOR_VALIDATION_BUCKET}" \
       | grep -Eq '^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$'; then
    echo "ERROR: ACCELERATOR_VALIDATION_BUCKET is not a valid S3 bucket name." >&2
    return 1
  fi

  # PR_ZIP_KEY: a shape check, deliberately not a second copy of the template's constant.
  # The buildspec asserts the exact value; repeating the literal here would put it in two
  # artifacts that are versioned independently (the template is deployed, this script is
  # published to the source bucket) and they would drift. Shape is what matters for safety:
  # the key reaches an API argument and the log, so it must carry no traversal, no
  # whitespace, and no shell metacharacters.
  case "${PR_ZIP_KEY}" in
    *..*)
      echo "ERROR: PR_ZIP_KEY contains '..': '${PR_ZIP_KEY}'." >&2
      return 1
      ;;
  esac
  if ! printf '%s' "${PR_ZIP_KEY}" | grep -Eq '^prs/[A-Za-z0-9][A-Za-z0-9._/-]{0,200}\.zip$'; then
    echo "ERROR: PR_ZIP_KEY is not a validation-bucket archive key: '${PR_ZIP_KEY}'." >&2
    echo "Expected prs/<name>.zip, matching the PrUploadRule event pattern." >&2
    return 1
  fi

  # PR_ZIP_VERSION_ID: 'unset' is the template's sentinel and 'null' is what S3 reports for
  # an unversioned bucket. Both mean the build was not started by the upload rule.
  case "${PR_ZIP_VERSION_ID}" in
    ''|unset|null|None)
      echo "ERROR: PR_ZIP_VERSION_ID is '${PR_ZIP_VERSION_ID}'." >&2
      echo "The build was not started by the ConfigValidator-PrUpload EventBridge rule, or" >&2
      echo "versioning is not enabled on ${ACCELERATOR_VALIDATION_BUCKET}. Without a pinned" >&2
      echo "version the read would race with any concurrent upload to the same key." >&2
      return 1
      ;;
  esac
  # Alphabet and length are checked separately rather than as '{1,1024}' in the pattern.
  # BSD grep caps interval expressions at RE_DUP_MAX = 255 and exits 2 on a larger bound,
  # which the `if !` above cannot distinguish from "did not match": every version-id would
  # be refused, and only when the script is run outside the GNU-grep build image.
  if [ "${#PR_ZIP_VERSION_ID}" -gt 1024 ]; then
    echo "ERROR: PR_ZIP_VERSION_ID is ${#PR_ZIP_VERSION_ID} characters; S3 version-ids are at most 1024." >&2
    return 1
  fi
  if ! printf '%s' "${PR_ZIP_VERSION_ID}" | grep -Eq '^[A-Za-z0-9._-]+$'; then
    echo "ERROR: PR_ZIP_VERSION_ID is outside S3's version-id alphabet." >&2
    return 1
  fi

  # MAX_PR_ZIP_MB reaches shell arithmetic, so it is matched strictly. The pattern also
  # rejects 0, which would make every archive oversized and every build fail.
  if ! printf '%s' "${MAX_PR_ZIP_MB}" | grep -Eq '^[1-9][0-9]{0,5}$'; then
    echo "ERROR: MAX_PR_ZIP_MB is not a positive integer: '${MAX_PR_ZIP_MB}'." >&2
    echo "It is set from the MaxPrZipMegabytes stack parameter." >&2
    return 1
  fi
}

# Reports who says they submitted this archive (design.md §2).
#
# The key is identical for every pull request under D2 option B, so the PR number and
# commit SHA travel as S3 object user metadata. That metadata is written by whatever
# principal holds s3:PutObject on prs/*, which is the GitHub Actions identity - the exact
# credential this spec assumes may be leaked. So it is untrusted: stripped to an alphabet,
# length-bounded, echoed as data, and never placed in a command or an API argument.
# The trailing disclaimer is part of the contract, not decoration; nothing here is verified.
#
# The line format is parsed by the workflow's summary step, which reads
# `Submission: PR <n>, commit <sha>` out of the streamed log. Keep the two in step.
report_submission_metadata() {
  local meta pr sha
  if ! meta=$(aws s3api head-object \
                --bucket "${ACCELERATOR_VALIDATION_BUCKET}" \
                --key "${PR_ZIP_KEY}" \
                --version-id "${PR_ZIP_VERSION_ID}" \
                --query 'Metadata' --output json); then
    echo "WARNING: could not read object metadata; submission identity unavailable." >&2
    meta='{}'
  fi

  # `|| pr=''` covers a malformed metadata document under `pipefail`: an unreadable
  # submitter identity is a cosmetic loss and must not fail the validation.
  pr=$(printf '%s' "${meta}" | jq -r '.pr // "unknown"' 2>/dev/null \
       | tr -cd '[:alnum:]._-' | cut -c1-16) || pr=''
  sha=$(printf '%s' "${meta}" | jq -r '.sha // "unknown"' 2>/dev/null \
        | tr -cd '[:alnum:]' | cut -c1-40) || sha=''
  # Empty after stripping means the metadata was present but entirely outside the
  # alphabet. Reporting "unknown" is clearer than an empty field in the summary.
  [ -n "${pr}" ] || pr='unknown'
  [ -n "${sha}" ] || sha='unknown'

  echo "Submission: PR ${pr}, commit ${sha} (self-reported by the uploader, not verified)"
  echo "Object:     s3://${ACCELERATOR_VALIDATION_BUCKET}/${PR_ZIP_KEY} version ${PR_ZIP_VERSION_ID}"
}

# inspect_pr_archive <zip>
#
# Rejects the archive before a single byte of it is written into PR_WORK_DIR. Reading the
# central directory does not create files, so every check below happens while the only
# thing on disk is the archive itself.
#
# Refused:
#   absolute names            /etc/passwd
#   parent-relative names     ../../etc/passwd, a/../../b, ..
#   names outside an alphabet control bytes, non-ASCII, backslashes, metacharacters. A
#                             backslash is one literal filename character on Unix rather
#                             than traversal, but it is a Windows traversal attempt and
#                             nothing legitimate in a config repository needs one.
#   non-regular entries       symlinks above all; see below
#   an empty archive          nothing to validate, so a pass would mean nothing
#   declared expansion        over MAX_PR_ZIP_MB * PR_ZIP_MAX_EXPANSION
#
# Symlinks are a separate escape from `..` and the name check cannot see them. An entry
# `esc -> /etc` followed by an entry `esc/passwd` gives two names that are both relative
# and both free of `..`, and unzip 6.0 will create the link and then write through it.
# unzip has no flag that declines to create symlinks, and a post-extraction `find -type l`
# sweep runs after the write it was supposed to prevent. So the mode column of `unzip -Z`
# is read and anything that is not `-` (regular file) or `d` (directory) is refused. That
# also covers device, fifo and socket entries.
#
# zipinfo's type character comes from the Unix file-type bits of the entry's external
# attributes, and its full alphabet is - d l p c b s ?. Three are accepted:
#
#   -   regular file
#   d   directory
#   ?   no type bits at all. Not an unknown special file: it is what every producer that
#       leaves external attributes zero emits, including Python's zipfile, Go's
#       archive/zip and most language libraries. unzip extracts such an entry as a regular
#       file, and a symlink is impossible without S_IFLNK present. Refusing '?' would
#       reject any archive not produced by the `zip` CLI.
#
# The remaining five - symlink, fifo, character device, block device, socket - are refused.
#
# The check is count-anchored: if awk recognises fewer entry lines than `unzip -Z1` lists
# names, the archive is refused rather than partially inspected, so a zipinfo format this
# parser does not understand fails closed instead of silently skipping the mode column.
#
# Accepted, on purpose: a leading `./`. unzip resolves `./foo` to `foo` inside the -d
# directory, and `./../foo` is still caught by the parent-relative pattern.
inspect_pr_archive() {
  local zip="$1"
  local entries stats recognized irregular declared max_declared

  rm -f "${PR_ZIP_LISTING}"
  if ! LC_ALL=C unzip -Z1 "${zip}" > "${PR_ZIP_LISTING}"; then
    echo "ERROR: ${zip} is not a readable zip archive." >&2
    return 1
  fi

  # Names are matched against an allow-list, not screened with a deny-list, because unzip
  # rewrites the names it prints and a byte-level test on this listing would never fire:
  #
  #   control bytes   rendered in caret notation, so a newline in a name arrives as the
  #                   two characters '^J' and never splits a listing line (verified against
  #                   UnZip 6.00). A `grep '[^[:print:]]'` here matches nothing.
  #   non-ASCII       rendered as '?' per byte under LC_ALL=C, again printable.
  #   NUL             truncates the name, in the listing *and* in extraction alike, so
  #                   'safe\0/../../x' both lists and extracts as 'safe'. The listing is
  #                   therefore a faithful preview of what extraction will write, which is
  #                   what makes checking the listing sound in the first place.
  #
  # So the alphabet below is what is permitted, and everything else is refused by
  # construction: '^' and '?' (hence every control byte and every non-ASCII byte),
  # backslashes, and the shell metacharacters. It is deliberately a little wider than LZA's
  # own fixed filenames because operators name their own policy documents and templates.
  if LC_ALL=C grep -Eqv '^[A-Za-z0-9 ._/+=,@()~-]+$' "${PR_ZIP_LISTING}"; then
    echo "ERROR: archive contains an entry name outside the permitted character set." >&2
    echo "Control characters appear below in caret notation ('^J' is a newline) and" >&2
    echo "non-ASCII bytes as '?', because that is how unzip renders them:" >&2
    LC_ALL=C grep -Env '^[A-Za-z0-9 ._/+=,@()~-]+$' "${PR_ZIP_LISTING}" | head -10 >&2 || true
    return 1
  fi

  if LC_ALL=C grep -Eq '^/|(^|/)\.\.(/|$)' "${PR_ZIP_LISTING}"; then
    echo "ERROR: archive contains absolute or parent-relative paths." >&2
    LC_ALL=C grep -En '^/|(^|/)\.\.(/|$)' "${PR_ZIP_LISTING}" | head -10 >&2 || true
    return 1
  fi

  entries=$(wc -l < "${PR_ZIP_LISTING}" | tr -d '[:space:]')
  if [ "${entries}" -eq 0 ]; then
    echo "ERROR: archive is empty. There is no configuration to validate, so a pass" >&2
    echo "would report success having examined nothing." >&2
    return 1
  fi

  # zipinfo entry lines are anchored on the "version made by" field (e.g. '3.0'), which no
  # header or trailer line carries in that position. $1 is the mode, $4 the uncompressed
  # size. The mode field is 10 characters for Unix hosts and shorter for FAT hosts, so only
  # its first character is examined.
  if ! stats=$(LC_ALL=C unzip -Z "${zip}" | LC_ALL=C awk '
        $2 ~ /^[0-9]+\.[0-9]+$/ {
          n++
          if ($1 !~ /^[-d?]/) { bad++ }
          if ($4 ~ /^[0-9]+$/) { total += $4 }
        }
        END { printf "%d %d %d\n", n + 0, bad + 0, total + 0 }'); then
    echo "ERROR: could not read the archive's central directory." >&2
    return 1
  fi
  read -r recognized irregular declared <<< "${stats}"

  if [ "${recognized}" -ne "${entries}" ]; then
    echo "ERROR: archive listing could not be fully parsed: ${recognized} of ${entries}" >&2
    echo "entries recognized. Refusing to extract an archive that was only partly" >&2
    echo "inspected - an unrecognized entry is an uninspected entry." >&2
    return 1
  fi

  if [ "${irregular}" -ne 0 ]; then
    echo "ERROR: archive contains ${irregular} entry/entries that are neither regular files" >&2
    echo "nor directories. A symlink can point outside ${PR_WORK_DIR}, and a later entry" >&2
    echo "written through it escapes the extraction directory without any '..' in a name." >&2
    LC_ALL=C unzip -Z "${zip}" | LC_ALL=C awk \
      '$2 ~ /^[0-9]+\.[0-9]+$/ && $1 !~ /^[-d?]/ { print "  " $0 }' | head -10 >&2 || true
    return 1
  fi

  max_declared=$(( MAX_PR_ZIP_MB * PR_ZIP_MAX_EXPANSION * 1024 * 1024 ))
  if [ "${declared}" -gt "${max_declared}" ]; then
    echo "ERROR: archive declares ${declared} bytes uncompressed, exceeding the ${PR_ZIP_MAX_EXPANSION}x" >&2
    echo "expansion bound on MaxPrZipMegabytes=${MAX_PR_ZIP_MB} (${max_declared} bytes)." >&2
    return 1
  fi

  echo "Archive inspected: ${entries} entries, ${declared} bytes uncompressed, no absolute"
  echo "or parent-relative paths, no symlinks."
}

# Fetches the archive and populates PR_WORK_DIR.
#
# Note there is no `|| exit 1` at the call site. Under `set -e`, calling a function on the
# left of `||` suppresses errexit for its whole body, so an unchecked failure inside would
# be ignored and the function would return the status of its last command. Every command
# here is therefore checked explicitly *and* the call site is left bare so errexit applies.
download_and_extract_pr_archive() {
  local size max_bytes stray

  validate_intake_inputs
  report_submission_metadata

  # Sized before it is fetched: the point of HeadObject here is that an oversized archive
  # is never transferred or written at all.
  if ! size=$(aws s3api head-object \
                --bucket "${ACCELERATOR_VALIDATION_BUCKET}" \
                --key "${PR_ZIP_KEY}" \
                --version-id "${PR_ZIP_VERSION_ID}" \
                --query ContentLength --output text); then
    echo "ERROR: could not read s3://${ACCELERATOR_VALIDATION_BUCKET}/${PR_ZIP_KEY}" >&2
    echo "at version ${PR_ZIP_VERSION_ID}. The object may have been deleted, or the role" >&2
    echo "may lack s3:GetObjectVersion." >&2
    return 1
  fi
  if ! printf '%s' "${size}" | grep -Eq '^[0-9]+$'; then
    echo "ERROR: HeadObject returned a non-numeric ContentLength: '${size}'." >&2
    return 1
  fi
  max_bytes=$(( MAX_PR_ZIP_MB * 1024 * 1024 ))
  if [ "${size}" -gt "${max_bytes}" ]; then
    echo "ERROR: archive is ${size} bytes, exceeding MaxPrZipMegabytes=${MAX_PR_ZIP_MB} (${max_bytes} bytes)." >&2
    return 1
  fi
  echo "Archive size ${size} bytes, within the ${max_bytes} byte limit."

  # Cleaned, not reused. A directory left by an earlier run would contribute files that
  # this submission does not contain, and `rm -rf` also removes a symlink planted at the
  # path itself, so extraction cannot be redirected through one.
  rm -rf "${PR_WORK_DIR}"
  mkdir -p "${PR_WORK_DIR}"
  rm -f "${PR_ZIP_FILE}"

  # `aws s3 cp` has no --version-id, so the low-level API is required to pin the read to
  # the version that triggered this build. stdout is the API response, not the object.
  if ! aws s3api get-object \
         --bucket "${ACCELERATOR_VALIDATION_BUCKET}" \
         --key "${PR_ZIP_KEY}" \
         --version-id "${PR_ZIP_VERSION_ID}" \
         "${PR_ZIP_FILE}" >/dev/null; then
    echo "ERROR: could not download the archive at version ${PR_ZIP_VERSION_ID}." >&2
    return 1
  fi

  inspect_pr_archive "${PR_ZIP_FILE}"

  if ! unzip -q -o "${PR_ZIP_FILE}" -d "${PR_WORK_DIR}"; then
    echo "ERROR: extraction of the archive failed." >&2
    return 1
  fi

  # Defence in depth behind inspect_pr_archive, not a substitute for it: this runs after
  # the write, so it can only turn a silent escape into a failed build. It is here because
  # it is the one check that does not depend on the listing parser being right.
  stray=$(find "${PR_WORK_DIR}" ! -type d ! -type f -print | head -5) || stray=''
  if [ -n "${stray}" ]; then
    echo "ERROR: extraction produced entries that are neither files nor directories:" >&2
    printf '%s\n' "${stray}" >&2
    return 1
  fi

  if [ -z "$(ls -A "${PR_WORK_DIR}")" ]; then
    echo "ERROR: extraction produced no files in ${PR_WORK_DIR}." >&2
    return 1
  fi

  # Stored file modes are not normalized. Nothing under PR_WORK_DIR is ever executed,
  # sourced, or read as configuration for the validator itself, so a setuid bit or an
  # executable bit on a file that only yamllint and validate-config read is inert.
  echo "Extracted into ${PR_WORK_DIR} (untrusted; read as data only)."
}

# ---------------------------------------------------------------------------
# LZA bundle intake (Requirements 9.2-9.5, design.md §7)
#
# The bundle is the one input to this build that is *executed*: Layer 2 runs
# `yarn validate-config` out of it and Layer 3 runs `cdk.ts synth` out of it, both with the
# build role's credentials and then the synth role's. So it is fetched to a file, verified
# against the digest the source builder published, and only then extracted. Order is the
# whole control - see the comment on LZA_BUNDLE_FILE.
#
# The unauthenticated `git clone --depth 1 --branch "${ACCELERATOR_VERSION}"` fallback is
# gone (Requirement 9.5). It fired whenever ACCELERATOR_SOURCE_BUCKET was empty and fetched
# a mutable git tag over the internet, unverified, into the same directory this script then
# executes; a tag can be moved, and there was no digest to notice. The bucket being empty is
# now a fatal misconfiguration rather than a silent downgrade to a weaker supply chain.
# ---------------------------------------------------------------------------

# tar_is_gnu - true when this tar accepts GNU long options such as --warning=.
#
# The CodeBuild image ships GNU tar, which prints "Ignoring unknown extended header keyword"
# for pax headers in the bundle; --warning=no-unknown-keyword silences that. bsdtar (macOS,
# where `make shell` and local runs happen) has no such option and exits non-zero when given
# it. Probing keeps the build image quiet without making the script bsdtar-only or
# GNU-only. Note this replaces the old `2>/dev/null` on the extraction, which suppressed
# every tar diagnostic and not just that one (Requirement 9.4).
tar_is_gnu() {
  tar --version 2>/dev/null | head -1 | grep -q 'GNU tar'
}

# list_bundle_entries <tarball> - prints entry names on stdout, tar diagnostics on stderr.
list_bundle_entries() {
  if tar_is_gnu; then
    tar -tzf "$1" --warning=no-unknown-keyword
  else
    tar -tzf "$1"
  fi
}

# extract_bundle <tarball> <dir>
#
# --no-same-owner (Requirement 9.3): the build runs as root, so without it tar would honour
# the uid/gid recorded in the archive and files would land owned by whatever numeric ids the
# builder happened to have.
extract_bundle() {
  if tar_is_gnu; then
    tar -xzf "$1" -C "$2" --no-same-owner --warning=no-unknown-keyword
  else
    tar -xzf "$1" -C "$2" --no-same-owner
  fi
}

# sha256_of <file> - prints the lowercase hex SHA-256 of a file.
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    echo "ERROR: neither sha256sum nor shasum is available, so the bundle cannot be" >&2
    echo "verified. Refusing to execute an unverified bundle." >&2
    return 1
  fi
}

# verify_bundle_digest <file>
#
# Deviation from design.md §7, which pipes into `sha256sum -c -`. The published digest is
# compared as a string instead, after being checked against a fixed alphabet:
#
#   * `sha256sum -c` parses its input as a checksum *file*. A value carrying a newline
#     becomes two check lines, and `-c` succeeds if it can process them - so a hostile or
#     merely corrupt parameter value gets a say in how the comparison is framed. The
#     alphabet check below rejects such a value before anything parses it.
#   * `-c` is also satisfied by a value that merely *contains* a matching line, and its
#     exit status conflates "digest differs" with "no properly formatted lines found".
#     Both must fail closed here, and both do, but for a stated reason rather than by
#     accident of exit status.
#
# Case is normalized because the digest is whatever a future publisher writes into SSM;
# `sha256sum` emits lowercase, but rejecting an uppercase-hex digest would be a false
# failure rather than a security property.
verify_bundle_digest() {
  local file="$1"
  local expected actual

  if [ -z "${ACCELERATOR_SOURCE_DIGEST}" ]; then
    echo "ERROR: no published digest for the LZA bundle. Failing closed." >&2
    echo "ACCELERATOR_SOURCE_DIGEST is a PARAMETER_STORE variable reading" >&2
    echo "  \${AcceleratorSsmPrefix}/config-validator/source-digest" >&2
    echo "An empty value means the source builder has not run since digest publication was" >&2
    echo "added, or the parameter was deleted. Re-run ${ACCELERATOR_PREFIX:-AWSAccelerator}-ConfigValidatorSourceBuilder." >&2
    echo "This is not treated as 'verification unavailable, proceed anyway': the bundle" >&2
    echo "executes with this build's credentials, so an unverifiable bundle is not run." >&2
    return 1
  fi

  # Alphabet and length are checked with `case`, not `grep -Eq`, because grep matches
  # line by line: a two-line value whose second line is 64 hex characters would satisfy
  # `grep -Eq '^[0-9a-fA-F]{64}$'` while carrying arbitrary text on the first line. `case`
  # tests the whole value, so an embedded newline, space, quote, `$(...)`, or backtick
  # lands in the reject branch.
  case "${ACCELERATOR_SOURCE_DIGEST}" in
    *[!0-9a-fA-F]*)
      echo "ERROR: the published bundle digest is not a hexadecimal SHA-256 value." >&2
      echo "Refusing to execute the bundle. The value is not echoed here: it is outside the" >&2
      echo "expected alphabet, which means it is not a digest and may not be safe to print." >&2
      echo "Inspect \${AcceleratorSsmPrefix}/config-validator/source-digest directly." >&2
      return 1
      ;;
  esac
  if [ "${#ACCELERATOR_SOURCE_DIGEST}" -ne 64 ]; then
    echo "ERROR: the published bundle digest is ${#ACCELERATOR_SOURCE_DIGEST} characters;" >&2
    echo "a SHA-256 digest is 64 hexadecimal characters. Refusing to execute the bundle." >&2
    return 1
  fi

  expected=$(printf '%s' "${ACCELERATOR_SOURCE_DIGEST}" | tr 'A-F' 'a-f')
  if ! actual=$(sha256_of "${file}"); then
    return 1
  fi

  if [ "${actual}" != "${expected}" ]; then
    echo "ERROR: LZA bundle digest mismatch. Refusing to execute." >&2
    echo "  expected ${expected}" >&2
    echo "  actual   ${actual}" >&2
    echo "The object in the source bucket is not the artifact the source builder published." >&2
    echo "Either the bundle was replaced, or the builder ran without updating the digest." >&2
    echo "Nothing has been extracted and nothing from the bundle has run." >&2
    return 1
  fi

  echo "Bundle digest verified: ${actual}"
}

# Downloads, verifies and extracts the pre-built LZA bundle into ${LZA_WORK_DIR}/lza-source.
#
# Called bare at the call site for the same reason as download_and_extract_pr_archive: a
# function invoked on the left of `||` runs with errexit suppressed throughout its body.
download_and_verify_lza_bundle() {
  local dest="${LZA_WORK_DIR}/lza-source"
  local key entries

  if [ -z "${ACCELERATOR_SOURCE_BUCKET}" ]; then
    echo "ERROR: ACCELERATOR_SOURCE_BUCKET is empty, so there is no bundle to verify." >&2
    echo "ConfigValidatorProject sets it from the source bucket name. The former fallback -" >&2
    echo "an unauthenticated 'git clone' of the LZA repository - was removed (Requirement 9.5)," >&2
    echo "because it fetched code with no digest to check it against and then executed that" >&2
    echo "code as the build role. Run the source builder and set the variable instead." >&2
    return 1
  fi
  if ! printf '%s' "${ACCELERATOR_SOURCE_BUCKET}" \
       | grep -Eq '^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$'; then
    echo "ERROR: ACCELERATOR_SOURCE_BUCKET is not a valid S3 bucket name." >&2
    return 1
  fi
  # ACCELERATOR_VERSION is interpolated into the object key, so it is shape-checked before
  # it reaches an S3 URI. It comes from the LzaVersion stack parameter and is trusted;
  # checking it costs nothing and keeps a typo from producing a confusing S3 error.
  if ! printf '%s' "${ACCELERATOR_VERSION}" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'; then
    echo "ERROR: ACCELERATOR_VERSION is not a plausible version string: '${ACCELERATOR_VERSION}'." >&2
    return 1
  fi
  key="lza-${ACCELERATOR_VERSION}.tar.gz"

  # Cleared before the download, created only after verification succeeds. On any failure
  # below, the destination therefore does not exist at all, which is a stronger statement
  # than "exists but is empty" and leaves no stale tree from a previous run for a later
  # layer to pick up.
  rm -rf "${dest}"
  rm -f "${LZA_BUNDLE_FILE}"

  echo "Downloading LZA source bundle s3://${ACCELERATOR_SOURCE_BUCKET}/${key}..."
  if ! aws s3 cp "s3://${ACCELERATOR_SOURCE_BUCKET}/${key}" "${LZA_BUNDLE_FILE}" \
         --only-show-errors; then
    echo "ERROR: could not download s3://${ACCELERATOR_SOURCE_BUCKET}/${key}." >&2
    echo "Confirm the source builder has run for LZA ${ACCELERATOR_VERSION}." >&2
    return 1
  fi

  verify_bundle_digest "${LZA_BUNDLE_FILE}"

  # Entry inspection happens on a listing written to a file, not on `tar -tzf | grep`.
  # Under `pipefail`, `grep -q` exits as soon as it matches, tar takes SIGPIPE and reports
  # 141, and the pipeline's status becomes 141 - so the `if` would take its *else* branch
  # on precisely the archives that contain a bad path. Writing the listing out first also
  # means tar's own exit status is checked, which is what catches a truncated or corrupt
  # tarball whose digest matches (the builder can publish a digest for a bad artifact).
  rm -f "${LZA_BUNDLE_LISTING}"
  if ! list_bundle_entries "${LZA_BUNDLE_FILE}" > "${LZA_BUNDLE_LISTING}"; then
    echo "ERROR: ${LZA_BUNDLE_FILE} is not a readable gzip tar archive." >&2
    echo "The digest matched, so this is the artifact the source builder published - the" >&2
    echo "artifact itself is truncated or corrupt. Re-run the source builder." >&2
    return 1
  fi

  # Requirement 9.3. An absolute or parent-relative member escapes -C entirely: GNU tar
  # strips a leading '/' with a warning but honours '../', and the bundle is extracted as
  # root, so one such member could write anywhere on the build host - including over
  # TOOLING_DIR, the trusted inputs this script depends on.
  #
  # Symlink members are deliberately *not* rejected here, unlike in the pull request
  # archive: the bundle carries node_modules from a completed `yarn install`, whose bin
  # links are ordinary symlinks. The digest is what establishes this archive's provenance;
  # the pull request has no such anchor, which is why it gets the stricter treatment.
  if LC_ALL=C grep -Eq '^/|(^|/)\.\.(/|$)' "${LZA_BUNDLE_LISTING}"; then
    echo "ERROR: bundle contains absolute or parent-relative paths." >&2
    LC_ALL=C grep -En '^/|(^|/)\.\.(/|$)' "${LZA_BUNDLE_LISTING}" | head -10 >&2 || true
    echo "Refusing to extract. The digest matched, so the source builder produced this;" >&2
    echo "treat it as a builder defect rather than a tampered object." >&2
    return 1
  fi

  entries=$(wc -l < "${LZA_BUNDLE_LISTING}" | tr -d '[:space:]')
  if [ "${entries}" -eq 0 ]; then
    echo "ERROR: bundle contains no entries. Re-run the source builder." >&2
    return 1
  fi

  mkdir -p "${dest}"
  if ! extract_bundle "${LZA_BUNDLE_FILE}" "${dest}"; then
    echo "ERROR: extraction of the verified bundle failed." >&2
    return 1
  fi
  if [ -z "$(ls -A "${dest}")" ]; then
    echo "ERROR: extraction produced no files in ${dest}." >&2
    return 1
  fi

  echo "Bundle extracted into ${dest}: ${entries} entries, verified before extraction."
}

# ---------------------------------------------------------------------------
# Version gate (Requirements 7.4-7.7, design.md §6)
#
# What was here before compared ACCELERATOR_VERSION against ACCELERATOR_PIPELINE_VERSION.
# Both resolved from `!Ref LzaVersion` - the second by way of
# ${AcceleratorSsmPrefix}/config-validator/version, a parameter *this* stack writes from
# that same parameter. It compared LzaVersion against itself, so it could not fail, and the
# README advertised a gate that did not exist. Worse, it was wrapped in
# `if [ -n "${ACCELERATOR_PIPELINE_VERSION}" ]`, so an unresolvable installed version made
# the whole thing disappear: the same class of defect as the tautology, since both leave a
# green check meaning nothing was compared.
#
# Two checks with genuinely independent operands replace it. Both are anchored on the
# version recorded in the *bundle*, because that is the tree Layers 2 and 3 actually
# execute - not on a stack parameter that merely says what was intended:
#
#   Check A  bundle vs ACCELERATOR_VERSION (!Ref LzaVersion, this stack)
#            "did the source builder produce what this stack asked for?"
#   Check B  bundle vs ACCELERATOR_PIPELINE_VERSION
#            (${AcceleratorSsmPrefix}/${InstallerStackName}/version, written by the LZA
#            installer stack - task 11.1 repointed it there)
#            "does it match the LZA that is actually installed?"
#
# Neither check has a tolerance, a waiver, or a skip: requirements 7.4 and 7.5 make a
# mismatch a failure, and 7.7 makes an unresolvable installed version a failure too.
# Validating a configuration against a different LZA than the one that will deploy it
# produces results about a schema and a synthesis path nobody is running.
#
# Ordering. Both checks read the bundle's source/package.json, so the gate cannot run
# before the bundle is downloaded, digest-verified and extracted, which is why the call
# sits immediately after download_and_verify_lza_bundle in Layer 2 rather than at the top
# of the script where the old block lived. That is also the earliest correct point: the
# gate runs before the synth role is assumed and before any `yarn` or `cdk.ts` from the
# bundle executes, so a version-mismatched bundle is never run. Reading package.json
# before verification would mean trusting an unverified file to decide whether to trust
# the bundle. Layer 1 stays ahead of the gate: yamllint reads the pull request with
# tooling-owned rules and knows nothing of LZA versions, so a YAML syntax error is worth
# reporting even from a build whose bundle is about to be rejected.
# ---------------------------------------------------------------------------

# norm_version <string> - the comparable form of a version string.
#
# Strips surrounding whitespace and one leading 'v' (Requirement 7.6). The three operands
# are written by three different producers and their conventions differ: LzaVersion is
# conventionally entered as 'v1.16.0', package.json records bare semver '1.16.0', and the
# installer's SSM parameter has been seen either way. Without normalization the gate would
# fail on every correctly configured deployment, which is a gate nobody keeps.
#
# Whitespace goes because an SSM value can carry a trailing newline or CR that no operator
# can see in the console, and a gate that fails on an invisible character teaches people to
# distrust it.
#
# Deliberately not normalized: prerelease and build suffixes. '1.16.0-rc1' and '1.16.0' are
# different source trees with different schemas, so they must compare unequal.
norm_version() {
  local v="$1"
  v="${v#"${v%%[![:space:]]*}"}"
  v="${v%"${v##*[![:space:]]}"}"
  printf '%s' "${v#v}"
}

# read_bundle_version - prints the normalized version from the verified bundle.
#
# The bundle is trusted by this point (its digest matched what the source builder
# published), so this is not a defence against a hostile value. It is a defence against a
# confusing one: the value ends up in comparisons and in operator-facing messages, and a
# missing file, a truncated JSON document or an empty `version` field must produce a
# sentence that says what to fix rather than a comparison against the empty string or the
# literal 'null', which would fail with a message that reads like a version mismatch.
read_bundle_version() {
  local pkg="${LZA_WORK_DIR}/lza-source/source/package.json"
  local raw

  if [ ! -f "${pkg}" ]; then
    echo "ERROR: ${pkg} is missing from the verified bundle." >&2
    echo "The digest matched, so this is the artifact the source builder published: the" >&2
    echo "bundle is not an LZA source tree, or its layout changed. Without it the bundle's" >&2
    echo "own version cannot be established, so neither version check can run. Failing" >&2
    echo "closed rather than validating against an unidentified bundle." >&2
    return 1
  fi

  # `jq -e` covers the two failure shapes in one test: a non-zero exit for a document that
  # does not parse, and exit 1 for a `.version` that is absent or null.
  if ! raw=$(jq -er '.version' "${pkg}" 2>/dev/null); then
    echo "ERROR: could not read .version from ${pkg}." >&2
    echo "The file is either not valid JSON or has no 'version' field. Re-run the source" >&2
    echo "builder; if the failure persists, the bundle's layout has changed." >&2
    return 1
  fi

  raw="$(norm_version "${raw}")"

  # Shape checked with `case` before `grep`, for the reason recorded on verify_bundle_digest:
  # grep matches line by line, so a multi-line value could satisfy an anchored pattern while
  # carrying arbitrary text on another line. `case` tests the whole value, so a newline, a
  # space or a shell metacharacter lands in the reject branch and the grep that follows is
  # then operating on a single line by construction.
  case "${raw}" in
    ''|*[!0-9A-Za-z.+-]*)
      echo "ERROR: the bundle's package.json version is not a plausible version string." >&2
      echo "Refusing to run a version comparison against a value of unknown shape; the" >&2
      echo "value is not echoed because it is outside the expected alphabet. Inspect" >&2
      echo "  ${pkg}" >&2
      return 1
      ;;
  esac
  if ! printf '%s' "${raw}" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+'; then
    echo "ERROR: the bundle's package.json version is '${raw}', which is not <major>.<minor>.<patch>." >&2
    echo "LZA releases are semantic versions. Re-run the source builder." >&2
    return 1
  fi

  printf '%s' "${raw}"
}

# version_gate - Checks A and B. Called bare so errexit and the ERR trap apply.
version_gate() {
  local bundle target installed

  # Capturing stdout means this call cannot be bare, so read_bundle_version checks every
  # command in its body explicitly rather than relying on the errexit that a function on
  # the left of `||` does not get. Its diagnostics go to stderr, so they are not swallowed
  # by the substitution.
  bundle="$(read_bundle_version)" || return 1
  target="$(norm_version "${ACCELERATOR_VERSION}")"

  # Check A - bundle identity: did the source builder produce what we asked for?
  if [ "${bundle}" != "${target}" ]; then
    echo "ERROR: bundle contains LZA ${bundle} but LzaVersion is ${target}." >&2
    echo "The bundle in the source bucket was built for a different release than this stack" >&2
    echo "is configured to validate against." >&2
    echo "Re-run ${ACCELERATOR_PREFIX:-AWSAccelerator}-ConfigValidatorSourceBuilder to rebuild the" >&2
    echo "bundle for ${target}, or correct the LzaVersion stack parameter to match the bundle." >&2
    return 1
  fi
  echo "Version check A passed: bundle is LZA ${bundle}, matching LzaVersion."

  # Check B - environment alignment: does it match the LZA actually installed?
  #
  # Requirement 7.7. Empty means the PARAMETER_STORE lookup produced nothing usable:
  # InstallerStackName does not match a deployed installer stack, the parameter was
  # deleted, or the role lacks ssm:GetParameter on it. None of those are "no installed
  # version to compare against, carry on" - they are "the comparison did not happen", and
  # the old `-n` guard turned exactly that state into a silent pass.
  installed="$(norm_version "${ACCELERATOR_PIPELINE_VERSION}")"
  if [ -z "${installed}" ]; then
    echo "ERROR: could not resolve the installed LZA version from" >&2
    echo "  ${ACCELERATOR_SSM_PARAM_NAME_PREFIX:-/accelerator}/<InstallerStackName>/version" >&2
    echo "Confirm the InstallerStackName stack parameter matches your deployed installer" >&2
    echo "stack (default AWSAccelerator-InstallerStack) and that the validation role holds" >&2
    echo "ssm:GetParameter on that path. Failing closed: an unresolved installed version is" >&2
    echo "an unperformed check, not a passed one." >&2
    return 1
  fi
  if [ "${bundle}" != "${installed}" ]; then
    echo "ERROR: validating against LZA ${bundle}, but ${installed} is installed." >&2
    echo "Schema and synthesis results from ${bundle} do not describe what ${installed} will" >&2
    echo "deploy. Set LzaVersion to ${installed}, re-run the source builder, and validate again -" >&2
    echo "or upgrade the installed accelerator first." >&2
    return 1
  fi
  echo "Version check B passed: installed LZA is ${installed}."
  echo "Version gate passed: bundle, LzaVersion and installed accelerator all agree on ${bundle}."
}

# ---------------------------------------------------------------------------
# Fetch the pull request archive and populate CONFIG_DIR. Runs before any layer:
# every layer reads CONFIG_DIR, so intake either succeeds or nothing runs.
#
# Called bare. `download_and_extract_pr_archive || exit 1` would read as more defensive
# but is the opposite: errexit is suppressed inside a function called on the left of `||`,
# so a failing command in the middle of intake would be skipped over. Bare, `set -e` plus
# the ERR trap turn any failure into an exit that names the line - and, because intake runs
# under the layer-0 band the trap defaults to, into a `##LAYER|0|archive-intake|FAIL` row.
# ---------------------------------------------------------------------------
download_and_extract_pr_archive

# ---------------------------------------------------------------------------
# LAYER 1: YAML Syntax Validation (yamllint)
# ---------------------------------------------------------------------------
layer_begin 1 "YAML Syntax Validation (yamllint)" yamllint
echo "Rules: ${YAMLLINT_CONFIG}"
if ! yamllint -c "${YAMLLINT_CONFIG}" "${CONFIG_DIR}/"; then
  echo "ERROR: YAML syntax validation failed."
  layer_result 1 yamllint FAIL
  exit 1
fi
echo "PASS: YAML syntax validation succeeded."
layer_result 1 yamllint PASS
print_time

# ---------------------------------------------------------------------------
# Fetch, verify and extract the pre-built LZA source bundle, then gate on its version.
#
# Both called bare so that errexit and the ERR trap apply; see the functions' comments.
# The gate has to follow extraction because it reads the bundle's own source/package.json,
# and it precedes everything below because everything below runs code out of that bundle.
#
# The marker name for this band is 'lza-bundle', not 'validate-config': everything from here
# to the `yarn validate-config` call is bundle intake, digest verification, the version gate
# and the build, and if one of those fails the ERR trap emits `##LAYER|2|lza-bundle|FAIL`.
# The `layer_result 2 validate-config` calls below name the step that actually ran the
# validator, so the summary row distinguishes "the bundle never got as far as running" from
# "the validator ran and rejected the configuration".
# ---------------------------------------------------------------------------
layer_begin 2 "LZA Schema & Cross-Reference Validation" lza-bundle

download_and_verify_lza_bundle

version_gate

# ---------------------------------------------------------------------------
# Assume the synth role for AWS API access (validate-config + cdk synth).
# LZA reads real AWS Organizations / DynamoDB / SSM state during validation.
#
# Unconditional. ACCELERATOR_SYNTH_ROLE_ARN was validated at the top of the script - present
# and ARN-shaped - so there is no "no role configured" case to skip for: the layers below run
# the LZA bundle, and they run it as the synth role or the build fails before they start.
# ---------------------------------------------------------------------------
echo "Assuming synth role: ${ACCELERATOR_SYNTH_ROLE_ARN}"
CREDS=$(aws sts assume-role --role-arn "${ACCELERATOR_SYNTH_ROLE_ARN}" --role-session-name config-validator-synth --output json)
AWS_ACCESS_KEY_ID=$(echo "${CREDS}" | jq -r '.Credentials.AccessKeyId')
AWS_SECRET_ACCESS_KEY=$(echo "${CREDS}" | jq -r '.Credentials.SecretAccessKey')
AWS_SESSION_TOKEN=$(echo "${CREDS}" | jq -r '.Credentials.SessionToken')
export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
export ACCOUNT_ID
export AWS_DEFAULT_REGION

cd "${LZA_WORK_DIR}/lza-source/source"

# Skip install/build if the bundle is pre-built (dist/ present)
if [ -d "packages/@aws-accelerator/accelerator/dist" ]; then
  echo "Pre-built bundle detected - skipping install and build."
else
  echo "Installing dependencies and compiling packages..."
  yarn install --frozen-lockfile --silent
  yarn build
fi

# Run LZA's own validator exactly as the pipeline's prepare stage does.
# ACCELERATOR_STAGE=prepare makes validate-config take the same code path as the
# real pipeline (including config-table lookups against the deployed environment).
echo "Executing yarn validate-config against: ${CONFIG_DIR}"
if ! ACCELERATOR_STAGE=prepare LOG_LEVEL=info yarn validate-config "${CONFIG_DIR}"; then
  echo "ERROR: Schema and cross-reference validation failed."
  layer_result 2 validate-config FAIL
  exit 1
fi
echo "PASS: Schema and cross-reference validation succeeded."
layer_result 2 validate-config PASS
print_time

# ---------------------------------------------------------------------------
# LAYER 3: Concurrent Dry-Run CDK Synthesis
# ---------------------------------------------------------------------------
layer_begin 3 "Concurrent Dry-Run CDK Synthesis" cdk-synth

# ---------------------------------------------------------------------------
# Cross-account lookup notice (Requirement 1.7, design D3)
#
# With EnableCrossAccountLookups=false - the default, and the whole point of Phase 1 - the
# synth role holds no sts:AssumeRole into member accounts. LZA's getCentralLogBucketKmsKeyArn
# (accelerator/lib/accelerator.ts:1213-1241) still attempts the cross-account SSM read, and on
# failure logs at ERROR level and returns uuidv4(), so synthesis continues with a placeholder
# KMS ARN in the template and the stage reports success.
#
# The notice exists because of what an operator does with an unexplained ERROR line. The
# obvious remedy is to enable cross-account lookups, and that restores the grant that turned
# "can open a pull request" into AdministratorAccess in every account in the organization. So
# this is a security control expressed as a log line: it removes the pressure to reopen the
# escalation path. Requirement 13.4 covers the case where a team enables it deliberately.
#
# Placed here, before the stages start, rather than after the wait loop, because an operator
# reads the log forwards. An explanation printed after the line it explains is only useful to
# someone who already went looking - and by then they may have already decided the build is
# broken. Emitted once, outside the loop: the three stages each run
# setAcceleratorStackProps (app-utils.ts:489) and each log their own copy of the error, and a
# per-stage notice would triple a paragraph that says the same thing three times.
#
# Deliberately not conditional on having *seen* the error line. Detecting it would mean
# capturing and scanning the concurrent stages' interleaved output, which would either buffer
# Layer 3's log until the end - losing the live stream the workflow tails - or race three
# writers for the same pipe. The unconditional notice costs a paragraph on the builds where
# the line does not appear, which is cheaper than either.
# ---------------------------------------------------------------------------
if [ "${ACCELERATOR_ENABLE_CROSS_ACCOUNT_LOOKUPS}" = 'false' ]; then
  echo "NOTICE: cross-account lookups are disabled (EnableCrossAccountLookups=false)."
  echo "Expect one ERROR line per stage below, from LZA itself, reading roughly:"
  echo "  Error getting central log bucket kms key arn: ... using role <managementAccountAccessRole>"
  echo "That line is expected and non-fatal. LZA catches it, substitutes a placeholder KMS key"
  echo "ARN in the synthesized template, and synthesis continues - a stage that hits it still"
  echo "passes. Layer 3 asserts that synthesis succeeds and the stacks are well-formed; it does"
  echo "not compare the placeholder against deployed state, so no check is weakened by it."
  echo "Do NOT set EnableCrossAccountLookups=true to silence this. That grants the synth role"
  echo "sts:AssumeRole into every account in the organization, and the role name it assumes is"
  echo "dictated by globalConfig.managementAccountAccessRole in the configuration being"
  echo "validated - AWSControlTowerExecution, which carries AdministratorAccess, in a Control"
  echo "Tower organization. Enable it only for resourcePolicyEnforcement network-perimeter"
  echo "VPC/VPCE lookups, which are the only lookups that fail hard without it."
fi

cd "${LZA_WORK_DIR}/lza-source/source/packages/@aws-accelerator/accelerator"

STAGES=("prepare" "security" "customizations")
PIDS=()
STAGE_STATUS=0

for STAGE in "${STAGES[@]}"; do
  echo "Starting background synthesis for stage: [ ${STAGE} ]"
  yarn run ts-node --transpile-only cdk.ts synth \
    --stage "${STAGE}" \
    --config-dir "${CONFIG_DIR}" \
    --partition "${PARTITION}" \
    --account "${ACCOUNT_ID}" \
    --region "${AWS_DEFAULT_REGION}" &
  PIDS+=($!)
done

echo "Waiting for all stages to complete..."
for i in "${!PIDS[@]}"; do
  if wait "${PIDS[$i]}"; then
    echo "PASS: Synthesis succeeded for stage: [ ${STAGES[$i]} ]"
  else
    echo "ERROR: Synthesis failed for stage: [ ${STAGES[$i]} ]"
    STAGE_STATUS=1
  fi
done

if [ "${STAGE_STATUS}" -ne 0 ]; then
  echo "Validation failed due to one or more synthesis errors."
  layer_result 3 cdk-synth FAIL
  exit 1
fi
layer_result 3 cdk-synth PASS

SYNTH_OUT="$(pwd)/cdk.out"

# ---------------------------------------------------------------------------
# LAYER 4: cfn-guard policy compliance (Requirements 2.4, 8.1, 8.2, 8.3, 8.6, design §8)
#
# Two changes from what was here before, and they are the point of this layer.
#
# 1. The rules come from ${TOOLING_DIR}/guard-rules, never from ${CONFIG_DIR}
#    (Requirement 2.4). Reading them from the pull request meant the submission supplied
#    the policy it was being measured against: deleting guard-rules/ from a branch turned
#    the compliance layer off, and editing a rule in the same commit that violated it made
#    the violation pass. A control the subject can edit is not a control. TOOLING_DIR is
#    staged by the buildspec from the source bucket's `tooling/` prefix, which only the
#    publisher can write.
#
# 2. Every branch fails closed. Previously all three unavailability cases printed SKIP and
#    let the build go green, so a network failure in the cfn-guard install - which used to
#    end in `|| echo` - silently converted the policy gate into a no-op and nobody could
#    tell from the result. A green check has to mean the rules were evaluated.
#
# The distinction that decides each branch is *configured but unavailable* versus *not
# configured* (design D4), and the two are not collapsed:
#
#   rules  binary  synth   REQUIRED   result           reason
#   ------ ------- ------- ---------- ---------------- --------------------------------
#   yes    yes     yes     any        PASS or FAIL     rules evaluated; cfn-guard decides
#   yes    yes     no      any        FAIL exit 1      R8.2 nothing to evaluate against
#   yes    no      any     any        FAIL exit 1      R8.1 rules adopted, cannot run
#   no     any     any     true       FAIL exit 1      R8.6 layer asserted mandatory
#   no     any     any     false      NOT_CONFIGURED   R8.3 layer not adopted; continue
#
# Note what REQUIRED does *not* do: it does not gate the missing-binary or missing-synth
# branches. GuardRulesRequired=false means "we have not adopted Layer 4", not "evaluate
# the rules we published only if it happens to be convenient". Once rules exist in the
# trusted prefix, the layer is adopted, and an adopted layer that cannot run is a build
# failure - otherwise the gate reports success having evaluated nothing, which is the
# original defect wearing a parameter.
#
# The missing-synth-output branch is kept separate from the absent-rule-set branch on
# purpose. No rules is a statement about policy adoption; no cdk.out is a statement about
# Layer 3 - it produced nothing despite reporting success, which is an infrastructure
# fault in the validator and needs its own diagnostic rather than being reported as "no
# rules configured".
# ---------------------------------------------------------------------------
layer_begin 4 "CFN Guard Policy Compliance" cfn-guard

readonly GUARD_RULES_DIR="${TOOLING_DIR}/guard-rules"

# rules_present - true when the trusted prefix carries at least one .guard file.
#
# `find -print -quit` rather than a glob or `ls`: the publisher's `aws s3 sync` preserves
# any subdirectory layout under guard-rules/, and cfn-guard's --rules walks a directory
# tree, so a flat glob would report "not configured" for a rule set that cfn-guard would
# have happily evaluated. Reporting a populated rule set as absent is the failure mode
# that matters here, because with GuardRulesRequired=false it is silent.
rules_present() {
  [ -d "${GUARD_RULES_DIR}" ] || return 1
  [ -n "$(find "${GUARD_RULES_DIR}" -type f -name '*.guard' -print -quit 2>/dev/null)" ]
}

# Behaviour change worth a line in the log rather than silence: a configuration repository
# that used to ship its own rules still validates, but those rules are now inert. Without
# this notice the operator sees Layer 4 pass or report "not configured" and reasonably
# concludes their rules ran.
if [ -d "${CONFIG_DIR}/guard-rules" ]; then
  echo "NOTE: the submitted configuration contains guard-rules/, which is ignored."
  echo "Layer 4 reads rules only from the trusted tooling prefix (${GUARD_RULES_DIR}), so a"
  echo "submission cannot alter the policy it is measured against. Publish rules with"
  echo "'make publish-tooling' instead."
fi

if ! rules_present; then
  # Not configured. The only branch that can continue, and only because a team that has
  # not adopted Layer 4 should not be blocked by it (Requirement 8.3).
  if [ "${ACCELERATOR_GUARD_RULES_REQUIRED}" = 'true' ]; then
    echo "ERROR: GuardRulesRequired=true but no *.guard rules were found in ${GUARD_RULES_DIR}." >&2
    echo "This deployment asserts that the policy compliance layer is mandatory, so an" >&2
    echo "absent rule set is a failure rather than a skip. Publish rules to the source" >&2
    echo "bucket's tooling/guard-rules/ prefix ('make publish-tooling'), or set the" >&2
    echo "GuardRulesRequired stack parameter to false." >&2
    layer_result 4 cfn-guard FAIL
    exit 1
  fi
  echo "NOT CONFIGURED: no *.guard rules in ${GUARD_RULES_DIR}, so there is no policy to"
  echo "evaluate. Validation continues (GuardRulesRequired=false). Set GuardRulesRequired=true"
  echo "once rules are published to make an absent rule set a failure."
  layer_result 4 cfn-guard NOT_CONFIGURED
elif ! command -v cfn-guard >/dev/null 2>&1; then
  echo "ERROR: guard rules are present in ${GUARD_RULES_DIR} but cfn-guard is not on PATH." >&2
  echo "Failing closed. This layer is adopted - rules exist in the trusted prefix - so the" >&2
  echo "build cannot report success having evaluated none of them. The binary is installed" >&2
  echo "by tooling/install-cfn-guard.sh in the buildspec's install phase, which no longer" >&2
  echo "swallows its own failure; check that phase's log for a download or checksum error." >&2
  layer_result 4 cfn-guard FAIL
  exit 1
elif [ ! -d "${SYNTH_OUT}" ]; then
  echo "ERROR: guard rules are present but there is no synth output at ${SYNTH_OUT}." >&2
  echo "Failing closed. This is not an absent rule set: Layer 3 reported success and yet" >&2
  echo "produced no CloudFormation templates, so there is nothing for the rules to be" >&2
  echo "evaluated against and a pass would describe an empty input. Treat it as a" >&2
  echo "validator fault - check Layer 3's output above for a synthesis that wrote its" >&2
  echo "templates elsewhere." >&2
  layer_result 4 cfn-guard FAIL
  exit 1
else
  echo "Running cfn-guard against ${SYNTH_OUT} with trusted rules in ${GUARD_RULES_DIR}"
  if cfn-guard validate --data "${SYNTH_OUT}" --rules "${GUARD_RULES_DIR}" --show-summary fail; then
    echo "PASS: All CFN Guard rules satisfied."
    layer_result 4 cfn-guard PASS
  else
    echo "ERROR: CFN Guard policy violations detected."
    layer_result 4 cfn-guard FAIL
    exit 1
  fi
fi
print_time

echo "=========================================================="
echo "SUCCESS: All LZA configurations validated and synthesized."
print_time
echo "=========================================================="
