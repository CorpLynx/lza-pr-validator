# LZA Config Validator - local dev checks (mirror .github/workflows/ci.yml)
#
# Usage:
#   make lint      # run all checks
#   make cfn-lint  # CloudFormation lint
#   make yaml      # yamllint
#   make shell     # shellcheck + bash syntax
#   make cfn-nag   # security scan (requires the cfn-nag gem on Ruby >= 2.7, < 4.0)
#   make publish-tooling  # upload the trusted tooling bundle to the source bucket
#
# The cfn-nag Ruby upper bound is real, not caution: kwalify 0.7.2 calls
# StringScanner#peep, which was removed in Ruby 4.
#
# publish-tooling variables:
#   STACK_NAME     validator stack to read the SourceS3BucketName output from
#                  (default AWSAccelerator-ConfigValidator)
#   SOURCE_BUCKET  bucket name, bypassing the stack lookup entirely
#   AWS_REGION     region for the AWS CLI calls (default: CLI/profile default)

TEMPLATE     := lza-config-validator.yaml
MEMBER_TEMPLATE := lza-config-validator-member-role.yaml
TEMPLATES    := $(TEMPLATE) $(MEMBER_TEMPLATE)
SCRIPTS      := scripts/*.sh tooling/*.sh

# Trusted tooling bundle: the prefix is the trust boundary, so the contents are
# enumerated here rather than globbed from the working tree.
STACK_NAME     ?= AWSAccelerator-ConfigValidator
SOURCE_BUCKET  ?=
TOOLING_PREFIX := tooling
YAMLLINT_CONFIG := .yamllint.yml
TOOLING_FILES  := $(YAMLLINT_CONFIG) tooling/install-cfn-guard.sh scripts/validate-config-pr.sh
GUARD_RULES_DIR := guard-rules
AWS_REGION_ARG := $(if $(AWS_REGION),--region $(AWS_REGION),)
# The source bucket policy denies a PutObject that does not explicitly request AES256
# (DenyUnencryptedObjectUploads). The bucket's default encryption does not satisfy that
# condition, so every upload below has to state it or publish-tooling gets AccessDenied.
SSE_ARG := --sse AES256

.PHONY: lint cfn-lint yaml shell cfn-nag test publish-tooling

lint: cfn-lint yaml shell test

test:
	@echo "==> naming + partition tests"
	python3 tests/test_prefix_naming.py

cfn-lint:
	@echo "==> cfn-lint"
	cfn-lint $(TEMPLATES)

yaml:
	@echo "==> yamllint"
	yamllint -c .yamllint.yml example-config/ $(TEMPLATES)

shell:
	@echo "==> shellcheck + bash -n"
	shellcheck $(SCRIPTS)
	@for f in $(SCRIPTS); do bash -n "$$f"; done

cfn-nag:
	@echo "==> cfn_nag_scan"
	@for t in $(TEMPLATES); do cfn_nag_scan --input-path "$$t" || exit 1; done

# Publishes the trusted tooling bundle to s3://<source bucket>/$(TOOLING_PREFIX)/.
# The build reads Layer 1 rules, the guard rules, and the validator script from
# there, so this target must be run before the first validation build and after
# any change to those files. Fails closed: never a silent no-op.
publish-tooling:
	@echo "==> publish-tooling"
	@set -eu; \
	for f in $(TOOLING_FILES); do \
	  [ -f "$$f" ] || { echo "ERROR: missing local file: $$f" >&2; exit 1; }; \
	done; \
	bucket='$(SOURCE_BUCKET)'; \
	if [ -z "$$bucket" ]; then \
	  if [ -z '$(STACK_NAME)' ]; then \
	    echo "ERROR: no source bucket. Set SOURCE_BUCKET=<bucket> or STACK_NAME=<stack>." >&2; \
	    exit 1; \
	  fi; \
	  echo "--> reading SourceS3BucketName from stack $(STACK_NAME)"; \
	  bucket=$$(aws cloudformation describe-stacks $(AWS_REGION_ARG) \
	    --stack-name '$(STACK_NAME)' \
	    --query "Stacks[0].Outputs[?OutputKey=='SourceS3BucketName'].OutputValue" \
	    --output text) || bucket=''; \
	fi; \
	if [ -z "$$bucket" ] || [ "$$bucket" = 'None' ]; then \
	  echo "ERROR: could not resolve the source bucket name." >&2; \
	  echo "  Tried the SourceS3BucketName output of stack '$(STACK_NAME)'." >&2; \
	  echo "  Pass it directly with: make publish-tooling SOURCE_BUCKET=<bucket>" >&2; \
	  exit 1; \
	fi; \
	ls $(GUARD_RULES_DIR)/*.guard >/dev/null 2>&1 || \
	  { echo "ERROR: no .guard files in $(GUARD_RULES_DIR)/; refusing to publish an empty rule set." >&2; exit 1; }; \
	dest="s3://$$bucket/$(TOOLING_PREFIX)"; \
	echo "--> destination $$dest/"; \
	aws s3 cp $(AWS_REGION_ARG) $(SSE_ARG) $(YAMLLINT_CONFIG) "$$dest/yamllint.yml"; \
	aws s3 cp $(AWS_REGION_ARG) $(SSE_ARG) scripts/validate-config-pr.sh "$$dest/validate-config-pr.sh"; \
	aws s3 cp $(AWS_REGION_ARG) $(SSE_ARG) tooling/install-cfn-guard.sh "$$dest/install-cfn-guard.sh"; \
	aws s3 sync $(AWS_REGION_ARG) $(SSE_ARG) --delete --exclude '*' --include '*.guard' \
	  $(GUARD_RULES_DIR)/ "$$dest/guard-rules/"; \
	echo "--> published $(TOOLING_PREFIX)/ to $$bucket"
