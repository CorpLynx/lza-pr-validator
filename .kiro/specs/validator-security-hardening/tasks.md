# Implementation Plan: Validator Security Hardening

Phases are ordered so that no phase leaves the system less safe than the phase before it.
Phase 1 alone removes the organization-wide escalation path and can ship independently.

Task 3.1 is a gating spike: it must succeed before 3.2–3.6 are built, and its outcome selects
between design options A and B in `design.md` D2.

---

## Phase 1 — Break the escalation path

- [x] 1. Add parameters, conditions, and guardrail rules to `lza-config-validator.yaml`
- [x] 1.1 Add the new parameters
  - Add `ManagementAccountId`, `AllowManagementAccountDeployment`, `InstallerStackName`,
    `LzaHomeRegion`, `EnableCrossAccountLookups`, `SkipDynamoDbLookup`, `AdditionalSsmReadArns`,
    `ToolingPublisherArn`, `GuardRulesRequired`, `AccessKeySerial`, `MaxPrZipMegabytes`,
    `LogRetentionDays`, `ConcurrentBuildLimit`, `SourceNoncurrentVersionExpirationDays`,
    `EnableSecurityNotifications`, `NotificationEmail` per the parameter table in `design.md`
  - Register every new parameter in `AWS::CloudFormation::Interface` `ParameterGroups` and
    `ParameterLabels`
  - Write the `EnableCrossAccountLookups` description to state that the assumed role name is
    dictated by `globalConfig.managementAccountAccessRole` in the config under validation
  - _Requirements: 1.1, 1.5, 4.3, 4.5, 6.3, 8.6, 10.1, 10.3, 12.2, 12.5, 13.1, 13.5_

- [x] 1.2 Add the `Conditions` and `Rules` blocks
  - Add `UseCrossAccount`, `UseDynamoDb`, `HasAdditionalSsmArns`, `HasToolingPublisher`,
    `UseNotifications`, `HasNotificationEmail`, `UseCustomHomeRegion`
  - Add the `CrossAccountRequiresOrgId` rule asserting `OrganizationId` is non-empty when
    cross-account lookups are enabled
  - Add the `NotInManagementAccount` rule asserting `ManagementAccountId != AWS::AccountId`
    unless overridden
  - _Requirements: 1.4, 10.2_

- [x] 2. Rewrite the synth role policy to the measured minimum
- [x] 2.1 Narrow the Organizations, DynamoDB, KMS, and SSM statements
  - Reduce Organizations to `ListAccounts`, `ListRoots`, `ListOrganizationalUnitsForParent`,
    `ListChildren`, `ListAccountsForParent`
  - Reduce DynamoDB to `dynamodb:Query` and wrap the statement in `!If [UseDynamoDb, ...]`
  - Reduce KMS to `kms:Decrypt` and `kms:DescribeKey` with the `kms:ViaService` condition
    covering the deployment region and, when set, `LzaHomeRegion`
  - Add the conditional `SSMParameterReadAdditional` statement fed by `AdditionalSsmReadArns`
  - _Requirements: 4.1, 4.2, 4.4, 4.5_

- [x] 2.2 Make the cross-account grant conditional and org-bound
  - Wrap the `sts:AssumeRole` statement in `!If [UseCrossAccount, ..., !Ref 'AWS::NoValue']`
  - Add the `StringEquals` condition on `aws:ResourceOrgID`
  - Rename the Sid to `CrossAccountLookupsWithinOrganization`
  - _Requirements: 1.2, 1.3_

- [x] 2.3 Set `ACCELERATOR_SKIP_DYNAMODB_LOOKUP` on the validation project
  - Add the conditional environment variable so `SkipDynamoDbLookup=true` and the omitted
    DynamoDB statement stay consistent
  - _Requirements: 4.3_

- [x] 2.4 Correct the `cfn_nag` suppression reasons
  - Rewrite the `ConfigValidatorSynthRole` W11 reason to cite only `organizations:List*`,
    `sts:GetCallerIdentity`, and `ec2:Describe*`, and to note KMS is condition-scoped
  - Review the `ConfigValidatorRole` and `GitHubActionsUser` reasons against their post-change
    statements and correct any that no longer apply
  - _Requirements: 4.6, 4.7_

- [x] 3. Add confused-deputy conditions to the service trust policies
  - Add `aws:SourceAccount` and `aws:SourceArn` conditions to `ConfigValidatorRole` and
    `SourceBuilderRole`, building the project ARN with `!Sub` from the project name
  - Remove the inert `ArnLike` on `aws:PrincipalArn` from the synth role trust policy and add a
    comment recording why, referencing `accelerator-stack.ts:1836-1874`
  - _Requirements: 5.1, 5.2, 5.3, 5.4_

- [x] 4. Create the member-account read-only role template
  - Add `lza-config-validator-member-role.yaml` creating a role granting only
    `ec2:DescribeVpcs`, `ec2:DescribeVpcEndpoints`, `ssm:GetParameter`, `ssm:GetParameters`,
    `sts:GetCallerIdentity`
  - Trust the tooling account's synth role ARN, conditioned on `aws:PrincipalOrgID`
  - Support the optional permission boundary parameter, matching the main template
  - Document StackSet deployment and the `globalConfig.managementAccountAccessRole` caveat in
    the template description
  - _Requirements: 1.6_

- [x] 5. Verify Phase 1
  - `make cfn-lint` and `make cfn-nag` pass on both templates
  - Deploy to a sandbox account with `EnableCrossAccountLookups=false` and confirm the synth role
    policy contains no cross-account `sts:AssumeRole`
  - Attempt a deploy with `EnableCrossAccountLookups=true` and an empty `OrganizationId` and
    confirm the `CfnRule` blocks it
  - _Requirements: 1.2, 1.4_

---

## Phase 2 — Publish trusted tooling

- [x] 6. Establish the `tooling/` prefix payload
- [x] 6.1 Add `tooling/install-cfn-guard.sh`
  - Fetch the cfn-guard installer from a pinned release tag, verify its SHA-256 against a
    checked-in expected digest, then execute it
  - Exit non-zero on download or checksum failure with no `|| echo` fallback
  - _Requirements: 8.4, 15.3_

- [x] 6.2 Consolidate the yamllint configuration
  - Make `.yamllint.yml` the single source of Layer 1 rules; remove the inline rule string that
    `validate-config-pr.sh` currently passes to `yamllint -d`
  - Reconcile the rule differences (`comments`, `empty-lines`, `trailing-spaces`, `truthy`,
    `indentation`) into one file and confirm `example-config/` still passes
  - _Requirements: 17.1, 17.2_

- [x] 6.3 Add a `make publish-tooling` target
  - Sync `.yamllint.yml`, `guard-rules/`, `tooling/install-cfn-guard.sh`, and
    `scripts/validate-config-pr.sh` to `s3://<SourceS3BucketName>/tooling/`
  - Read the bucket name from the stack output rather than requiring it inline
  - _Requirements: 2.2, 2.4, 8.5, 17.2_

- [x] 7. Publish and verify the bundle digest
- [x] 7.1 Extend the source builder buildspec
  - Compute the bundle SHA-256 and write it to
    `${AcceleratorSsmPrefix}/config-validator/source-digest` with `ssm:put-parameter --overwrite`
  - _Requirements: 9.1_

- [x] 7.2 Grant and scope the new permissions
  - Add `ssm:PutParameter` on the digest path to `SourceBuilderRole`
  - Add `ssm:GetParameter` on the digest path and on
    `${AcceleratorSsmPrefix}/${InstallerStackName}/version` to `ConfigValidatorRole`
  - _Requirements: 7.3, 9.8_

- [x] 8. Restrict writes to the source bucket
  - Add the `RestrictWritesToPublishers` deny statement to `SourceBucketPolicy`, allowing only
    `SourceBuilderRole`, `ToolingPublisherArn` when set, and the account root
  - _Requirements: 9.7_

- [x] 9. Verify Phase 2
  - Run `make publish-tooling`, run the source builder, and confirm the digest parameter exists
    and matches `sha256sum` of the uploaded bundle
  - Confirm a `PutObject` to `tooling/` from an unauthorized principal is denied
  - _Requirements: 9.1, 9.7_

---

## Phase 3 — Execution integrity and event-driven triggering

- [x] 10. **Gating spike:** prove the EventBridge environment-variable override
  - Create a throwaway EventBridge rule targeting a scratch CodeBuild project with the
    `InputTransformer` from `design.md` §3
  - Confirm via `codebuild:BatchGetBuilds` that `PR_ZIP_KEY` arrives with the S3 object key
  - If it does not, adopt design option B (fixed key plus bucket versioning plus `sourceVersion`)
    and record the change in `design.md` D2 before continuing
  - Delete the scratch resources
  - _Requirements: 3.2, 3.3_

- [x] 11. Convert the validation project to a template-owned buildspec
- [x] 11.1 Switch to `NO_SOURCE` with an inline buildspec
  - Replace the `Source` block with `Type: NO_SOURCE` and the inline buildspec from `design.md` §2
  - Add the strict `PR_ZIP_KEY` regex gate in `pre_build` before any use of the value
  - Fetch `tooling/` from the source bucket and invoke `/tmp/tooling/validate-config-pr.sh`
  - Add `ACCELERATOR_TOOLING_PREFIX`, `ACCELERATOR_VALIDATION_BUCKET`, `MAX_PR_ZIP_MB`,
    `PR_ZIP_KEY`, and `ACCELERATOR_GUARD_RULES_REQUIRED` environment variables
  - Repoint `ACCELERATOR_PIPELINE_VERSION` at `${AcceleratorSsmPrefix}/${InstallerStackName}/version`
  - Add `ACCELERATOR_SOURCE_DIGEST` as a `PARAMETER_STORE` variable
  - Remove the now-meaningless `Cache` block
  - _Requirements: 2.1, 2.2, 3.4, 7.1, 7.2, 8.6_

- [x] 11.2 Delete `buildspec.yml` and update everything that references it
  - Remove `buildspec.yml` from the repository root
  - Remove it from the `yaml` target in `Makefile` and from the yamllint step in
    `.github/workflows/ci.yml`
  - _Requirements: 2.5_

- [x] 12. Add the event-driven trigger
- [x] 12.1 Enable EventBridge notifications on the validation bucket
  - _Requirements: 3.8_

- [x] 12.2 Create the rule and its role
  - Add `PrUploadRule` matching `Object Created` on the `prs/` prefix with a `.zip` suffix
  - Add the `InputTransformer` passing the object key as `PR_ZIP_KEY`
  - Add `PrUploadRuleRole` trusting `events.amazonaws.com` with `aws:SourceArn` bound to the rule
    ARN, holding only `codebuild:StartBuild` on the validation project
  - _Requirements: 3.2, 3.3_

- [x] 13. Narrow the CI identity's policy
  - Remove `codebuild:StartBuild`
  - Scope `s3:PutObject` to `${ValidationBucket.Arn}/prs/*`
  - Add `codebuild:ListBuildsForProject` and retain `codebuild:BatchGetBuilds` and
    `logs:GetLogEvents`
  - Wire `AccessKeySerial` to the `AWS::IAM::AccessKey` `Serial` property
  - Add the secret `Description` recording the serial that produced the current value
  - _Requirements: 3.1, 3.5, 6.1, 6.2, 6.3, 6.5_

- [x] 14. Rework `.github/workflows/validate-pr.yml`
- [x] 14.1 Replace the start-build step with build discovery
  - Upload, then poll `ListBuildsForProject` plus `BatchGetBuilds` to find the build whose
    `PR_ZIP_KEY` matches the uploaded key
  - Fail after a bounded discovery window with a message pointing at the EventBridge rule
  - _Requirements: 3.6, 3.7_

- [x] 14.2 Bound and simplify the log stream, and add the summary
  - Enforce an overall deadline on the monitoring loop
  - Stop re-reading from the head of the stream on each iteration
  - Parse `##LAYER|` markers into `$GITHUB_STEP_SUMMARY`, including failing-layer output
  - _Requirements: 16.2, 16.3, 16.4, 16.6_

- [x] 14.3 Tighten packaging and triggers
  - Exclude `.github/`, `scripts/`, and `docs/` from the archive
  - Remove `buildspec.yml` and `scripts/validate-config-pr.sh` from the `paths:` trigger
  - _Requirements: 2.6, 2.7_

- [x] 15. Verify Phase 3
  - Upload a valid archive and confirm a build starts with the correct `PR_ZIP_KEY`
  - Upload to a key outside `prs/` and confirm no build starts
  - Upload an archive containing a hostile `buildspec.yml` and confirm it is not executed
  - Confirm the CI credentials can no longer call `StartBuild`
  - _Requirements: 2.1, 3.1, 3.4_

---

## Phase 4 — Rewrite `scripts/validate-config-pr.sh`

- [x] 16. Establish the script's safety baseline and layout
  - Change `set -eo pipefail` to `set -euo pipefail`
  - Define `PR_WORK_DIR=/tmp/pr-config`, `LZA_WORK_DIR=/tmp/lza-validation`,
    `TOOLING_DIR=/tmp/tooling`, and remove the positional config-directory argument
  - Add the `layer_result` helper emitting `##LAYER|<n>|<name>|<status>|<seconds>`
  - _Requirements: 9.6, 16.5_

- [x] 17. Add archive intake as data
  - `head-object` size check against `MAX_PR_ZIP_MB`
  - Reject archive entries that are absolute or contain `..` before extracting
  - Extract to `PR_WORK_DIR` and set `CONFIG_DIR` to it
  - _Requirements: 2.3, 3.4_

- [x] 18. Add bundle integrity verification
  - Download the bundle to a file, verify SHA-256 against `ACCELERATOR_SOURCE_DIGEST`, fail
    closed on mismatch or a missing digest
  - Reject absolute and parent-relative tar entries
  - Extract with `--no-same-owner` and no `stderr` redirection
  - Delete the `git clone` fallback branch
  - _Requirements: 9.2, 9.3, 9.4, 9.5_

- [x] 19. Replace the version gate
  - Add `norm_version`
  - Check A: bundle `source/package.json` version against `ACCELERATOR_VERSION`, with a
    re-run-the-source-builder message on mismatch
  - Check B: bundle version against `ACCELERATOR_PIPELINE_VERSION`, failing closed when the
    latter is empty
  - _Requirements: 7.4, 7.5, 7.6, 7.7_

- [x] 20. Point Layers 1 and 4 at trusted inputs and make Layer 4 fail closed
  - Layer 1: `yamllint -c "${TOOLING_DIR}/yamllint.yml" "${CONFIG_DIR}/"`
  - Layer 4: read rules from `${TOOLING_DIR}/guard-rules`, never from `${CONFIG_DIR}`
  - Implement the `rules_present` / missing-binary / missing-synth-output branches so each fails
    closed, and honour `ACCELERATOR_GUARD_RULES_REQUIRED`
  - _Requirements: 2.4, 8.1, 8.2, 8.3, 8.6, 17.1_

- [x] 21. Add the cross-account notice
  - When cross-account lookups are disabled, emit one explanatory notice that the LZA
    central-log KMS error line is expected and non-fatal
  - _Requirements: 1.7_

- [x] 22. Verify Phase 4
  - `make shell` passes (`shellcheck` plus `bash -n`)
  - Corrupt the digest parameter and confirm validation refuses to execute the bundle
  - Point `InstallerStackName` at a non-existent stack and confirm Check B fails closed
  - Place a `.guard` file in `tooling/` with `cfn-guard` absent and confirm the build fails
  - _Requirements: 7.7, 8.1, 9.2_

---

## Phase 5 — Buckets, logging, and concurrency

- [x] 23. Harden both functional buckets
  - Set `OwnershipControls: BucketOwnerEnforced` on both
  - Add `UpdateReplacePolicy: Retain`, with `DeletionPolicy: Delete` on the validation bucket and
    `Retain` on the source bucket
  - Add the `DenyUnencryptedObjectUploads` statement to both bucket policies
  - Add `AbortIncompleteMultipartUpload` to the validation bucket lifecycle
  - Add `NoncurrentVersionExpirationInDays` to the source bucket lifecycle
  - _Requirements: 11.1, 11.2, 11.3, 11.4, 11.5_

- [x] 24. Add the access logging bucket
  - Create `AccessLogsBucket` with public access blocked, AES256, `BucketOwnerEnforced`, a
    TLS-deny policy, an S3 log-delivery policy, an expiry lifecycle, and `DeletionPolicy: Retain`
  - Add `LoggingConfiguration` to both functional buckets
  - _Requirements: 11.6, 11.7_

- [x] 25. Add log groups and concurrency limits
  - Declare a log group per project with `RetentionInDays` from `LogRetentionDays` and
    `DeletionPolicy: Retain`
  - Add `LogsConfig.CloudWatchLogs` to both projects
  - Narrow the `ConfigValidatorRole` logs statement to the validation log group ARN and its
    `log-stream:*`
  - Set `ConcurrentBuildLimit` and `QueuedTimeoutInMinutes` on both projects
  - _Requirements: 12.1, 12.2, 12.3, 12.4, 12.5, 12.6_

---

## Phase 6 — Detection

> **PHASE NOT IMPLEMENTED — descoped by decision, not deferred.** Tasks 26, 27, and 28 were
> deliberately dropped. No detection or notification resources exist in
> `lza-config-validator.yaml` and none are planned under this spec. Requirements 13.1–13.6 are
> unimplemented. Rationale, the KMS constraints found while scoping the work, what detection
> coverage is lost, and the compensating control an operator should put in place are recorded in
> `design.md` **D6**. Work continued at Phase 7. Do not read these three tasks as pending.

- [ ] 26. Create the notification channel
  - Add a KMS key with rotation enabled for the topic, plus the SNS topic and an optional email
    subscription gated on `HasNotificationEmail`
  - Add a topic policy granting `events.amazonaws.com` `sns:Publish` scoped by `aws:SourceArn`
  - _Requirements: 13.1, 13.5_
  - **NOT IMPLEMENTED — descoped by decision (`design.md` D6). Not pending, not partially done.**
    Anyone reviving this must read D6 first: the AWS-managed `aws/sns` key cannot be used, and
    `aws:SourceAccount`/`aws:SourceArn` must not be copied onto the customer-managed key policy.

- [ ] 27. Add the detection rules
  - `BuildOverrideDetectionRule`: CloudTrail `StartBuild`/`StartBuildBatch` on the validation
    project with a `$or` over the override parameters
  - `SynthRoleAssumptionRule`: `AssumeRole` on the synth role where the session issuer is
    `anything-but` the `ConfigValidatorRole` ARN
  - `CrossAccountAssumptionRule`, conditional on `UseCrossAccount`: `AssumeRole` issued by the
    synth role
  - _Requirements: 13.2, 13.3, 13.4_
  - **NOT IMPLEMENTED — descoped by decision (`design.md` D6). Not pending, not partially done.**
    These rules depend on a CloudTrail trail delivering management events in the deployment
    region, which this spec never verified.

- [ ] 28. Verify Phase 6
  - Start a build with `--buildspec-override` using an administrative principal and confirm the
    notification fires
  - _Requirements: 13.2_
  - **NOT IMPLEMENTED — descoped by decision (`design.md` D6). Not pending, not partially done.**
    There is nothing to verify; no notification channel or rule was built.

---

## Phase 7 — Uninstall script

- [ ] 29. Fix the temporary deletion role
  - Track the accounts a role was created in and register a `trap` on `EXIT`, `INT`, and `TERM`
    that removes each one
  - Add the `aws:SourceAccount` condition to the role's trust policy
  - Replace `AdministratorAccess` with a scoped inline policy sufficient for stack deletion
  - Update the header comment to describe the scoped role
  - _Requirements: 14.1, 14.2, 14.3, 14.10_

- [ ] 30. Remove `eval`
  - Convert `run_del` and `run_act` to accept argument arrays
  - Update every call site; split `cleanup_deletion_role`'s chained command into two calls
  - _Requirements: 14.5_

- [ ] 31. Make org-policy teardown prefix-scoped and warn first
  - Filter `list-policies` on `starts_with(Name, '${PREFIX}')`
  - Move the warning above the deletion loop and reword it to describe the filter
  - _Requirements: 14.4, 14.10_

- [ ] 32. Strengthen confirmations and matching
  - Require the management account ID in the primary confirmation
  - Require a second distinct confirmation for `--include-security-services`
  - Anchor `is_validator` patterns to the configured prefixes
  - Log bucket-policy removal by bucket name
  - _Requirements: 14.6, 14.7, 14.8, 14.9_

- [ ] 33. Verify Phase 7
  - `make shell` passes
  - Interrupt a dry-run mid-execution and confirm the trap path runs
  - Confirm a non-prefixed SCP is listed as untouched in a dry run
  - _Requirements: 14.1, 14.4_

---

## Phase 8 — Dependency pinning and workflow reliability

- [ ] 34. Pin all third-party dependencies
  - SHA-pin every action in both workflows with a trailing version comment
  - SHA-pin `stelligent/cfn_nag`
  - Pin `yamllint`, `yarn`, `cfn-lint`, and `pyyaml` versions
  - Declare pinned versions once per workflow via `env`
  - _Requirements: 15.1, 15.2, 15.4, 15.5_

- [ ] 35. Add job timeouts
  - Set `timeout-minutes` on every job in `ci.yml` and `validate-pr.yml`
  - _Requirements: 16.1_

---

## Phase 9 — Tests

- [ ] 36. Add the CloudFormation loader helper
  - Add `tests/cfn_loader.py` registering a permissive multi-constructor for `!`-prefixed tags
  - Add `pyyaml` as a pinned dev and CI dependency
  - _Requirements: 17.5, 17.6_

- [ ] 37. Add the IAM invariant tests
  - `tests/test_iam_policy_invariants.py`: assert `Resource: '*'` appears only with allow-listed
    actions; assert every `sts:AssumeRole` statement is single-account or carries
    `aws:ResourceOrgID`; assert the CI identity has no `codebuild:StartBuild`
  - _Requirements: 3.1, 17.5, 17.6_

- [ ] 38. Add the version-gate regression test
  - `tests/test_version_gate.py`: assert `ACCELERATOR_VERSION` and `ACCELERATOR_PIPELINE_VERSION`
    resolve from different sources and that neither reads `config-validator/version`
  - _Requirements: 7.8_

- [ ] 39. Add fixture coverage
  - `tests/test_invalid_fixture_integrity.py`: assert `example-config-invalid` still references
    `NonExistentOU` and that the OU is still absent from `organizationalUnits`
  - Add a `make test-negative` target running the real validator against the fixture, documented
    as requiring LZA source and credentials
  - _Requirements: 17.3_

- [ ] 40. Wire the tests up
  - Add all new tests to the `test` target in `Makefile`
  - Add a Layer 1 positive check on `example-config/` to `make lint`
  - Update `.github/workflows/ci.yml` so its jobs match `make lint`
  - _Requirements: 17.3, 17.4, 17.7_

---

## Phase 10 — Documentation

- [ ] 41. Correct `README.md`
  - Replace the "read-only" claim with a description of the actual permission set
  - State that the CodeBuild and synth roles are held by the same process and the split is not a
    security boundary
  - Describe the version gate as the two checks from Phase 4
  - Add a "Security model and residual risk" section naming the retained access key, what it can
    and cannot do, and the OIDC migration as the recommended next step
  - Recommend a dedicated tooling account and explain why
  - Document the `AccessKeySerial` rotation procedure
  - Document the CloudTrail prerequisite for the detection rules
  - Update the deployment steps for `tooling/`, the member-account StackSet, and the reduced
    consumer file list
  - Annotate the cost table with the concurrency limit
  - _Requirements: 6.4, 10.4, 12.7, 13.6, 18.1, 18.2, 18.3, 18.4, 2.8_

- [ ] 42. Update the supporting docs
  - Annotate `docs/lza-native-design.md` R8 and R11 as superseded by this spec
  - Extend `docs/migration-v1-to-v2.md` with the breaking changes listed in `design.md`
  - Rewrite `guard-rules/README.md` for fail-closed behaviour and the trusted rule source
  - _Requirements: 8.7, 18.5, 18.6_

---

## Final verification

- [ ] 43. Full local gate
  - `make lint` passes end to end, including `cfn-lint`, `cfn-nag`, `yamllint`, `shellcheck`, and
    all tests
  - _Requirements: 17.7_

- [ ] 44. Sandbox end-to-end
  - Deploy both templates into a sandbox tooling account
  - Publish tooling, run the source builder, confirm the digest parameter
  - Open a PR with `example-config/` and confirm the check passes and the step summary lists all
    four layers
  - Open a PR with `example-config-invalid/` and confirm the check fails at Layer 2 and the
    summary names it
  - Confirm no cross-account `sts:AssumeRole` occurs, using CloudTrail
  - _Requirements: 1.2, 8.3, 16.3, 16.4_

- [ ] 45. Adversarial verification
  - Submit an archive with a hostile `buildspec.yml`; confirm it is ignored
  - Submit an archive with a weakened `guard-rules/`; confirm the trusted rules are used
  - Submit an archive with a `../` zip entry; confirm extraction is refused
  - Submit an oversized archive; confirm it is rejected
  - Using only the CI credentials, attempt `StartBuild`, `PutObject` outside `prs/`, and
    `GetObject` on the source bucket; confirm each is denied
  - _Requirements: 2.1, 2.4, 3.1, 3.4, 6.1_
