# Requirements: Validator Security Hardening

## Introduction

A security review of the LZA Config Validator (conducted against AWS best practices and the
Landing Zone Accelerator v1.16 source under `lza-source/`) identified a complete privilege
escalation chain from "can open a pull request" to `AdministratorAccess` in every account in
the organization, three controls that report success without verifying anything, several IAM
over-grants, unverified supply-chain inputs, and a set of missing enterprise operational
controls.

This spec remediates every finding from that review **with one explicit exclusion**: migrating
GitHub Actions from a long-lived IAM access key to GitHub OIDC federation is out of scope. The
IAM user and access key are retained. Because that credential remains the weakest link, this
spec adds compensating controls that make a leaked key materially less dangerous (Requirements
3, 6, and 13) rather than leaving the risk unaddressed.

### Threat model

The primary adversary is an actor who can either (a) open a pull request against the LZA
configuration repository, or (b) obtain the `AWS_SECRET_ACCESS_KEY` stored in GitHub secrets.
Both are realistic in an enterprise where the platform team is broader than the set of
organization administrators. The security objective is that neither capability yields write
access to any AWS resource, and that neither yields read access beyond the configuration
metadata validation genuinely requires.

### Scope

In scope: `lza-config-validator.yaml`, `buildspec.yml`, `scripts/validate-config-pr.sh`,
`scripts/lza-uninstall.sh`, `.github/workflows/*.yml`, `guard-rules/`, `Makefile`, `tests/`,
`README.md`, and one new member-account CloudFormation template.

Out of scope: GitHub OIDC federation; re-authoring the template as a CDK
`@aws-accelerator/config-validator` package (tracked separately in
`docs/lza-native-design.md` R1(a)); Bedrock-based projects in `docs/project-1-*` and
`docs/project-2-*`.

### Terminology

- **Tooling account** — the AWS account where `lza-config-validator.yaml` is deployed.
- **Trusted content** — files whose contents are controlled by the platform team and cannot be
  modified by a pull request (the CloudFormation template, and objects in the source bucket).
- **Untrusted content** — the pull request archive. Treated as data only.

---

## Requirement 1: Remove the cross-account privilege escalation path

**User story:** As a platform security engineer, I want the validator's synth role to be unable
to reach administrative credentials in member accounts, so that compromising the validator
cannot compromise the organization.

The synth role currently grants `sts:AssumeRole` on
`arn:${AWS::Partition}:iam::*:role/${ManagementAccountAccessRole}` with no conditions. The
default value, `AWSControlTowerExecution`, carries `AdministratorAccess` and trusts the
management account, so this single statement converts any code execution in the validator into
organization-wide administrator access.

Investigation of the LZA source established that this grant is usually unnecessary:

- `getCentralLogBucketKmsKeyArn` (`accelerator/lib/accelerator.ts:1213-1241`) catches all
  errors and returns a placeholder UUID, so denying the assume degrades gracefully.
- `loadVpcIds` / `loadVpcEndpointIds` (`accelerator/utils/app-utils.ts:497-545`) iterate an
  account list derived from `securityConfig.resourcePolicyEnforcement` network-perimeter
  lookups. When a configuration does not use that feature the list is empty and no
  cross-account call is made.

### Acceptance criteria

1. The system SHALL introduce an `EnableCrossAccountLookups` parameter with allowed values
   `true` and `false`, defaulting to `false`.
2. WHEN `EnableCrossAccountLookups` is `false` THEN the synth role policy SHALL NOT contain any
   `sts:AssumeRole` statement targeting another account.
3. WHEN `EnableCrossAccountLookups` is `true` THEN the `sts:AssumeRole` statement SHALL include
   a `StringEquals` condition on `aws:ResourceOrgID` bound to the `OrganizationId` parameter.
4. IF `EnableCrossAccountLookups` is `true` AND `OrganizationId` is empty THEN stack creation
   SHALL fail at parameter-validation time via an `AWS::CloudFormation::Interface`-documented
   `CfnRule` assertion, rather than deploying an unconditioned wildcard grant.
5. The template SHALL document, in the parameter description, that the assumed role name is
   dictated by `globalConfig.managementAccountAccessRole` in the configuration under
   validation and therefore cannot be narrowed to a read-only role without loss of synth
   fidelity.
6. A new member-account template SHALL be provided that creates a read-only role suitable for
   `globalConfig.managementAccountAccessRole` in validation-only organizations, granting no
   more than `ec2:DescribeVpcs`, `ec2:DescribeVpcEndpoints`, `ssm:GetParameter`,
   `ssm:GetParameters`, and `sts:GetCallerIdentity`.
7. WHEN cross-account lookups are disabled and a synthesized stage emits the central-log KMS
   placeholder warning THEN the validation script SHALL surface a single explanatory notice, so
   operators do not mistake the LZA error log line for a validation failure.

---

## Requirement 2: Prevent pull request content from controlling build execution

**User story:** As a reviewer, I want the commands that run inside CodeBuild to be fixed by the
platform team, so that a pull request can be validated without being executed.

`ConfigValidatorProject` sets `Source.BuildSpec: buildspec.yml`, which CloudFormation resolves
as a path relative to the source root. The source is the pull request archive, so the pull
request supplies the commands. The workflow's `paths:` trigger list includes both
`buildspec.yml` and `scripts/validate-config-pr.sh`, and its packaging step copies
`scripts/*.sh` into the archive — which also ships `lza-uninstall.sh` into a credentialed
build environment.

### Acceptance criteria

1. The `ConfigValidatorProject` SHALL define its buildspec inline within
   `lza-config-validator.yaml`, matching the pattern already used by
   `ConfigValidatorSourceBuilderProject` and by upstream LZA (`accelerator/lib/pipeline.ts`
   uses `BuildSpec.fromObjectToYaml` exclusively).
2. The validation script SHALL be retrieved from the source bucket at a platform-team-managed
   key, and SHALL NOT be executed from the pull request archive.
3. The pull request archive SHALL be extracted to a directory that is separate from the working
   directory containing the validation script and the LZA source bundle.
4. `guard-rules/*.guard` SHALL be retrieved from the source bucket, not from the pull request
   archive.
5. `buildspec.yml` SHALL be removed from the repository root, and `Makefile` and
   `.github/workflows/ci.yml` SHALL be updated so that no lint target references it.
6. The workflow packaging step SHALL exclude `.github/`, `scripts/`, and `docs/` from the
   archive.
7. The workflow `paths:` trigger SHALL no longer reference `buildspec.yml` or
   `scripts/validate-config-pr.sh`.
8. The `README.md` "Add Files to Your Configuration Repository" step SHALL list only the
   workflow file.

---

## Requirement 3: Remove `codebuild:StartBuild` from the CI identity

**User story:** As a platform security engineer, I want a leaked GitHub secret to be unable to
execute arbitrary commands in AWS, so that the retained long-lived access key is not a remote
code execution primitive.

`codebuild:StartBuild` accepts `buildspecOverride`, `sourceLocationOverride`, `imageOverride`,
and `privilegedModeOverride`. CodeBuild exposes no IAM condition keys for these, so granting
`codebuild:StartBuild` on a project is equivalent to granting arbitrary code execution as that
project's service role. Because GitHub OIDC is out of scope, this grant must be removed rather
than better authenticated.

### Acceptance criteria

1. The CI identity's policy SHALL NOT include `codebuild:StartBuild`.
2. Validation runs SHALL be triggered by an EventBridge rule that reacts to the pull request
   archive being written to the validation bucket.
3. The EventBridge rule SHALL pass the S3 object key to the build as an environment variable
   override, and SHALL NOT pass a buildspec, image, or source-location override.
4. The inline buildspec SHALL reject any object key that does not match
   `^prs/[0-9]+/[0-9a-f]{40}\.zip$` before using it in any command.
5. The CI identity SHALL retain only `s3:PutObject`, `codebuild:BatchGetBuilds`,
   `codebuild:ListBuildsForProject`, and `logs:GetLogEvents`.
6. The workflow SHALL locate the triggered build by correlating the object key it uploaded
   against the environment variables reported by `codebuild:BatchGetBuilds`.
7. IF no matching build appears within a bounded discovery window THEN the workflow SHALL fail
   with a diagnostic message rather than waiting indefinitely.
8. The validation bucket SHALL have EventBridge notifications enabled.

---

## Requirement 4: Reduce the synth role to the measured minimum

**User story:** As a platform security engineer, I want the synth role's permissions to match
what `validate-config` and `cdk synth` actually call, so that a compromise of the validator
yields the least possible information disclosure.

Permissions were measured against the LZA source rather than inferred. Findings: only
`ListAccounts` and the OU-traversal calls are used from Organizations; only `dynamodb:Query` is
used (`accounts-config.ts:463-464`), and only for the `security` and `customizations` stages
because `shouldLookupDynamoDb` (`accelerator/lib/accelerator.ts:1265-1283`) excludes `prepare`;
`kms:GenerateDataKey` is never called; SSM replacement lookups
(`config/lib/replacements-config.ts:143-165`) may reference paths outside the accelerator
namespace.

### Acceptance criteria

1. The Organizations statement SHALL be reduced to `ListAccounts`, `ListRoots`,
   `ListOrganizationalUnitsForParent`, `ListChildren`, and `ListAccountsForParent`.
2. The DynamoDB statement SHALL grant only `dynamodb:Query`.
3. The system SHALL provide a `SkipDynamoDbLookup` parameter that, when `true`, sets
   `ACCELERATOR_SKIP_DYNAMODB_LOOKUP=true` on the project and omits the DynamoDB statement
   entirely.
4. The KMS statement SHALL grant only `kms:Decrypt` and `kms:DescribeKey`, and SHALL carry a
   `StringEquals` condition on `kms:ViaService` limited to the SSM and DynamoDB service
   principals for the deployment region.
5. The SSM statement SHALL accept an `AdditionalSsmReadPaths` parameter (a comma-delimited list,
   default empty) so configurations using `replacements-config.yaml` lookups outside
   `${AcceleratorSsmPrefix}` can be supported without widening the default grant.
6. `ec2:DescribeRegions`, `ec2:DescribeAvailabilityZones`, and `sts:GetCallerIdentity` SHALL
   retain `Resource: '*'`, and the existing `cfn_nag` suppression SHALL be updated to cite only
   the statements that still require it.
7. Every `cfn_nag` suppression reason in the template SHALL accurately describe the statements
   that remain after this requirement is implemented.

---

## Requirement 5: Add confused-deputy protection to service trust policies

**User story:** As a platform security engineer, I want each role to be assumable only by the
specific CodeBuild project it belongs to, so that another project in the same account cannot
borrow it.

`ConfigValidatorRole` and `SourceBuilderRole` both trust `codebuild.amazonaws.com`
unconditionally. The tooling account may run other CodeBuild projects, including the LZA
pipeline itself.

### Acceptance criteria

1. Each role trusting `codebuild.amazonaws.com` SHALL include a `StringEquals` condition on
   `aws:SourceAccount` bound to `AWS::AccountId`.
2. Each role trusting `codebuild.amazonaws.com` SHALL include an `ArnLike` condition on
   `aws:SourceArn` bound to its own project ARN.
3. The project ARN in the trust condition SHALL be constructed with `!Sub` from the project
   name so that no circular resource dependency is introduced.
4. The synth role's inert `ArnLike` condition on `aws:PrincipalArn` SHALL either be removed or
   retained with an inline comment recording that the exact-ARN `Principal` already constrains
   the trust and the condition is defence in depth only.

---

## Requirement 6: Scope and rotate the CI identity's credentials

**User story:** As a platform operator, I want to rotate the GitHub Actions access key without
recreating the stack, and I want the key's blast radius bounded, so that retaining a long-lived
credential is an accepted risk rather than an unbounded one.

### Acceptance criteria

1. `s3:PutObject` for the CI identity SHALL be scoped to `${ValidationBucket.Arn}/prs/*`.
2. `logs:GetLogEvents` SHALL remain scoped to the validation project's log group.
3. The system SHALL provide an `AccessKeySerial` numeric parameter wired to the
   `AWS::IAM::AccessKey` `Serial` property, so that incrementing it rotates the key on stack
   update.
4. The `README.md` SHALL document the rotation procedure and SHALL state that the access key is
   a long-lived credential whose compromise grants the ability to submit archives for
   validation and read validation logs, and no other capability.
5. The Secrets Manager secret SHALL carry a `Description` recording which stack update serial
   produced the current key value.

---

## Requirement 7: Restore a functioning LZA version gate

**User story:** As a platform operator, I want validation to fail when the validator is
targeting a different LZA version than the one installed, so that the gate the README
advertises actually exists.

The current gate compares `ACCELERATOR_VERSION` (`!Ref LzaVersion`) against
`ACCELERATOR_PIPELINE_VERSION`, which is a `PARAMETER_STORE` read of
`${AcceleratorSsmPrefix}/config-validator/version` — a parameter this same stack writes from
`!Ref LzaVersion`. Both operands are the same value, so the comparison can never fail.
Upstream's equivalent (`accelerator/scripts/prepare-stage.sh`) compares the source tree's
`package.json` version against the installer stack's SSM parameter
(`installer/lib/installer-stack.ts:617`).

### Acceptance criteria

1. The system SHALL introduce an `InstallerStackName` parameter defaulting to
   `AWSAccelerator-InstallerStack`.
2. `ACCELERATOR_PIPELINE_VERSION` SHALL be sourced from
   `${AcceleratorSsmPrefix}/${InstallerStackName}/version`.
3. The `ConfigValidatorRole` SHALL be granted `ssm:GetParameter` on that parameter path.
4. The script SHALL perform a bundle-identity check: the version in the extracted bundle's
   `source/package.json` SHALL equal `ACCELERATOR_VERSION`, and WHEN it does not THEN
   validation SHALL fail with a message directing the operator to re-run the source builder.
5. The script SHALL perform an environment-alignment check: the bundle version SHALL equal
   `ACCELERATOR_PIPELINE_VERSION`, and WHEN it does not THEN validation SHALL fail with a
   message naming both versions.
6. Both checks SHALL normalize a leading `v` before comparison.
7. IF `ACCELERATOR_PIPELINE_VERSION` cannot be resolved THEN validation SHALL fail closed with
   a diagnostic, and SHALL NOT silently skip the check.
8. A unit test SHALL assert that the two version-gate comparisons draw from different sources,
   so the tautology cannot regress.

---

## Requirement 8: Make the policy compliance layer fail closed

**User story:** As a compliance owner, I want Layer 4 to fail the build when it cannot run, so
that a green check means the rules were evaluated.

Layer 4 currently skips when `cfn-guard` is absent, and the buildspec's installer ends in
`|| echo "cfn-guard install skipped"`. A network failure therefore turns the policy gate into a
no-op and the build passes. Separately, the rules are read from `${CONFIG_DIR}/guard-rules`,
so a pull request can delete or weaken the rules that judge it.

### Acceptance criteria

1. WHEN guard rules are present AND `cfn-guard` is unavailable THEN validation SHALL exit
   non-zero.
2. WHEN guard rules are present AND no synth output directory exists THEN validation SHALL exit
   non-zero.
3. WHEN no guard rules are configured THEN Layer 4 SHALL be reported as "not configured" and
   validation SHALL continue.
4. The `cfn-guard` installation step SHALL NOT swallow its own failure.
5. Guard rules SHALL be read from a platform-team-controlled location in the source bucket.
6. The system SHALL provide a `GuardRulesRequired` parameter that, when `true`, causes
   validation to fail if no rules are found — so an organization can assert that the policy
   layer is mandatory.
7. `guard-rules/README.md` SHALL be updated to describe fail-closed behaviour and the trusted
   rule source, replacing the current description of skip-on-absence as a feature.

---

## Requirement 9: Verify the integrity of the pre-built source bundle

**User story:** As a platform security engineer, I want the code that runs with the validator's
credentials to be verified before execution, so that the source bucket is a controlled supply
chain rather than an implicit trust boundary.

### Acceptance criteria

1. The source builder SHALL compute the SHA-256 digest of the bundle it uploads and SHALL write
   it to `${AcceleratorSsmPrefix}/config-validator/source-digest`.
2. The validation script SHALL download the bundle to a file, compute its SHA-256 digest,
   compare it against that SSM parameter, and SHALL exit non-zero on mismatch before extracting
   or executing anything.
3. Extraction SHALL use `--no-same-owner` and SHALL reject absolute and parent-relative paths.
4. Extraction SHALL NOT redirect `stderr` to `/dev/null`.
5. The unauthenticated `git clone` fallback SHALL be removed.
6. The script SHALL use `set -euo pipefail`.
7. The source bucket SHALL apply a bucket policy statement denying `s3:PutObject` from any
   principal other than the source builder role.
8. The `ConfigValidatorRole` SHALL be granted `ssm:GetParameter` on the digest parameter path.

---

## Requirement 10: Guard against deployment into the management account

**User story:** As a platform operator, I want the stack to refuse to deploy into the
organization management account by default, so that the highest-value account does not host a
build service.

### Acceptance criteria

1. The system SHALL introduce a `ManagementAccountId` parameter.
2. IF `ManagementAccountId` equals `AWS::AccountId` AND an
   `AllowManagementAccountDeployment` parameter is `false` THEN stack creation SHALL fail via a
   `CfnRule` assertion whose message explains the recommendation.
3. `AllowManagementAccountDeployment` SHALL default to `false`.
4. The `README.md` deployment section SHALL recommend a dedicated tooling account and SHALL
   explain the reasoning, replacing the current "Management Account (or delegated admin)"
   guidance.

---

## Requirement 11: Harden both S3 buckets

**User story:** As a platform operator, I want the validator's buckets to follow AWS S3
defaults for ownership, logging, lifecycle, and stack deletion, so they do not become a cost or
audit gap.

### Acceptance criteria

1. Both buckets SHALL set `OwnershipControls` to `BucketOwnerEnforced`.
2. Both buckets SHALL declare `UpdateReplacePolicy: Retain` and a `DeletionPolicy` chosen per
   bucket, with the validation bucket set to `Delete` and the source bucket set to `Retain`.
3. Both bucket policies SHALL add a statement denying `s3:PutObject` when
   `s3:x-amz-server-side-encryption` is absent or not `AES256`, alongside the existing TLS
   denial.
4. The validation bucket lifecycle configuration SHALL include an
   `AbortIncompleteMultipartUpload` rule.
5. The source bucket SHALL include a lifecycle rule expiring noncurrent object versions after a
   configurable number of days.
6. The system SHALL create a dedicated server access logging bucket and SHALL enable access
   logging on both functional buckets.
7. The access logging bucket SHALL itself block public access, enforce TLS, and set
   `BucketOwnerEnforced`.

---

## Requirement 12: Add log retention and build concurrency limits

**User story:** As a platform operator, I want bounded log retention and bounded build
concurrency, so that costs are predictable and pull request volume cannot fan out without limit.

### Acceptance criteria

1. The system SHALL declare an explicit `AWS::Logs::LogGroup` for each CodeBuild project.
2. Each log group SHALL set `RetentionInDays` from a `LogRetentionDays` parameter.
3. Each project SHALL set `LogsConfig.CloudWatchLogs` naming its own log group.
4. The `ConfigValidatorRole` CloudWatch Logs statement SHALL be scoped to the validation
   project's log group ARN, replacing the current `/aws/codebuild/*` wildcard.
5. Both projects SHALL set `ConcurrentBuildLimit` from a parameter.
6. Both projects SHALL set `QueuedTimeoutInMinutes`.
7. The `README.md` cost table SHALL be annotated with the concurrency limit that bounds it.

---

## Requirement 13: Detect privileged and anomalous validator activity

**User story:** As a security operations engineer, I want to be alerted when the validator is
used in a way validation does not require, so that the residual risk of the retained access key
is monitored.

### Acceptance criteria

1. The system SHALL create an SNS topic for validator security notifications, encrypted with a
   KMS key, with a `NotificationEmail` parameter.
2. The system SHALL create an EventBridge rule matching CloudTrail `StartBuild` events on the
   validation project where any of `buildspecOverride`, `imageOverride`,
   `privilegedModeOverride`, or `sourceLocationOverride` is present, targeting that topic.
3. The system SHALL create an EventBridge rule matching CloudTrail `AssumeRole` events whose
   `requestParameters.roleArn` is the synth role and whose source identity is not the
   validation project's role, targeting that topic.
4. WHEN `EnableCrossAccountLookups` is `true` THEN the system SHALL additionally create a rule
   matching `AssumeRole` events originating from the synth role, targeting that topic.
5. All detection resources SHALL be conditional on an `EnableSecurityNotifications` parameter
   defaulting to `true`.
6. The `README.md` SHALL state the prerequisite that a CloudTrail trail delivering management
   events must exist in the deployment region for these rules to fire.

---

## Requirement 14: Harden the uninstall script

**User story:** As a platform operator, I want `lza-uninstall.sh` to avoid leaving
administrative roles behind, to avoid deleting policies it did not create, and to avoid `eval`,
so that a teardown cannot become an incident.

### Acceptance criteria

1. The script SHALL register a `trap` on `EXIT`, `INT`, and `TERM` that removes the temporary
   CloudFormation deletion role in every account it was created in.
2. The temporary deletion role's trust policy SHALL include a `StringEquals` condition on
   `aws:SourceAccount`.
3. The temporary deletion role SHALL be granted a scoped inline policy sufficient for stack
   deletion rather than the `AdministratorAccess` managed policy.
4. `teardown_org_policies` SHALL only consider policies whose name begins with the configured
   `--prefix`, and SHALL print its warning before performing any deletion.
5. `run_del` and `run_act` SHALL execute commands via bash arrays rather than `eval`.
6. The confirmation prompt SHALL require the operator to type the management account ID.
7. `is_validator` SHALL match validator resources by prefix-anchored pattern rather than
   unanchored substring.
8. WHEN the script removes a bucket policy in order to delete a bucket THEN it SHALL log that
   it has done so, naming the bucket.
9. `--include-security-services` SHALL require a second, distinct confirmation.
10. The script's header comment SHALL document the scoped deletion role and the prefix-filtered
    policy behaviour.

---

## Requirement 15: Pin third-party dependencies

**User story:** As a platform security engineer, I want every externally fetched dependency
pinned and, where possible, verified, so that CI is reproducible and not exposed to mutable
upstream refs.

### Acceptance criteria

1. All GitHub Actions in both workflows SHALL be pinned to a full commit SHA, with the
   human-readable version retained in a trailing comment.
2. `stelligent/cfn_nag@master` SHALL be pinned to a commit SHA.
3. The `cfn-guard` installer SHALL be fetched from a pinned release tag and its checksum
   verified before execution.
4. `yamllint`, `yarn`, and `cfn-lint` SHALL be installed at pinned versions.
5. Pinned versions SHALL be declared in one place per workflow so that upgrades are a
   single-line change.

---

## Requirement 16: Improve workflow reliability and reviewer feedback

**User story:** As a reviewer, I want the pull request check to tell me which layer failed
without opening the CodeBuild console, and I want it to terminate on its own, so that feedback
is fast and runner time is bounded.

### Acceptance criteria

1. Every job in both workflows SHALL set `timeout-minutes`.
2. The build-monitoring loop SHALL enforce an overall deadline and SHALL fail with a diagnostic
   when exceeded.
3. The workflow SHALL write a summary to `$GITHUB_STEP_SUMMARY` naming each validation layer
   and its outcome.
4. WHEN validation fails THEN the summary SHALL include the failing layer's output.
5. The validation script SHALL emit machine-readable layer results to a file that the workflow
   can render, in addition to human-readable log output.
6. The log-streaming implementation SHALL not re-read from the head of the stream on each
   iteration.

---

## Requirement 17: Close verification gaps

**User story:** As a maintainer, I want the invalid-configuration fixture to be exercised
automatically and the lint configuration to be unified, so that the validator's own guarantees
are tested rather than asserted.

`example-config-invalid/` documents a seeded cross-reference defect and its expected Layer 2
failure, but no automated test exercises it — `make test` runs only `tests/test_prefix_naming.py`.
Separately, the script's inline yamllint configuration disables only `line-length` and
`document-start`, whereas `.yamllint.yml` also disables `comments`, `empty-lines`, and
`trailing-spaces` and configures `truthy` and `indentation`, so local and CI Layer 1 results can
diverge.

### Acceptance criteria

1. Layer 1 SHALL read its configuration from a single checked-in file rather than an inline
   rule string.
2. That configuration file SHALL be delivered alongside the validation script from the source
   bucket.
3. `make lint` SHALL include a negative test asserting that validation fails on
   `example-config-invalid/`.
4. `make lint` SHALL include a positive test asserting that Layer 1 passes on `example-config/`.
5. A test SHALL assert that no IAM policy statement in the template combines `Resource: '*'`
   with an action outside a documented allow-list, so future wildcard additions are surfaced.
6. A test SHALL assert that every `sts:AssumeRole` statement in the template either names a
   single-account resource ARN or carries an `aws:ResourceOrgID` condition.
7. `.github/workflows/ci.yml` SHALL run the same targets as `make lint`.

---

## Requirement 18: Correct the documentation's security claims

**User story:** As an evaluator reading the README, I want its security claims to match the
implementation, so that I am not given false assurance.

The README currently states that the engine "is read-only — it never modifies your AWS
environment", describes a "Least-privilege Synth Role", presents the two-role split as
containment, and advertises a "version gate (target vs installed LZA)". Each overstated the
implementation at the time of review.

### Acceptance criteria

1. The README SHALL describe the actual permission set the validator holds, including that it
   reads Organizations, SSM, and DynamoDB metadata.
2. The README SHALL state that the CodeBuild role and the synth role are held by the same
   process and that the split is organizational, not a security boundary.
3. The README SHALL describe the version gate in terms of the two checks specified in
   Requirement 7.
4. The README SHALL include a "Security model and residual risk" section that names the
   retained long-lived access key, states what it can and cannot do, and records the OIDC
   migration as the recommended future step.
5. `docs/lza-native-design.md` SHALL be annotated where its recommendations are superseded by
   this spec, specifically R8 (buildspec placement) and R11 (credentials).
6. `docs/migration-v1-to-v2.md` SHALL be extended with the operator-facing migration steps this
   spec introduces.
