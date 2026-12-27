# Design: Validator Security Hardening

## Overview

The validator's current security posture rests on an assumption that does not hold: that the
pull request archive is data. It is not — CodeBuild reads its buildspec from it. Once that is
true, every permission the validator holds is reachable by anyone who can open a pull request,
and the `sts:AssumeRole` grant on `AWSControlTowerExecution` makes that set include
`AdministratorAccess` in every member account.

This design attacks the problem at three independent layers rather than patching the most
visible link:

1. **Make the archive genuinely data.** The buildspec moves inline into the template; the
   validation script, lint config, and guard rules move to a platform-controlled S3 prefix. The
   archive is downloaded, size-checked, path-checked, and extracted into an isolated directory.
2. **Remove the destination worth reaching.** The cross-account `sts:AssumeRole` grant becomes
   opt-in and defaults off, which the LZA source shows is viable for most configurations. When
   enabled it is bound to `aws:ResourceOrgID`.
3. **Remove code execution from the credential path.** Because GitHub OIDC is out of scope, the
   retained access key must not be able to invoke `StartBuild` — that API has no condition keys
   for its override parameters, so possessing it is equivalent to arbitrary code execution.
   Triggering moves to EventBridge reacting to the S3 upload.

Any one of these breaks the chain. Together they mean a compromised pull request author or a
leaked GitHub secret obtains, at worst, the ability to submit a configuration archive for
read-only analysis.

The remaining work is a set of independent corrections: three fail-open controls made to fail
closed, IAM statements narrowed to measured usage, supply-chain inputs verified and pinned,
operational controls added, and the uninstall script's admin-role and blanket-SCP-deletion
behaviours fixed.

---

## Threat model

### Current escalation chain

```
Actor: can open a PR, or holds AWS_SECRET_ACCESS_KEY
   │
   ├── Path A: edit buildspec.yml in the PR
   │     └── CodeBuild reads Source.BuildSpec: buildspec.yml from the PR zip
   │
   └── Path B: aws codebuild start-build --buildspec-override ...
         └── no IAM condition keys exist for buildspecOverride
   │
   ▼
arbitrary commands as AWSAccelerator-ConfigValidator-Role
   │  sts:AssumeRole (Sid: AssumeSynthRole)
   ▼
AWSAccelerator-ConfigValidator-Synth-Role
   │  sts:AssumeRole on arn:aws:iam::*:role/AWSControlTowerExecution   [no conditions]
   ▼
AWSControlTowerExecution  ──  AdministratorAccess, trusts the management account
   ▼
AdministratorAccess in every member account of the organization
```

### After this design

```
Actor: can open a PR
   └── archive is downloaded as data; commands come from the template   ✗ no execution

Actor: holds AWS_SECRET_ACCESS_KEY
   └── s3:PutObject to one fixed key only; no codebuild:StartBuild      ✗ no execution
         └── can submit archives for validation, and read build logs
         └── controls no string that reaches a StartBuild request body  ✗ no injection

Compromise of the tooling account's CodeBuild role (via some other vector)
   └── Synth-Role: read-only Organizations/SSM/DynamoDB metadata
         └── cross-account assume absent by default                     ✗ no member access
         └── when enabled: bound to aws:ResourceOrgID
   └── EventBridge alerts on any StartBuild carrying an override        → SNS
```

The last line of that diagram, and the `CloudTrail ──▶ EventBridge ──▶ SNS` leg of the target
architecture below, were **not built**. Phase 6 is descoped; see D6. Everything above them is
preventive and is implemented.

Residual exposure is enumerated in [Residual risk](#residual-risk).

---

## Target architecture

```
GitHub PR
   │
   ▼
GitHub Actions  ── s3:PutObject ──▶  Validation bucket (versioned)
   │  (no StartBuild)                  prs/pr-config.zip  ← one fixed key
   │  metadata: pr, sha                     │              new version per upload
   │                                   EventBridge (S3 Object Created)
   │                                        │  environmentVariablesOverride:
   │                                        │    PR_ZIP_VERSION_ID = object version-id
   │                                        │    (S3-generated; no attacker string)
   │                                        ▼
   │                              AWSAccelerator-ConfigValidator
   │                              Source: NO_SOURCE
   │                              BuildSpec: inline (template-owned)
   │                                        │
   │                                        ├─ validate PR_ZIP_VERSION_ID against ^[A-Za-z0-9._-]+$
   │                                        ├─ assert PR_ZIP_KEY is the template constant
   │                                        ├─ HeadObject --version-id size check (MaxPrZipMegabytes)
   │                                        ├─ echo pr/sha from object metadata  [data, sanitized]
   │                                        ├─ download tooling/ from source bucket  [trusted]
   │                                        │     validate-config-pr.sh, yamllint.yml, guard-rules/
   │                                        ├─ download + SHA-256 verify LZA bundle  [trusted]
   │                                        ├─ extract PR zip to /tmp/pr-config      [data]
   │                                        │     reject absolute and ../ entries
   │                                        ▼
   │                              scripts: version gate → L1 → L2 → L3 → L4
   │                                        │
   │                                        │  assume (session-scoped)
   │                                        ▼
   │                              ConfigValidator-Synth-Role
   │                                 orgs:List* · dynamodb:Query · ssm:Get*
   │                                 kms:Decrypt (kms:ViaService) · ec2:Describe*
   │                                 [optional] sts:AssumeRole + aws:ResourceOrgID
   │
   └── poll: ListBuildsForProject → BatchGetBuilds → GetLogEvents
         └── match PR_ZIP_VERSION_ID against the VersionId that PutObject returned
         └── parse ##LAYER| markers → $GITHUB_STEP_SUMMARY

CloudTrail ──▶ EventBridge ──▶ SNS (KMS-encrypted) ──▶ NotificationEmail
   · StartBuild with any override on the validation project
   · AssumeRole on the synth role from an unexpected issuer
```

### Source bucket layout

```
s3://<AcceleratorBucketPrefix>-config-validator-source-<acct>-<region>/
├── lza-<version>-src.tar.gz        raw source        (platform team uploads)
├── lza-<version>.tar.gz            pre-built bundle  (source builder writes)
└── tooling/                                          (platform team publishes)
    ├── validate-config-pr.sh
    ├── yamllint.yml
    └── guard-rules/*.guard
```

`tooling/` is the trust boundary. Write access is denied by bucket policy to every principal
except the source builder role and an explicit `ToolingPublisherArn`.

---

## Design decisions

### D1 — `NO_SOURCE` plus an inline buildspec, rather than an S3 source with an alternate buildspec path

`Source.BuildSpec: buildspec.yml` is a path resolved inside the source archive. Replacing the
value with an inline string would fix the immediate issue but leaves CodeBuild extracting an
untrusted archive into `$CODEBUILD_SRC_DIR` and running with it as the working directory.
Switching to `NO_SOURCE` makes the archive an ordinary input the buildspec fetches deliberately,
which gives us three things the S3 source type does not: key-format validation before any
download, a size check, and archive-entry path validation before extraction. It also matches
upstream LZA, which never uses a checked-in buildspec
(`accelerator/lib/pipeline.ts:461-560` uses `BuildSpec.fromObjectToYaml`).

### D2 — EventBridge triggering rather than a better-authenticated `StartBuild`

CodeBuild publishes no IAM condition keys for `buildspecOverride`, `imageOverride`,
`privilegedModeOverride`, or `sourceLocationOverride`. There is therefore no policy that grants
`StartBuild` without granting arbitrary code execution as the project's service role. With OIDC
excluded, the only way to stop a leaked key from executing code is to not grant the API.

Three options were considered:

| Option | Mechanism | Verdict |
|---|---|---|
| A | EventBridge → CodeBuild, `environmentVariablesOverride` carries the per-PR object key as `PR_ZIP_KEY` | **Rejected** — not because the mechanism fails, but because it splices an attacker-influenced string into a `StartBuild` request body with no documented escaping guarantee. See below. |
| B | Fixed key `prs/pr-config.zip` + validation-bucket versioning; EventBridge passes only the S3-generated version-id | **Chosen.** No attacker-controlled string reaches the API body. Cost: all PRs collapse onto one key, so PR/SHA correlation moves to object metadata. |
| C | EventBridge → Lambda → `StartBuild` | Rejected. Same injection question, plus a function, a role, and runtime to maintain. A Lambda could sanitize the key, but Option B removes the need to. |

**Option A's mechanism is documented and works.** When an EventBridge target's transformed input
is JSON matching the target API's request shape, EventBridge maps it one-to-one onto the API
call — for a CodeBuild target that means a `StartBuild` request, with `projectName` supplied from
the target ARN
([EventBridge targets](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-targets.html)).
Option A was not rejected for a mechanism failure, and this design records no evidence that
`environmentVariablesOverride` fails to arrive. The spike in task 10 was not run.

**Option A was rejected for injection exposure.** Under this spec's own threat model the object
key is attacker-influenced: a leaked CI access key can `PutObject` anywhere under `prs/*`, so the
key string is chosen by the adversary, not by the platform team. Option A takes that string and
interpolates it into the *body* of a `StartBuild` request. The AWS documentation is
self-contradictory about whether values extracted by Input Path are escaped. The
[input transformation page](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-transform-target-input.html)
states under "Common Issues" that EventBridge does not escape values extracted by Input Path when
populating the Input Template, while the same page also states that transformers are replaced at
runtime, and quotes added to string variables, to ensure valid JSON output. If the first
statement governs, a key containing a double quote can terminate the `value` string and append
sibling `StartBuild` parameters — including `buildspecOverride`. That is the exact
arbitrary-code-execution primitive Requirement 3 exists to remove, reintroduced one layer
further out.

The strict `^prs/[0-9]+/[0-9a-f]{40}\.zip$` gate in the buildspec cannot defend against this,
because the injection lands in the request that *starts* the build. By the time any buildspec
command runs, the overridden buildspec is already the one running. A control that executes after
the compromise is not a control.

Two ways out exist: sanitize the key before it reaches the API (Option C, or a bucket policy
restricting the key charset), or never put an attacker-chosen string in the API body at all.
Option B is the second. **Option B is chosen.**

**What Option B costs.** Every pull request uploads to one fixed key, so the key no longer
identifies the PR. Correlation moves in two directions:

- *Machine correlation* (workflow ↔ build) uses the S3 version-id, which `PutObject` returns to
  the uploader and EventBridge delivers to the build. This is strictly better than Option A's
  key-based correlation, which was ambiguous when the same commit was validated twice.
- *Human correlation* (build ↔ PR number and commit SHA) moves to S3 object user metadata, read
  by the build via `HeadObject`. Metadata is attacker-influenced, but it is only ever read as
  data inside the build and printed to the log — it is never an input to an AWS API call, so the
  escaping question does not arise. It is echoed with control characters stripped.

**Why the version-id is safe where the key was not.** Version-ids are generated by S3, not
supplied by the caller, and are drawn from a URL-safe alphabet (alphanumerics, `.`, `_`, `-`) or
are the literal `null` for objects written before versioning was enabled. No value S3 can produce
contains a double quote or a brace, so no escaping guarantee is needed for Option B to be safe.
The buildspec still validates the version-id against `^[A-Za-z0-9._-]{1,1024}$` and rejects
`null`, as defence in depth and to catch a misconfigured (unversioned) bucket.

### D3 — Cross-account lookups default to off, rather than being narrowed to a read-only role

The obvious fix — point the grant at a purpose-built read-only role — does not work, because
the role name is not ours to choose. `cdk synth` assumes whatever
`globalConfig.managementAccountAccessRole` says in the configuration being validated
(`app-utils.ts:493`, `app-utils.ts:507`, `app-utils.ts:517`), which in a real LZA installation is
`AWSControlTowerExecution` because LZA needs administrator access for its own deploys. Narrowing
the grant to a different role name would simply produce `AccessDenied` on a role the code never
attempts.

Reading the call sites established that the grant is usually unnecessary:

- `getCentralLogBucketKmsKeyArn` (`accelerator.ts:1213-1241`) wraps the cross-account SSM read in
  `try/catch` and returns `uuidv4()` on failure. Denying the assume produces a logged error and a
  placeholder KMS ARN in the synthesized template. Synth succeeds.
- `loadVpcIds` and `loadVpcEndpointIds` have no error handling, so a denial there **is** fatal —
  but they iterate `lookupTypeAndAccountIdMap`, populated from
  `securityConfig.resourcePolicyEnforcement` network-perimeter lookups
  (`app-utils.ts:519-527`). Configurations that do not use data-perimeter VPC/VPCE lookups
  produce an empty list and make no cross-account call. The loop is additionally gated on the
  stage being `finalize`, `customizations`, or `accounts` in the management account and global
  region.

So the design makes the grant opt-in, defaulting off, and documents the one configuration
feature that requires enabling it. Organizations that do use data-perimeter lookups accept a
bounded, `aws:ResourceOrgID`-conditioned grant. Requirement 13.4 was to pair that grant with an
EventBridge alert on its use; it was descoped (D6), so the grant is bounded but unwatched and the
alerting has to come from the organisation's own trail. A member-account read-only role template
is still provided for validation-only
organizations that can set `managementAccountAccessRole` to it.

This is the decision with the largest functional footprint in the spec, and it is deliberately
biased toward failing safe: a placeholder KMS ARN in a dry-run template is a smaller problem
than an organization-wide escalation path.

### D4 — Fail closed on missing tooling, fail open on unconfigured features

The distinction that matters is *configured but unavailable* versus *not configured*. Guard rules
present with no `cfn-guard` binary is an infrastructure failure and must fail the build. No guard
rules at all is a legitimate state for a team that has not adopted Layer 4 yet. `GuardRulesRequired`
lets an organization convert the second case into a failure once it has adopted the layer.

### D5 — Log markers rather than an artifact for reviewer feedback

The workflow needs per-layer results to build a step summary. Uploading a results JSON to S3
would require granting the CI identity `s3:GetObject` and the build role `s3:PutObject`, both of
which widen the surface this spec is narrowing. Instead the script emits parseable markers
(`##LAYER|<n>|<name>|<status>|<seconds>`) into stdout, which the workflow already streams. No new
permission is required.

### D6 — Detection is not implemented, rather than built on an unverified CloudTrail prerequisite

**Phase 6 is descoped.** The notification channel (KMS key, SNS topic, topic policy, email
subscription) and the three CloudTrail-driven EventBridge rules of §11 are not built. Tasks 26,
27, and 28 are marked not-implemented in `tasks.md`, and Requirements 13.1–13.6 are unimplemented
(recorded in [Deviations from requirements](#deviations-from-requirements)). This is a decision,
not a deferral: nothing later in the spec is waiting on it.

Three things drove it.

**The rules rest on a prerequisite this spec never verified.** Every rule in §11 matches
`AWS API Call via CloudTrail` events, which EventBridge only receives if a trail is delivering
management events in the deployment region — and, for `AssumeRole` against the global STS
endpoint, in `us-east-1`. This stack does not create that trail and cannot assert it exists. A
deployment without one gets rules that never fire and a topic that never publishes, which is worse
than no detection at all because it looks like coverage.

**The events are now largely prevented rather than merely detected.** Requirement 13.2's premise
was that a leaked CI key could call `StartBuild` with `buildspecOverride` and no IAM condition key
could stop it. After task 13 that premise no longer describes the deployment: this stack grants
`codebuild:StartBuild` to no human-held credential. `PrUploadRuleRole` is the sole holder, it is
scoped to the one project, and it is assumable only by `events.amazonaws.com` with `aws:SourceArn`
bound to a single rule. `BuildOverrideDetectionRule` is therefore watching for an action that only
an account administrator could take — someone who could equally delete the rule, the topic, or the
key. Detection whose only realistic subject is a principal able to disable the detection buys less
than the requirement assumed. Residual risk 2 below should be read with this in mind.

**The channel carries the most moving parts per unit of value in the spec.** A KMS key with a
hand-written key policy and a rotation setting, an SNS topic, a topic policy, a conditional email
subscription, and three event patterns — seven resources and two hand-written policy documents,
for one email. The key policy is the sharp edge: getting it wrong does not fail at deploy time.
The stack converges, the rules match, and the publish is refused inside SNS, so the operator
learns the channel is broken only when it stays silent through an incident.

#### The KMS constraint, for whoever implements this later

Two facts, both found while scoping the work, both easy to lose a day to:

1. **The AWS-managed `aws/sns` key cannot be used.** For EventBridge to publish to an encrypted
   topic, the publishing principal needs `kms:GenerateDataKey*` and `kms:Decrypt` granted *in the
   key policy*. The `aws/sns` key's policy is not editable, so those grants cannot be added. A
   customer-managed key is mandatory if the topic is encrypted at all. The failure mode is a
   `KMSAccessDeniedException` surfaced inside SNS, not a CloudFormation error.
2. **`aws:SourceAccount` and `aws:SourceArn` are not supported on the key policy for this path.**
   The confused-deputy conditions that belong on the *topic* policy must **not** be copied onto
   the *key* policy: the EventBridge-to-encrypted-topic path does not evaluate them as expected
   and the publish is denied
   ([landing-zone-accelerator-on-aws#407](https://github.com/awslabs/landing-zone-accelerator-on-aws/issues/407)).
   Scope the key policy grant to the service principal only, and keep the source conditions where
   they work, on the topic policy.

#### What is lost

Stated plainly, because it is real coverage and not a rounding error. There is now:

- no alerting when an account administrator starts a validation build with a buildspec, image,
  privileged-mode, source-location, or service-role override;
- no alerting when `ConfigValidator-Synth-Role` is assumed by any principal other than
  `ConfigValidatorRole` — including a principal in the tooling account with no connection to
  validation;
- no alerting on cross-account `AssumeRole` issued by the synth role when
  `EnableCrossAccountLookups` is `true`, which is the one configuration in this design that still
  reaches into member accounts.

Detection is absent. Prevention is what carries the risk: the inline buildspec, `NO_SOURCE`, the
CI identity without `StartBuild`, the single-holder `StartBuild` grant, and the
`aws:ResourceOrgID`-bound cross-account statement. Each of those is a control that has to hold on
its own, with nothing watching behind it.

#### Compensating control

An operator deploying this should not treat the tooling account as unmonitored. The substitute is
the organisation's existing trail and alerting rather than anything this stack owns:

- Confirm a CloudTrail trail delivers management events for the tooling account and region — the
  same prerequisite Phase 6 needed, but now serving whatever alerting the organisation already
  runs.
- Add two ARNs to that alerting: the synth role ARN
  (`arn:<partition>:iam::<tooling-acct>:role/<prefix>-ConfigValidator-Synth-Role`) and the
  validation project ARN
  (`arn:<partition>:codebuild:<region>:<tooling-acct>:project/<prefix>-ConfigValidator`). Alert on
  `AssumeRole` on the first from any issuer other than `ConfigValidatorRole`, and on `StartBuild`
  or `StartBuildBatch` on the second from any principal other than `PrUploadRuleRole`. Those two
  queries reproduce the substance of Requirements 13.2 and 13.3 in a place an administrator of the
  tooling account cannot quietly switch off.
- Teams enabling `EnableCrossAccountLookups` should additionally alert on `AssumeRole` calls whose
  issuer is the synth role, per Requirement 13.4.

The `EnableSecurityNotifications` and `NotificationEmail` parameters and the `UseNotifications`
and `HasNotificationEmail` conditions were added in task 1 and now have no consumer. Their
disposition is an open item, not part of this decision.

---

## Component design

### 1. Parameters

New parameters, added to `AWS::CloudFormation::Interface` under the groups shown:

| Parameter | Type | Default | Group | Purpose |
|---|---|---|---|---|
| `ManagementAccountId` | String | — | Accelerator Settings | Management-account guardrail (R10) |
| `AllowManagementAccountDeployment` | String | `false` | Security Options | Escape hatch for R10 |
| `InstallerStackName` | String | `AWSAccelerator-InstallerStack` | Accelerator Settings | Source of the real installed version (R7) |
| `LzaHomeRegion` | String | `''` (means `AWS::Region`) | Accelerator Settings | Second region for `kms:ViaService` (R4.4) |
| `EnableCrossAccountLookups` | String | `false` | Security Options | Gates the cross-account grant (R1) |
| `SkipDynamoDbLookup` | String | `false` | Security Options | Sets `ACCELERATOR_SKIP_DYNAMODB_LOOKUP`, drops the DynamoDB statement (R4.3) |
| `AdditionalSsmReadArns` | CommaDelimitedList | `''` | Security Options | Extra SSM parameter ARNs for `replacements-config.yaml` (R4.5) |
| `ToolingPublisherArn` | String | `''` | Security Options | Principal permitted to write `tooling/` (R2.2, R9.7) |
| `GuardRulesRequired` | String | `false` | Security Options | Fail when no guard rules found (R8.6) |
| `AccessKeySerial` | Number | `1` | Security Options | Increment to rotate the CI access key (R6.3) |
| `MaxPrZipMegabytes` | Number | `50` | Compute & Retention | Archive size ceiling (R3) |
| `LogRetentionDays` | Number | `365` | Compute & Retention | Log group retention (R12.2) |
| `ConcurrentBuildLimit` | Number | `5` | Compute & Retention | Build fan-out ceiling (R12.5) |
| `SourceNoncurrentVersionExpirationDays` | Number | `90` | Compute & Retention | Source bucket version expiry (R11.5) |
| `EnableSecurityNotifications` | String | `true` | Security Options | Gates detection resources (R13.5) |
| `NotificationEmail` | String | `''` | Security Options | SNS subscription (R13.1) |

Conditions:

```yaml
Conditions:
  UseOrgId: !Not [!Equals [!Ref OrganizationId, '']]
  UsePermissionBoundary: !Not [!Equals [!Ref PermissionBoundaryPolicyName, '']]
  UseCrossAccount: !Equals [!Ref EnableCrossAccountLookups, 'true']
  UseDynamoDb: !Equals [!Ref SkipDynamoDbLookup, 'false']
  HasAdditionalSsmArns: !Not [!Equals [!Join ['', !Ref AdditionalSsmReadArns], '']]
  HasToolingPublisher: !Not [!Equals [!Ref ToolingPublisherArn, '']]
  UseNotifications: !Equals [!Ref EnableSecurityNotifications, 'true']
  HasNotificationEmail: !And
    - !Condition UseNotifications
    - !Not [!Equals [!Ref NotificationEmail, '']]
  UseCustomHomeRegion: !Not [!Equals [!Ref LzaHomeRegion, '']]
```

`EnableSecurityNotifications`, `NotificationEmail`, `UseNotifications`, and `HasNotificationEmail`
were added by task 1 and exist in the template, but Phase 6 was descoped (D6) so nothing consumes
them. `HasNotificationEmail` is referenced by no resource, which cfn-lint reports as W8001. Their
disposition is an open item.

Guardrail rules:

```yaml
Rules:
  CrossAccountRequiresOrgId:
    RuleCondition: !Equals [!Ref EnableCrossAccountLookups, 'true']
    Assertions:
      - Assert: !Not [!Equals [!Ref OrganizationId, '']]
        AssertDescription: >
          EnableCrossAccountLookups=true grants sts:AssumeRole across accounts. OrganizationId is
          required so the grant can be bound to aws:ResourceOrgID. Supply OrganizationId, or leave
          EnableCrossAccountLookups=false (the default) unless your security-config.yaml uses
          resourcePolicyEnforcement network-perimeter VPC/VPCE lookups.

  NotInManagementAccount:
    RuleCondition: !Equals [!Ref AllowManagementAccountDeployment, 'false']
    Assertions:
      - Assert: !Not [!Equals [!Ref ManagementAccountId, !Ref 'AWS::AccountId']]
        AssertDescription: >
          This stack runs a build service. Deploying it into the organization management account
          places that service in the highest-value account in the organization. Deploy into a
          dedicated tooling account, or set AllowManagementAccountDeployment=true to override.
```

### 2. Execution integrity

`ConfigValidatorProject` becomes source-less with a template-owned buildspec:

```yaml
  ConfigValidatorProject:
    Type: AWS::CodeBuild::Project
    Properties:
      Name: !Sub '${AcceleratorPrefix}-ConfigValidator'
      ServiceRole: !GetAtt ConfigValidatorRole.Arn
      Artifacts: {Type: NO_ARTIFACTS}
      ConcurrentBuildLimit: !Ref ConcurrentBuildLimit
      TimeoutInMinutes: 20
      QueuedTimeoutInMinutes: 15
      LogsConfig:
        CloudWatchLogs:
          Status: ENABLED
          GroupName: !Ref ConfigValidatorLogGroup
      Environment:
        Type: LINUX_CONTAINER
        ComputeType: !Ref ValidationComputeType
        Image: aws/codebuild/standard:7.0
        EnvironmentVariables:
          # ... existing ACCELERATOR_* variables ...
          - Name: ACCELERATOR_TOOLING_PREFIX
            Value: tooling
          - Name: ACCELERATOR_VALIDATION_BUCKET
            Value: !Ref ValidationBucket
          - Name: MAX_PR_ZIP_MB
            Value: !Ref MaxPrZipMegabytes
          - Name: PR_ZIP_KEY
            Value: 'prs/pr-config.zip'   # template-owned constant, never overridden
          - Name: PR_ZIP_VERSION_ID
            Value: 'unset'               # overridden per build by EventBridge (D2 option B)
          - Name: ACCELERATOR_PIPELINE_VERSION
            Type: PARAMETER_STORE
            Value: !Sub '${AcceleratorSsmPrefix}/${InstallerStackName}/version'
          - Name: ACCELERATOR_SOURCE_DIGEST
            Type: PARAMETER_STORE
            Value: !Sub '${AcceleratorSsmPrefix}/config-validator/source-digest'
          - !If
            - UseDynamoDb
            - !Ref 'AWS::NoValue'
            - Name: ACCELERATOR_SKIP_DYNAMODB_LOOKUP
              Value: 'true'
      Source:
        Type: NO_SOURCE
        BuildSpec: |
          version: 0.2
          env:
            variables:
              CFN_GUARD_VERSION: '3.1.2'
              YAMLLINT_VERSION: '1.35.1'
              YARN_VERSION: '1.22.22'
          phases:
            install:
              runtime-versions:
                nodejs: 22
                python: 3.11
              commands:
                - pip install --quiet "yamllint==${YAMLLINT_VERSION}"
                - npm install --global "yarn@${YARN_VERSION}"
                - bash /tmp/bootstrap/install-cfn-guard.sh
            pre_build:
              commands:
                # PR_ZIP_VERSION_ID is the only per-build input. It is S3-generated, so this
                # gate is defence in depth: it catches an unversioned bucket ('null'), a
                # missing override ('unset'), and any value outside S3's version-id alphabet.
                - |
                  case "${PR_ZIP_VERSION_ID}" in
                    ''|unset|null)
                      echo "ERROR: PR_ZIP_VERSION_ID is '${PR_ZIP_VERSION_ID}'." >&2
                      echo "The build was not started by ${ACCELERATOR_PREFIX}-ConfigValidator-PrUpload," >&2
                      echo "or versioning is not enabled on ${ACCELERATOR_VALIDATION_BUCKET}." >&2
                      exit 1 ;;
                  esac
                - printf '%s' "${PR_ZIP_VERSION_ID}" | grep -Eq '^[A-Za-z0-9._-]{1,1024}$' || { echo "ERROR: PR_ZIP_VERSION_ID failed strict match" >&2; exit 1; }
                # PR_ZIP_KEY is a template constant; assert it was not overridden.
                - '[ "${PR_ZIP_KEY}" = "prs/pr-config.zip" ] || { echo "ERROR: PR_ZIP_KEY was overridden" >&2; exit 1; }'
                # Trusted tooling, fetched from the platform-controlled prefix.
                - mkdir -p /tmp/tooling
                - aws s3 cp "s3://${ACCELERATOR_SOURCE_BUCKET}/${ACCELERATOR_TOOLING_PREFIX}/" /tmp/tooling/ --recursive --only-show-errors
                - chmod +x /tmp/tooling/validate-config-pr.sh
            build:
              commands:
                - /tmp/tooling/validate-config-pr.sh
```

The `install-cfn-guard.sh` bootstrap is itself published to `tooling/` and staged by a short
inline step ahead of the `install` phase; it pins a release tag and verifies the checksum
(Requirement 15.3). Ordering detail: because `install` runs before `pre_build`, the bootstrap
fetch is performed as the first `install` command, using only `aws s3 cp` from the trusted
prefix.

`validate-config-pr.sh` no longer takes a config directory argument. It derives one:

```bash
set -euo pipefail

PR_WORK_DIR=/tmp/pr-config          # untrusted, data only
LZA_WORK_DIR=/tmp/lza-validation    # trusted
TOOLING_DIR=/tmp/tooling            # trusted

download_and_extract_pr_archive() {
  local size
  # Every read is pinned to the version that triggered this build. Reading the current
  # version would race with any concurrent PR uploading to the same fixed key.
  size=$(aws s3api head-object --bucket "${ACCELERATOR_VALIDATION_BUCKET}" \
           --key "${PR_ZIP_KEY}" --version-id "${PR_ZIP_VERSION_ID}" \
           --query ContentLength --output text)
  if [ "${size}" -gt $(( MAX_PR_ZIP_MB * 1024 * 1024 )) ]; then
    echo "ERROR: archive is ${size} bytes, exceeding MaxPrZipMegabytes=${MAX_PR_ZIP_MB}." >&2
    exit 1
  fi

  rm -rf "${PR_WORK_DIR}"; mkdir -p "${PR_WORK_DIR}"
  # `aws s3 cp` has no --version-id; the low-level API is required here.
  aws s3api get-object --bucket "${ACCELERATOR_VALIDATION_BUCKET}" \
    --key "${PR_ZIP_KEY}" --version-id "${PR_ZIP_VERSION_ID}" /tmp/pr.zip >/dev/null

  # Reject zip-slip before writing anything to disk.
  if unzip -Z1 /tmp/pr.zip | grep -Eq '^/|(^|/)\.\.(/|$)'; then
    echo "ERROR: archive contains absolute or parent-relative paths." >&2
    exit 1
  fi
  unzip -q -o /tmp/pr.zip -d "${PR_WORK_DIR}"
}
```

Because the key no longer identifies the pull request, the script reports the submitter's
identity from object metadata. Metadata is untrusted, so it is echoed as data with control
characters stripped and length bounded, and is never used in a command or an API argument:

```bash
report_submission_metadata() {
  local meta
  meta=$(aws s3api head-object --bucket "${ACCELERATOR_VALIDATION_BUCKET}" \
           --key "${PR_ZIP_KEY}" --version-id "${PR_ZIP_VERSION_ID}" \
           --query 'Metadata' --output json)
  local pr sha
  pr=$(printf '%s' "${meta}"  | jq -r '.pr  // "unknown"' | tr -cd '[:alnum:]._-' | cut -c1-16)
  sha=$(printf '%s' "${meta}" | jq -r '.sha // "unknown"' | tr -cd '[:alnum:]'    | cut -c1-40)
  echo "Submission: PR ${pr}, commit ${sha} (self-reported by the uploader, not verified)"
  echo "Object:     s3://${ACCELERATOR_VALIDATION_BUCKET}/${PR_ZIP_KEY} version ${PR_ZIP_VERSION_ID}"
}
```

`s3api head-object --version-id` and `s3api get-object --version-id` both authorize against
`s3:GetObjectVersion`, which `ConfigValidatorRole` already holds.

`CONFIG_DIR="${PR_WORK_DIR}"` thereafter. Layer 1 uses `-c "${TOOLING_DIR}/yamllint.yml"`;
Layer 4 uses `--rules "${TOOLING_DIR}/guard-rules"`. Neither reads from `${PR_WORK_DIR}`.

### 3. Event-driven trigger

Per D2 (Option B) the upload target is a single fixed key, `prs/pr-config.zip`, and the
validation bucket is versioned so that concurrent uploads do not overwrite one another. The only
value the rule passes to the build is the S3-generated version-id.

```yaml
  ValidationBucket:
    Properties:
      # Option B requires versioning: the fixed key is overwritten by every PR, and the
      # build must read the exact version that triggered it.
      VersioningConfiguration:
        Status: Enabled
      NotificationConfiguration:
        EventBridgeConfiguration:
          EventBridgeEnabled: true

  PrUploadRule:
    Type: AWS::Events::Rule
    Properties:
      Name: !Sub '${AcceleratorPrefix}-ConfigValidator-PrUpload'
      EventPattern:
        source: ['aws.s3']
        detail-type: ['Object Created']
        detail:
          bucket:
            name: [!Ref ValidationBucket]
          object:
            # Single exact string. One value on one field, so no OR ambiguity.
            key: ['prs/pr-config.zip']
      Targets:
        - Id: StartValidation
          Arn: !GetAtt ConfigValidatorProject.Arn
          RoleArn: !GetAtt PrUploadRuleRole.Arn
          InputTransformer:
            InputPathsMap:
              versionId: '$.detail.object.version-id'
            InputTemplate: |
              {"environmentVariablesOverride":[{"name":"PR_ZIP_VERSION_ID","value":<versionId>,"type":"PLAINTEXT"}]}
```

The transformed input is a `StartBuild` request body. `projectName` is not supplied in the
template; EventBridge derives it from the target ARN. No other override appears, satisfying
Requirement 3.3's prohibition on buildspec, image, and source-location overrides.

`PR_ZIP_KEY` remains an environment variable on the project, but it is now a **template-owned
constant** (`prs/pr-config.zip`) rather than a per-build override. It is trusted input.
`PR_ZIP_VERSION_ID` is declared on the project with the value `unset` and is the only variable
the rule overrides.

Dot notation with a dashed segment is within the JSON path subset the input transformer
supports, so `$.detail.object.version-id` needs no bracket form. There is no validation of JSON
paths at rule-creation time, but a malformed *template* is rejected by `PutTargets`, so a
transformer error surfaces at stack deploy rather than at first build.

`PrUploadRuleRole` trusts `events.amazonaws.com` with `aws:SourceArn` bound to the rule ARN, and
holds exactly `codebuild:StartBuild` on the one project. This is the only principal in the
account with that permission.

#### Why the pattern is one exact string rather than a prefix plus a suffix

An earlier draft of this design used:

```yaml
            key: [{prefix: 'prs/'}, {suffix: '.zip'}]
```

That is wrong. Multiple values on a single field in an EventBridge event pattern are
**alternatives, not conjunctions** — the field matches if *any* listed value matches. The pattern
above therefore fires on any key under `prs/` regardless of extension, **or** on any `.zip`
anywhere in the bucket, which is materially broader than intended. EventBridge event patterns have
no `$and` operator, so an AND over two matchers on the same field cannot be expressed by listing
them.

With Option B's fixed key the problem disappears: the key is a compile-time constant, so the
pattern is a single exact string and matches exactly one object path. Should a bounded set of keys
ever be needed, the correct form is one `wildcard` matcher per alternative, each expressing the
whole shape:

```yaml
            key: [{wildcard: 'prs/*.zip'}]
```

The earlier note claiming that EventBridge patterns "cannot express the full key shape" was also
wrong, and is withdrawn: `wildcard` expresses prefix and suffix together in a single matcher. The
buildspec's own validation is retained as defence in depth, not because the pattern is incapable.
The fixed key contains no characters that require URL encoding, so differences in key encoding
between S3 notification mechanisms cannot affect the match.

### 4. Synth role policy, final form

```yaml
            Statement:
              - Sid: OrganizationsReadOnly
                Effect: Allow
                Action:
                  - organizations:ListAccounts
                  - organizations:ListRoots
                  - organizations:ListOrganizationalUnitsForParent
                  - organizations:ListChildren
                  - organizations:ListAccountsForParent
                Resource: '*'

              - !If
                - UseDynamoDb
                - Sid: DynamoDBConfigTableQuery
                  Effect: Allow
                  Action: dynamodb:Query
                  Resource: !Sub 'arn:${AWS::Partition}:dynamodb:${AWS::Region}:${AWS::AccountId}:table/${AcceleratorPrefix}-*'
                - !Ref 'AWS::NoValue'

              - Sid: SSMParameterRead
                Effect: Allow
                Action: [ssm:GetParameter, ssm:GetParameters, ssm:GetParametersByPath]
                Resource:
                  - !Sub 'arn:${AWS::Partition}:ssm:*:${AWS::AccountId}:parameter${AcceleratorSsmPrefix}/*'
                  - !Sub 'arn:${AWS::Partition}:ssm:*:${AWS::AccountId}:parameter/cdk-bootstrap/*'

              - !If
                - HasAdditionalSsmArns
                - Sid: SSMParameterReadAdditional
                  Effect: Allow
                  Action: [ssm:GetParameter, ssm:GetParameters]
                  Resource: !Ref AdditionalSsmReadArns
                - !Ref 'AWS::NoValue'

              - Sid: KMSDecryptViaSsmAndDynamoDb
                Effect: Allow
                Action: [kms:Decrypt, kms:DescribeKey]
                Resource: !Sub 'arn:${AWS::Partition}:kms:*:${AWS::AccountId}:key/*'
                Condition:
                  StringEquals:
                    'kms:ViaService':
                      - !Sub 'ssm.${AWS::Region}.amazonaws.com'
                      - !Sub 'dynamodb.${AWS::Region}.amazonaws.com'
                      - !If [UseCustomHomeRegion, !Sub 'ssm.${LzaHomeRegion}.amazonaws.com', !Ref 'AWS::NoValue']
                      - !If [UseCustomHomeRegion, !Sub 'dynamodb.${LzaHomeRegion}.amazonaws.com', !Ref 'AWS::NoValue']

              - Sid: STSIdentity
                Effect: Allow
                Action: sts:GetCallerIdentity
                Resource: '*'

              - Sid: EC2DescribeGlobalReadOnly
                Effect: Allow
                Action: [ec2:DescribeRegions, ec2:DescribeAvailabilityZones]
                Resource: '*'

              - !If
                - UseCrossAccount
                - Sid: CrossAccountLookupsWithinOrganization
                  Effect: Allow
                  Action: sts:AssumeRole
                  Resource: !Sub 'arn:${AWS::Partition}:iam::*:role/${ManagementAccountAccessRole}'
                  Condition:
                    StringEquals:
                      'aws:ResourceOrgID': !Ref OrganizationId
                - !Ref 'AWS::NoValue'
```

Removed relative to today: `organizations:DescribeOrganization`, `organizations:DescribeAccount`,
`dynamodb:Scan`, `dynamodb:GetItem`, `dynamodb:DescribeTable`, `kms:GenerateDataKey`, and the
unconditional cross-account `sts:AssumeRole`.

The `cfn_nag` W11 suppression reason is rewritten to cite only `organizations:List*`,
`sts:GetCallerIdentity`, and `ec2:Describe*` — the three that genuinely cannot take
resource-level permissions — and to note that KMS is condition-scoped rather than
resource-scoped.

### 5. Trust policies

```yaml
      AssumeRolePolicyDocument:
        Version: '2012-10-17'
        Statement:
          - Effect: Allow
            Principal: {Service: codebuild.amazonaws.com}
            Action: sts:AssumeRole
            Condition:
              StringEquals:
                'aws:SourceAccount': !Ref 'AWS::AccountId'
              ArnLike:
                # Built with !Sub from the project name, not !GetAtt, to avoid a
                # circular dependency between the role and the project.
                'aws:SourceArn': !Sub 'arn:${AWS::Partition}:codebuild:${AWS::Region}:${AWS::AccountId}:project/${AcceleratorPrefix}-ConfigValidator'
```

`SourceBuilderRole` receives the equivalent, bound to `${AcceleratorPrefix}-ConfigValidatorSourceBuilder`.

On the synth role, the `ArnLike` on `aws:PrincipalArn` is removed. The `Principal` is already a
single exact role ARN, so the condition could never narrow anything, and leaving it in place
implies a control that does not exist. A comment records why it is absent and points at
`accelerator-stack.ts:1836-1874` for the cases where upstream's idiom does apply — resources
reachable by many roles across many accounts.

### 6. Version gate

Two independent checks replace the tautology:

```bash
norm_version() { printf '%s' "${1#v}"; }

BUNDLE_VERSION="$(jq -r '.version' "${LZA_WORK_DIR}/lza-source/source/package.json")"
TARGET_VERSION="$(norm_version "${ACCELERATOR_VERSION}")"
BUNDLE_VERSION="$(norm_version "${BUNDLE_VERSION}")"

# Check A - bundle identity: did the source builder produce what we asked for?
if [ "${BUNDLE_VERSION}" != "${TARGET_VERSION}" ]; then
  echo "ERROR: bundle contains LZA ${BUNDLE_VERSION} but LzaVersion is ${TARGET_VERSION}." >&2
  echo "Re-run ${ACCELERATOR_PREFIX}-ConfigValidatorSourceBuilder to rebuild the bundle." >&2
  exit 1
fi

# Check B - environment alignment: does it match the LZA actually installed?
if [ -z "${ACCELERATOR_PIPELINE_VERSION:-}" ]; then
  echo "ERROR: could not resolve the installed LZA version from" >&2
  echo "  ${ACCELERATOR_SSM_PARAM_NAME_PREFIX}/${INSTALLER_STACK_NAME}/version" >&2
  echo "Confirm InstallerStackName matches your deployed installer stack. Failing closed." >&2
  exit 1
fi
INSTALLED_VERSION="$(norm_version "${ACCELERATOR_PIPELINE_VERSION}")"
if [ "${BUNDLE_VERSION}" != "${INSTALLED_VERSION}" ]; then
  echo "ERROR: validating against LZA ${BUNDLE_VERSION}, but ${INSTALLED_VERSION} is installed." >&2
  exit 1
fi
```

Check A compares the bundle to a stack parameter. Check B compares the bundle to a parameter
written by a *different* stack (the LZA installer). The regression test in
`tests/test_version_gate.py` asserts that the two SSM paths referenced by the template are
distinct and that neither `ACCELERATOR_VERSION` nor `ACCELERATOR_PIPELINE_VERSION` resolves from
`config-validator/version`.

`${AcceleratorSsmPrefix}/config-validator/version` remains as an advertisement parameter but is
no longer read by the gate.

### 7. Bundle integrity

Source builder additions:

```yaml
                - sha256sum /tmp/lza-${ACCELERATOR_VERSION}.tar.gz | awk '{print $1}' > /tmp/digest.txt
                - aws s3 cp /tmp/lza-${ACCELERATOR_VERSION}.tar.gz s3://${ACCELERATOR_SOURCE_BUCKET}/lza-${ACCELERATOR_VERSION}.tar.gz
                - |
                  aws ssm put-parameter \
                    --name "${ACCELERATOR_SSM_PARAM_NAME_PREFIX}/config-validator/source-digest" \
                    --type String --overwrite --value "$(cat /tmp/digest.txt)"
```

`SourceBuilderRole` gains `ssm:PutParameter` on that one path.

Validation side — download to a file, verify, then extract:

```bash
BUNDLE=/tmp/lza-bundle.tar.gz
aws s3 cp "s3://${ACCELERATOR_SOURCE_BUCKET}/lza-${ACCELERATOR_VERSION}.tar.gz" "${BUNDLE}" --only-show-errors

if [ -z "${ACCELERATOR_SOURCE_DIGEST:-}" ]; then
  echo "ERROR: no published digest for the LZA bundle. Failing closed." >&2
  exit 1
fi
echo "${ACCELERATOR_SOURCE_DIGEST}  ${BUNDLE}" | sha256sum -c - || {
  echo "ERROR: LZA bundle digest mismatch. Refusing to execute." >&2
  exit 1
}

if tar -tzf "${BUNDLE}" | grep -Eq '^/|(^|/)\.\.(/|$)'; then
  echo "ERROR: bundle contains absolute or parent-relative paths." >&2
  exit 1
fi
tar -xzf "${BUNDLE}" -C "${LZA_WORK_DIR}/lza-source" --no-same-owner
```

The `git clone` fallback is deleted outright. With `set -euo pipefail`, an unset
`ACCELERATOR_SOURCE_BUCKET` now aborts rather than silently routing to an unauthenticated
internet clone.

Source bucket write restriction:

```yaml
          - Sid: RestrictWritesToPublishers
            Effect: Deny
            Principal: '*'
            Action: ['s3:PutObject', 's3:DeleteObject']
            Resource: !Sub '${SourceBucket.Arn}/*'
            Condition:
              StringNotLike:
                'aws:PrincipalArn': !If
                  - HasToolingPublisher
                  - [!GetAtt SourceBuilderRole.Arn, !Ref ToolingPublisherArn, !Sub 'arn:${AWS::Partition}:iam::${AWS::AccountId}:root']
                  - [!GetAtt SourceBuilderRole.Arn, !Sub 'arn:${AWS::Partition}:iam::${AWS::AccountId}:root']
```

The account-root entry keeps the platform team's own admin path working; tighten it to a named
deploy role in environments that have one.

### 8. Layer 4, fail closed

```bash
GUARD_RULES_DIR="${TOOLING_DIR}/guard-rules"
rules_present() { [ -d "${GUARD_RULES_DIR}" ] && [ -n "$(ls -A "${GUARD_RULES_DIR}"/*.guard 2>/dev/null)" ]; }

if ! rules_present; then
  if [ "${ACCELERATOR_GUARD_RULES_REQUIRED}" = "true" ]; then
    echo "ERROR: GuardRulesRequired=true but no rules found in ${GUARD_RULES_DIR}." >&2
    layer_result 4 cfn-guard FAIL; exit 1
  fi
  layer_result 4 cfn-guard NOT_CONFIGURED
elif ! command -v cfn-guard >/dev/null 2>&1; then
  echo "ERROR: guard rules are present but cfn-guard is unavailable. Failing closed." >&2
  layer_result 4 cfn-guard FAIL; exit 1
elif [ ! -d "${SYNTH_OUT}" ]; then
  echo "ERROR: guard rules are present but no synth output at ${SYNTH_OUT}. Failing closed." >&2
  layer_result 4 cfn-guard FAIL; exit 1
else
  cfn-guard validate --data "${SYNTH_OUT}" --rules "${GUARD_RULES_DIR}" --show-summary fail \
    && layer_result 4 cfn-guard PASS \
    || { layer_result 4 cfn-guard FAIL; exit 1; }
fi
```

The `install-cfn-guard.sh` bootstrap ends in a bare failure, not `|| echo`. `layer_result` emits
the `##LAYER|` marker described in D5.

### 9. Buckets

Applied to `ValidationBucket` and `SourceBucket`:

```yaml
    DeletionPolicy: Delete            # SourceBucket: Retain
    UpdateReplacePolicy: Retain
    Properties:
      OwnershipControls:
        Rules: [{ObjectOwnership: BucketOwnerEnforced}]
      LoggingConfiguration:
        DestinationBucketName: !Ref AccessLogsBucket
        LogFilePrefix: !Sub '${AcceleratorPrefix}-ConfigValidator/<bucket>/'
```

Validation bucket lifecycle gains the multipart rule, and — because D2 option B makes the bucket
versioned — noncurrent-version expiry and delete-marker cleanup. Without these two, every PR ever
submitted would be retained as a noncurrent version behind the one fixed key, and the existing
`ExpirationInDays` rule would accumulate expired delete markers indefinitely:

```yaml
          - Id: AbortIncompleteUploads
            Status: Enabled
            AbortIncompleteMultipartUpload: {DaysAfterInitiation: 1}
          - Id: ExpireNoncurrentPrZips
            Status: Enabled
            NoncurrentVersionExpirationInDays: !Ref PRZipRetentionDays
          - Id: RemoveExpiredDeleteMarkers
            Status: Enabled
            ExpiredObjectDeleteMarker: true
```

`ExpiredObjectDeleteMarker` cannot share a rule with `ExpirationInDays`, so it is declared
separately from the existing `CleanUpOldPrZips` rule.

Source bucket lifecycle gains version expiry:

```yaml
          - Id: ExpireNoncurrentSourceVersions
            Status: Enabled
            NoncurrentVersionExpirationInDays: !Ref SourceNoncurrentVersionExpirationDays
```

Both bucket policies gain, alongside the existing `EnforceTLSRequestsOnly`:

```yaml
          - Sid: DenyUnencryptedObjectUploads
            Effect: Deny
            Principal: '*'
            Action: 's3:PutObject'
            Resource: !Sub '${ValidationBucket.Arn}/*'
            Condition:
              StringNotEquals:
                's3:x-amz-server-side-encryption': 'AES256'
```

`AccessLogsBucket` is new: `BucketOwnerEnforced`, public access fully blocked, AES256, a TLS-deny
policy, an S3-log-delivery bucket policy, and its own expiry lifecycle. It carries
`DeletionPolicy: Retain`.

### 10. Log groups and concurrency

```yaml
  ConfigValidatorLogGroup:
    Type: AWS::Logs::LogGroup
    DeletionPolicy: Retain
    UpdateReplacePolicy: Retain
    Properties:
      LogGroupName: !Sub '/aws/codebuild/${AcceleratorPrefix}-ConfigValidator'
      RetentionInDays: !Ref LogRetentionDays
```

An equivalent group is declared for the source builder. The `ConfigValidatorRole` logs statement
narrows from `/aws/codebuild/*` to:

```yaml
                Resource:
                  - !GetAtt ConfigValidatorLogGroup.Arn
                  - !Sub '${ConfigValidatorLogGroup.Arn}:log-stream:*'
```

### 11. Detection

> **Not implemented.** This section is retained as the design of record for anyone who revives the
> work, but no resource below exists in `lza-config-validator.yaml`. See D6 for why, for the two
> KMS constraints that govern the key and topic policies, and for the compensating control.

```yaml
  SecurityNotificationTopic:
    Type: AWS::SNS::Topic
    Condition: UseNotifications
    Properties:
      TopicName: !Sub '${AcceleratorPrefix}-ConfigValidator-Security'
      KmsMasterKeyId: !Ref SecurityNotificationKey

  BuildOverrideDetectionRule:
    Type: AWS::Events::Rule
    Condition: UseNotifications
    Properties:
      Description: 'A validation build was started with an override. Validation never requires one.'
      EventPattern:
        source: ['aws.codebuild']
        detail-type: ['AWS API Call via CloudTrail']
        detail:
          eventSource: ['codebuild.amazonaws.com']
          eventName: ['StartBuild', 'StartBuildBatch']
          requestParameters:
            projectName: [!Ref ConfigValidatorProject]
            $or:
              - buildspecOverride: [{exists: true}]
              - imageOverride: [{exists: true}]
              - privilegedModeOverride: [{exists: true}]
              - sourceTypeOverride: [{exists: true}]
              - sourceLocationOverride: [{exists: true}]
              - serviceRoleOverride: [{exists: true}]
      Targets:
        - Id: Notify
          Arn: !Ref SecurityNotificationTopic
```

A second rule matches `sts:AssumeRole` on the synth role where the session issuer is
`anything-but` the `ConfigValidatorRole` ARN. A third, conditional on `UseCrossAccount`, matches
`AssumeRole` events issued *by* the synth role, giving visibility into cross-account use while it
is enabled.

The topic policy grants `events.amazonaws.com` `sns:Publish` scoped by `aws:SourceArn` to the
three rule ARNs.

CloudTrail is a prerequisite, not something this stack creates. The README records that a trail
delivering management events must exist in the deployment region, and that `AssumeRole` calls
against the global STS endpoint surface in `us-east-1`.

### 12. Uninstall script

Deletion-role lifecycle becomes trap-guarded and account-tracked:

```bash
DELETION_ROLE_ACCOUNTS=()

cleanup_all_deletion_roles() {
  local acct
  for acct in "${DELETION_ROLE_ACCOUNTS[@]:-}"; do
    [ -z "$acct" ] && continue
    assume_into "$acct" || continue
    cleanup_deletion_role
    clear_creds
  done
}
trap cleanup_all_deletion_roles EXIT INT TERM
```

The role's trust gains a source-account condition, and `AdministratorAccess` is replaced with an
inline policy covering what stack deletion needs (`cloudformation:*` on stacks, plus the
delete/describe verbs for the resource types LZA stacks own). The header comment is updated to
state that the role is scoped, not administrative.

`eval` is removed by shifting to argument arrays:

```bash
run_del() {
  local noun="$1"; shift
  if [ "$EXECUTE" != true ]; then printf "Would remove %s\n" "$(fit "$noun" "$(avail_for 13)")"; return 0; fi
  printf "Removing %s... " "$(fit "$noun" "$(avail_for 29)")"
  local out rc
  out=$("$@" 2>&1); rc=$?
  ...
}
# call sites become:
run_del "SSM parameter $p" aws ssm delete-parameter --name "$p" --region "$region"
```

`cleanup_deletion_role`, currently a two-command string, splits into two `run_act` calls.

`teardown_org_policies` filters on the configured prefix and warns first:

```bash
  warn "This deletes SCPs/RCPs whose name begins with '${PREFIX}'. Policies created outside LZA are not touched."
  pols=$(aws organizations list-policies --filter "$ptype" \
          --query "Policies[?starts_with(Name, '${PREFIX}')].[Id,Name]" --output text 2>/dev/null)
```

Confirmation requires the management account ID, `--include-security-services` requires a second
distinct phrase, `is_validator` anchors its patterns to the configured prefixes, and bucket-policy
removal is logged by name.

### 13. Workflow

`validate-pr.yml` loses the AWS-side start and gains discovery plus a bounded wait:

- Upload to the fixed key `prs/pr-config.zip`, capturing the version-id the write produced and
  recording the PR number and commit SHA as object metadata. `aws s3 cp` returns no version-id, so
  the low-level API is required:

  ```bash
  VERSION_ID=$(aws s3api put-object \
    --bucket "${S3_BUCKET}" --key 'prs/pr-config.zip' --body pr-config.zip \
    --server-side-encryption AES256 \
    --metadata "pr=${PR_NUMBER},sha=${GITHUB_SHA}" \
    --query VersionId --output text)
  ```

- Poll `codebuild:ListBuildsForProject` and `codebuild:BatchGetBuilds`, matching a build whose
  `environment.environmentVariables` contains `PR_ZIP_VERSION_ID` equal to `${VERSION_ID}`. Fail
  after `BUILD_DISCOVERY_TIMEOUT` with a message pointing at the EventBridge rule. The version-id
  is unique per upload, so re-running the workflow on the same commit cannot match a stale build —
  a defect the key-based correlation of D2 option A had.
- Stream logs with a forward-only token and an overall deadline.
- Parse `##LAYER|` markers into `$GITHUB_STEP_SUMMARY`, including failing-layer output.
- `timeout-minutes` on every job in both workflows.
- All actions SHA-pinned with a trailing version comment; `stelligent/cfn_nag` likewise.

The packaging step excludes `.github/`, `scripts/`, and `docs/`, and the `paths:` trigger drops
`buildspec.yml` and `scripts/validate-config-pr.sh`.

### 14. Tests

| File | Asserts | Req |
|---|---|---|
| `tests/test_prefix_naming.py` | existing prefix/partition invariants, retained | — |
| `tests/test_version_gate.py` | the gate's two operands resolve from different SSM paths | 7.8 |
| `tests/test_iam_policy_invariants.py` | `Resource: '*'` only with allow-listed actions; every `sts:AssumeRole` is single-account or `aws:ResourceOrgID`-conditioned; no `codebuild:StartBuild` on the CI identity | 17.5, 17.6, 3.1 |
| `tests/test_invalid_fixture_integrity.py` | `example-config-invalid` still contains its seeded `NonExistentOU` defect | 17.3 |
| `make test-negative` | real `validate-config` fails on `example-config-invalid` | 17.3 |

The structural tests need a YAML parser that tolerates CloudFormation intrinsics. A shared
`tests/cfn_loader.py` registers a permissive multi-constructor for `!`-prefixed tags, and
`pyyaml` is added as a pinned CI and dev dependency.

Layer 1's configuration consolidates: `.yamllint.yml` becomes the single source, published to
`tooling/yamllint.yml` and consumed by both `make yaml` and Layer 1, eliminating the current
divergence between the inline rule string and the checked-in file.

---

## Deviations from requirements

**Requirements 3.3, 3.4, 3.6, 6.1, and 11.x** were written against D2 option A, which has since
been rejected (see D2). The requirements document has **not** been changed; the divergences are
recorded here for review:

| Requirement | As written | Under option B |
|---|---|---|
| 3.3 | The rule "SHALL pass the S3 object key to the build as an environment variable override" | The rule passes the object **version-id**. The key is a template constant, not an override. The clause's substantive half — no buildspec, image, or source-location override — is met unchanged. |
| 3.4 | The buildspec "SHALL reject any object key that does not match `^prs/[0-9]+/[0-9a-f]{40}\.zip$`" | Vacuous: the key is no longer variable. The equivalent control is the version-id gate `^[A-Za-z0-9._-]{1,1024}$` plus an assertion that `PR_ZIP_KEY` still equals the template constant. |
| 3.6 | The workflow "SHALL locate the triggered build by correlating the object key it uploaded" | Correlates on the version-id `PutObject` returned. Strictly more precise; the key is now identical across all builds and cannot correlate anything. |
| 6.1 | `s3:PutObject` "SHALL be scoped to `${ValidationBucket.Arn}/prs/*`" | Scoped to the exact object ARN `${ValidationBucket.Arn}/prs/pr-config.zip`. Satisfies the requirement's intent and is tighter than its letter. |
| 11.2, 11.4, 11.5 | Versioning and noncurrent-version expiry are specified for the source bucket only | The validation bucket must now also be versioned, and needs `NoncurrentVersionExpirationInDays` plus `ExpiredObjectDeleteMarker` (see §9), or one fixed key accumulates every archive ever submitted. |

**Requirement 13 (13.1 through 13.6) is unimplemented.** Phase 6 was descoped by decision, not
deferred (see D6). The requirements document has **not** been changed; the divergence is recorded
here:

| Requirement | As written | As implemented |
|---|---|---|
| 13.1 | An SNS topic for validator security notifications, KMS-encrypted, with a `NotificationEmail` parameter | **Not implemented.** No topic and no key. The `NotificationEmail` parameter exists in the template from task 1 and has no consumer. |
| 13.2 | An EventBridge rule on CloudTrail `StartBuild` events carrying any override, targeting the topic | **Not implemented.** No alerting on a build started with an override. Only an account administrator can now reach this API (D6); the exposure is unwatched. |
| 13.3 | An EventBridge rule on CloudTrail `AssumeRole` events for the synth role from an unexpected issuer | **Not implemented.** No alerting on the synth role being assumed by any principal other than `ConfigValidatorRole`. |
| 13.4 | WHEN `EnableCrossAccountLookups` is `true`, an additional rule on `AssumeRole` events issued by the synth role | **Not implemented.** Cross-account use of the synth role is unmonitored when the feature is enabled. Residual risk 5 loses the visibility it assumes. |
| 13.5 | All detection resources conditional on `EnableSecurityNotifications`, defaulting to `true` | **Vacuous.** The parameter and the `UseNotifications`/`HasNotificationEmail` conditions exist; there are no resources to gate. |
| 13.6 | `README.md` states the CloudTrail prerequisite for the rules to fire | **Superseded.** There are no rules whose prerequisite needs documenting. Task 41 should instead document the absence of detection and the compensating control from D6. |

The compensating control an operator should apply in place of these rules is in D6.

**Requirement 17.3** asks that `make lint` include a negative test asserting validation fails on
`example-config-invalid/`. A true negative test needs the LZA source bundle and AWS credentials,
because `validate-config` resolves account IDs through `organizations:ListAccounts`
(`accounts-config.ts:488-510`) before reaching the cross-reference validators that catch the
seeded defect. It therefore cannot run in the hermetic `make lint` path. The design splits it:
`make lint` runs a fixture-integrity test that fails if the seeded defect is ever removed, and a
separate opt-in `make test-negative` performs the real end-to-end assertion. This is a conscious
narrowing of 17.3 and should be confirmed during review.

---

## Residual risk

1. **The long-lived access key remains.** After this design it grants `s3:PutObject` on the single
   key `prs/pr-config.zip`, three read-only CodeBuild/Logs actions, and nothing else. A holder can
   submit arbitrary configurations for validation and read the resulting logs. They cannot execute
   commands, they cannot reach any AWS resource outside that one object, and no string they choose
   reaches the body of an AWS API call made by another principal. Migrating to
   GitHub OIDC remains the recommended next step and is explicitly out of scope here.
2. **`StartBuild` overrides cannot be prevented by policy** for any principal that does hold the
   API — currently only `PrUploadRuleRole`, plus any account administrator who can grant it to
   themselves. Requirement 13.2 existed to make this detective rather than preventive; it is
   **not implemented** (D6), so this exposure is now unmonitored inside the account. The
   compensating control in D6 moves the detection to the organisation's own alerting.
3. **Validation reads real organization metadata.** Account names, emails, IDs, OU structure, VPC
   IDs, and accelerator SSM parameters are readable by the synth role by design, because LZA's
   validator reads them. This is information disclosure, not privilege.
4. **`cdk synth` executes the LZA source bundle**, which is trusted and now digest-verified, and
   parses configuration files as data. CloudFormation templates referenced by
   `customizations-config.yaml` are read, not executed.
5. **Cross-account lookups, when enabled**, still assume a role whose name the configuration
   dictates and which in a Control Tower organization is administrative. The `aws:ResourceOrgID`
   condition bounds it to the organization. Requirement 13.4 was to make its use visible and is
   **not implemented** (D6), so the bound is the only control here and cross-account use is not
   surfaced anywhere. Teams that need this feature should weigh it explicitly and should add the
   synth-role alerting described in D6 before enabling it.
6. **A placeholder central-log KMS ARN** appears in synthesized templates when cross-account
   lookups are off. Layer 3 verifies that synthesis succeeds and stacks are well-formed; it does
   not diff templates against a deployed state, so this does not weaken any existing assertion.

---

## Rollout

Ordered so that no step leaves the validator in a state that is less safe than the one before it.

1. **Break the escalation first.** Set `EnableCrossAccountLookups=false` on the existing stack.
   One parameter change, immediately removes the organization-wide reach, and is independently
   revertible.
2. **Publish `tooling/`.** Upload the script, `yamllint.yml`, guard rules, and the cfn-guard
   bootstrap to the source bucket. Re-run the source builder so the digest parameter exists.
3. **Switch execution and triggering** — inline buildspec, `NO_SOURCE`, validation-bucket
   versioning, EventBridge rule, CI policy narrowed. The design-option question that task 10 was
   to settle is closed: option B is chosen on the injection-exposure grounds recorded in D2, and
   no spike is required.
4. **Remaining IAM, integrity, bucket, and logging work**, which are independent of each other.
   The detection work that originally sat in this step is descoped (D6); the compensating control
   there is an operator action outside this stack.
5. **Uninstall script, dependency pinning, workflow, tests, documentation.**

### Backward compatibility

Breaking changes for existing deployments, all of which belong in
`docs/migration-v1-to-v2.md`:

- `buildspec.yml` and `scripts/validate-config-pr.sh` are no longer copied into the
  configuration repository; consumers delete them.
- New required parameters: `ManagementAccountId`. Deployments already in the management account
  must set `AllowManagementAccountDeployment=true` or relocate.
- `InstallerStackName` must match the real installer stack, or Check B fails closed by design.
- The CI identity loses `codebuild:StartBuild`; the workflow must be updated in the same change.
- `tooling/` must be populated before the first build, or the build fails at `pre_build`.
- The validation bucket becomes versioned and all uploads move to the single key
  `prs/pr-config.zip`. Enabling versioning on an existing bucket is a non-destructive update, but
  it cannot be undone (only suspended), and objects written before the change report a
  `version-id` of `null`, which the buildspec rejects. Existing `prs/<num>/<sha>.zip` objects are
  left to the lifecycle rule; nothing reads them after the cutover.
