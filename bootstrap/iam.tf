# ---------------------------------------------------------------------------
# CI identities.
#
# Threat model: assume the CI pipeline is compromised — an attacker has write
# access to the repository and can therefore modify workflows, open and merge
# pull requests, and reach both roles. The goal is not that nothing happens; it
# is that the blast radius is small, bounded, and fully recorded.
#
# Consequences of that assumption, each implemented below:
#
#   * Neither role uses an AWS managed policy. AdministratorAccess and
#     ReadOnlyAccess are both far wider than this account needs, and AWS can
#     widen them further without notice. Every permission is enumerated.
#   * The apply role's IAM write permission is confined to application roles
#     and policies named `${project}-*`, every role it creates or edits must
#     carry the permissions boundary, and it may pass a role only to Lambda
#     and only if the role is named `${project}-*-execution`. Anything else in
#     IAM — its own identities, the boundary, the guardrails, the spend brake
#     and the role AWS Budgets uses to apply it, Identity Center's roles — is
#     out of reach by name, so privilege escalation has no first step.
#
#     NAMING IS LOAD-BEARING. A boundary-less role named `${project}-*` that a
#     human creates by hand must be added to ci_control_plane_arns, or CI can
#     re-trust it. Execution roles created by infra/ must end in `-execution`
#     or CI cannot pass them to Lambda.
#   * Everything is region-locked. The standard denial-of-wallet play is to
#     launch compute in every region simultaneously; here all but two regions
#     reject the call outright.
#   * Expensive service families are denied explicitly, on top of not being
#     allowlisted, so that carelessly widening the allowlist later cannot
#     silently re-enable them.
#   * State and audit history are append-mostly: object versions cannot be
#     deleted and logging cannot be stopped, so an attacker cannot encrypt or
#     erase the record of what they did.
#
# Expanding scope is meant to be a deliberate, reviewable act: add the specific
# actions to the allowlist below, in a pull request.
# ---------------------------------------------------------------------------

locals {
  plan_role_name  = "${var.project}-gha-plan"
  apply_role_name = "${var.project}-gha-apply"
  boundary_name   = "${var.project}-ci-permissions-boundary"
  guardrail_name  = "${var.project}-ci-guardrails"

  iam_root = "arn:${local.partition}:iam::${local.account_id}"

  app_guardrail_name = "${var.project}-ci-app-guardrails"

  plan_role_arn     = "${local.iam_root}:role/${local.plan_role_name}"
  apply_role_arn    = "${local.iam_root}:role/${local.apply_role_name}"
  boundary_arn      = "${local.iam_root}:policy/${local.boundary_name}"
  guardrail_arn     = "${local.iam_root}:policy/${local.guardrail_name}"
  app_guardrail_arn = "${local.iam_root}:policy/${local.app_guardrail_name}"
  oidc_arn          = "${local.iam_root}:oidc-provider/token.actions.githubusercontent.com"
  budgets_role_arn  = "${local.iam_root}:role/${var.project}-budgets-action"
  spend_brake_arn   = "${local.iam_root}:policy/${var.project}-spend-brake"

  # The things CI must never be able to touch: its own identities, the policies
  # that constrain it, the trust anchor, and the spend brake together with the
  # role AWS Budgets assumes to apply it.
  #
  # The last two were missing. Both are bootstrap-owned and carry no boundary,
  # and ManageApplicationRoles below grants role and policy writes — so CI
  # could rewrite the brake into a no-op with CreatePolicyVersion, delete it,
  # or re-trust its executor. A circuit breaker CI can disarm is not one-way.
  ci_control_plane_arns = [
    local.plan_role_arn,
    local.apply_role_arn,
    local.boundary_arn,
    local.guardrail_arn,
    local.app_guardrail_arn,
    local.oidc_arn,
    local.budgets_role_arn,
    local.spend_brake_arn,
  ]

  # The IAM objects CI is allowed to manage, by name. infra/ creates
  # `${project}-api-execution` and `${project}-generate-execution`; nothing it
  # creates may ever be named otherwise, and nothing bootstrap creates under
  # this prefix may lack the boundary without also appearing in the list above.
  app_role_arn_pattern       = "${local.iam_root}:role/${var.project}-*"
  app_policy_arn_pattern     = "${local.iam_root}:policy/${var.project}-*"
  execution_role_arn_pattern = "${local.iam_root}:role/${var.project}-*-execution"

  state_bucket_arn = aws_s3_bucket.state.arn
  trail_bucket_arn = aws_s3_bucket.trail.arn

  # The application's document bucket, owned by infra/ and named there as
  # `${project}-docs-<account>-<region>-an` (see infra/s3.tf). Constructed
  # rather than read from infra's state, because this module cannot depend on
  # infra's — but the two names must match or the denies below protect
  # nothing. Uploaded PDFs are the only user data in the system.
  docs_bucket_arn = "arn:${local.partition}:s3:::${var.project}-docs-${local.account_id}-${var.aws_region}-an"

  # Cloudflare API tokens for the DNS records in infra/dns.tf. A human writes
  # them with scripts/cloudflare-setup.sh, and the CI workflows read them with
  # the AWS CLI. They are never in state.
  #
  # The path is outside /${var.project}/ on purpose. The permissions boundary
  # lets application roles read all of /${var.project}/*, so a token there
  # could be reachable from a Lambda function.
  cloudflare_parameter_prefix = "arn:${local.partition}:ssm:${var.aws_region}:${local.account_id}:parameter/ci/cloudflare"
  cloudflare_dns_read_arn     = "${local.cloudflare_parameter_prefix}/dns-read"
  cloudflare_dns_edit_arn     = "${local.cloudflare_parameter_prefix}/dns-edit"

  # Immutable-form subject. See var.github_owner_id.
  github_sub_prefix = "repo:${var.github_owner}@${var.github_owner_id}/${var.github_repo}@${var.github_repo_id}"

  # Services whose API calls are not region-scoped, and so must be exempt from
  # the region lock or they would break entirely.
  #
  # The Bedrock entries are the non-obvious ones, and they are here because
  # cross-region inference makes model invocation genuinely multi-region.
  #
  # **A cross-region inference profile authorizes each of its routing targets
  # with `aws:RequestedRegion` set to that target's region, not the caller's.**
  # A geographic profile such as `us.anthropic.claude-sonnet-5` routes through
  # every region in its geography, so one call is authorized many times, mostly
  # against regions this lock does not allow. A `global.` profile is worse: it
  # adds a *region-less* target, `arn:aws:bedrock:::foundation-model/...`,
  # authorized with no `aws:RequestedRegion` at all — and `StringNotEquals`
  # against a missing key is true, so the deny fires on that one too.
  #
  # **This model cannot be reached without such a profile.** In-region inference
  # is unavailable for it in every region, so there is no configuration that
  # keeps a single-region authorization and still runs. The choice was: exempt
  # these actions, widen the region list for every service, or give up the model.
  # This is the narrowest of the three.
  #
  # The exemption is scoped to the endpoint region being an allowed one, which
  # is the part a brief detour to `bedrock-mantle` would have given up: that
  # endpoint has no Canadian presence, so the caller itself would have sat
  # outside the lock rather than its routing targets.
  #
  # What still constrains this action:
  #   * `bedrock_allowed_model_arns` — sonnet and haiku patterns only. Opus and
  #     Fable are absent and unreachable.
  #   * Inference creates no persistent resource, so this cannot be used to
  #     stand something up in an unwatched region.
  #   * The trail is multi-region, so the calls are still recorded.
  #   * DAILY_DOCUMENT_CAP, MAX_PAGES, MAX_DOCUMENT_BYTES, MAX_OUTPUT_TOKENS and
  #     the budget spend brake bound the spend.
  #
  # What it costs: a compromised role may run inference on the approved models
  # from any region.
  #
  # Debugging note, because it cost real time. `iam:simulate-principal-policy`
  # does NOT reproduce any of this — with no context entries it reports these
  # ARNs as allowed, because it does not apply the missing-key rule that real
  # evaluation does. CloudTrail's `errorMessage` names the exact resource and
  # the exact policy, and was the only reliable witness.
  global_service_actions = [
    "bedrock:InvokeModel",
    "bedrock:InvokeModelWithResponseStream",
    "iam:*",
    "sts:*",
    "account:*",
    "organizations:*",
    "route53:*",
    "cloudfront:*",
    "support:*",
    "health:*",
    "budgets:*",
    "ce:*",
    "s3:ListAllMyBuckets",
    "s3:GetAccountPublicAccessBlock",
    "s3:PutAccountPublicAccessBlock",
  ]

  # Service families that can generate serious spend very quickly. None are
  # allowlisted, so these denies are redundant today — they exist so that a
  # future careless widening of the allowlist cannot quietly re-enable them.
  expensive_service_actions = [
    "ec2:RunInstances",
    "ec2:StartInstances",
    "ec2:RequestSpotInstances",
    "ec2:RequestSpotFleet",
    "ec2:CreateFleet",
    "ec2:CreateCapacityReservation",
    "ec2:PurchaseReservedInstancesOffering",
    "ec2:PurchaseCapacityBlock",
    "ec2:PurchaseHostReservation",
    "ec2:AllocateHosts",
    "savingsplans:*",
    "sagemaker:*",
    "emr:*",
    "elasticmapreduce:*",
    "redshift:*",
    "rds:*",
    "elasticache:*",
    "es:*",
    "opensearch:*",
    "eks:*",
    "ecs:*",
    "batch:*",
    "lightsail:*",
    "workspaces:*",
    "appstream:*",
    "braket:*",
    "quicksight:*",
    "glue:*",
    "kinesis:*",
    "kinesisanalytics:*",
    "mediaconvert:*",
    "medialive:*",
    "mediapackage:*",
    "datapipeline:*",
    "dms:*",
    "outposts:*",
    "snowball:*",
    "snowdevicemanagement:*",
    "aws-marketplace:Subscribe",
    "aws-marketplace:AcceptAgreementApprovalRequest",
    # CloudFront distribution create/update was removed from this list when the
    # application scope was agreed — it is now an allowlisted app service. Note
    # the consequence: CloudFront is global, so the region lock gives it no cost
    # containment, and data-transfer-out is genuinely unbounded. The $1 budget
    # and the $1 anomaly subscription are what bound it now.
    "cloudfront:CreateStreamingDistribution",
    "route53:CreateHostedZone",
    "route53domains:RegisterDomain",
    "route53domains:RenewDomain",
    "route53domains:TransferDomain",
  ]

  long_lived_credential_actions = [
    "iam:CreateUser",
    "iam:CreateAccessKey",
    "iam:CreateLoginProfile",
    "iam:UpdateLoginProfile",
    "iam:CreateServiceSpecificCredential",
    "iam:UploadSSHPublicKey",
    "iam:UploadSigningCertificate",
  ]

  # The AWS provider refreshes a bucket by reading every sub-resource, whether
  # or not this configuration sets it. All are read-only metadata calls — none
  # return object contents, so this does not widen data exposure.
  s3_bucket_read_actions = [
    "s3:GetBucketAcl",
    "s3:GetBucketCORS",
    "s3:GetBucketLocation",
    "s3:GetBucketLogging",
    "s3:GetBucketNotification",
    "s3:GetBucketObjectLockConfiguration",
    "s3:GetBucketOwnershipControls",
    "s3:GetBucketPolicy",
    "s3:GetBucketPolicyStatus",
    "s3:GetBucketPublicAccessBlock",
    "s3:GetBucketRequestPayment",
    "s3:GetBucketTagging",
    "s3:GetBucketVersioning",
    "s3:GetBucketWebsite",
    "s3:GetAccelerateConfiguration",
    "s3:GetAnalyticsConfiguration",
    "s3:GetEncryptionConfiguration",
    "s3:GetIntelligentTieringConfiguration",
    "s3:GetInventoryConfiguration",
    "s3:GetLifecycleConfiguration",
    "s3:GetMetricsConfiguration",
    "s3:GetReplicationConfiguration",
    "s3:ListBucket",
  ]

  # Shared Deny groups. The guardrail policy and the permissions boundary both
  # render from these.
  #
  # They were previously hand-copied, and the copies drifted: the boundary
  # silently omitted account control and half the destruction list, so a role
  # wearing it could close the account, hijack the console alias, silence every
  # spend alert, and bypass Object Lock. A boundary that permits more than the
  # guardrail is worse than none — it reads as a ceiling and is a hatch.
  state_audit_destruction_actions = [
    "s3:DeleteBucket",
    "s3:DeleteObjectVersion",
    "s3:PutBucketVersioning",
    "s3:PutBucketPolicy",
    "s3:DeleteBucketPolicy",
    "s3:PutEncryptionConfiguration",
    "s3:PutBucketPublicAccessBlock",
    "s3:PutLifecycleConfiguration",
    "s3:PutBucketObjectLockConfiguration",
    # Without these, Object Lock GOVERNANCE mode is decorative.
    "s3:BypassGovernanceRetention",
    "s3:PutObjectRetention",
    "s3:PutObjectLegalHold",
  ]

  audit_silencing_actions = [
    "cloudtrail:StopLogging",
    "cloudtrail:DeleteTrail",
    "cloudtrail:UpdateTrail",
    "cloudtrail:PutEventSelectors",
    "cloudtrail:DeleteEventDataStore",
    "cloudtrail:UpdateEventDataStore",
  ]

  key_destruction_actions = [
    "kms:ScheduleKeyDeletion",
    "kms:DisableKey",
    "kms:DisableKeyRotation",
    "kms:PutKeyPolicy",
    # CreateGrant is handled separately below — a blanket deny here blocked ACM
    # from issuing certificates, because AWS services legitimately create grants
    # on AWS-managed keys on your behalf. RetireGrant/RevokeGrant are not
    # ransomware primitives (revoking a grant is a denial of service at worst,
    # and key deletion, disabling and policy rewriting are all still denied).
  ]

  # Account-level control, plus the spend tripwires. budgets:* and ce:* are
  # exempt from the region lock, and silencing the alarm is the first move after
  # starting to burn money.
  account_control_actions = [
    "sso:*",
    "sso-directory:*",
    "identitystore:*",
    "organizations:*",
    "budgets:ModifyBudget",
    "budgets:UpdateBudget",
    "budgets:DeleteBudget",
    "budgets:DeleteBudgetAction",
    # Raising the brake's threshold to a number it never reaches, or pointing
    # it at a different policy, silences it as surely as deleting it.
    "budgets:CreateBudgetAction",
    "budgets:UpdateBudgetAction",
    "budgets:ExecuteBudgetAction",
    "budgets:DeleteNotification",
    "budgets:DeleteSubscriber",
    "budgets:UpdateSubscriber",
    "budgets:UpdateNotification",
    "ce:DeleteAnomalyMonitor",
    "ce:DeleteAnomalySubscription",
    "ce:UpdateAnomalyMonitor",
    "ce:UpdateAnomalySubscription",
    "ce:CreateAnomalySubscription",
    "sns:DeleteTopic",
    "sns:RemovePermission",
    "sns:SetTopicAttributes",
    # A FilterPolicy that drops everything leaves the subscription looking
    # healthy while delivering nothing.
    "sns:SetSubscriptionAttributes",
    "sns:Unsubscribe",
    "account:CloseAccount",
    "account:PutAlternateContact",
    "account:DeleteAlternateContact",
    "iam:DeleteAccountPasswordPolicy",
    "iam:UpdateAccountPasswordPolicy",
    "iam:CreateAccountAlias",
    "iam:DeleteAccountAlias",
    "s3:PutAccountPublicAccessBlock",
    "ec2:DisableEbsEncryptionByDefault",
    "access-analyzer:DeleteAnalyzer",
  ]

  # Services an application role may EVER touch, whatever policies get attached
  # to it. This is the whole point of the boundary: it is not a description of
  # what a role does, it is a ceiling on what any role created by CI could do
  # even if its inline policy said Action "*".
  #
  # Chosen to cover a small serverless app on free-tier-shaped services. logs is
  # not optional — Lambda cannot write anything without it. Adding to this list
  # widens every application role at once, so it deserves the same scrutiny as
  # widening the apply role itself.
  app_service_actions = [
    "lambda:*",
    "s3:*",
    "sqs:*",
    "sns:*",
    "logs:*",
    "cloudfront:*",
    "dynamodb:*",
    # API Gateway's IAM actions are HTTP verbs (apigateway:GET, POST, PATCH,
    # PUT, DELETE) rather than service verbs, so no Get*/List* prefix reaches
    # them — the same trap as cloudfront:DescribeFunction and dynamodb:Scan.
    "apigateway:*",
    # Only the non-invoking, non-metered Bedrock calls live here. The actual
    # inference actions are granted separately and scoped to specific model
    # ARNs — see local.bedrock_invoke_actions.
    "bedrock:ListFoundationModels",
    "bedrock:GetFoundationModel",
    "xray:PutTraceSegments",
    "xray:PutTelemetryRecords",
  ]

  # Inference is metered per token, and there is no IAM condition key for token
  # count — so the only lever IAM offers is WHICH model. Opus and Fable cost
  # several times Sonnet per token, so restricting the allowed models is a real
  # cost bound rather than a hope. Add a model here deliberately, knowing the
  # price.
  #
  # Under the `bedrock` prefix: the native Messages API is served on the
  # `bedrock-runtime` endpoint, which authorizes as `bedrock` exactly as Converse
  # did. The service prefix follows the endpoint, not the request shape.
  #
  # Converse and ConverseStream are dropped because nothing calls them now.
  bedrock_invoke_actions = [
    "bedrock:InvokeModel",
    "bedrock:InvokeModelWithResponseStream",
  ]

  # Both the raw foundation-model ARN and the inference-profile form, because
  # this model is addressed through a profile rather than directly — in-region
  # inference is unavailable for it everywhere. Both forms are required:
  # invoking through a profile needs permission on the profile ARN AND on the
  # underlying foundation-model ARN in every region the profile may route to,
  # hence the wildcard region.
  bedrock_allowed_model_arns = flatten([
    for pattern in var.bedrock_allowed_models : [
      "arn:${local.partition}:bedrock:*::foundation-model/${pattern}",
      "arn:${local.partition}:bedrock:*:${local.account_id}:inference-profile/*${pattern}",
    ]
  ])

  # Read-only counterpart, for the plan role: `tofu plan` must refresh every
  # application resource, and an enumerated allowlist means each new service
  # otherwise fails the plan until its reads are added. Adding these up front
  # avoids that round trip.
  #
  # Deliberately NOT `s3:Get*` — that includes GetObject, and confining the plan
  # role's object reads to the state bucket is what stops a compromised plan job
  # (reachable from any PR) exfiltrating application data. Bucket *metadata* is
  # granted separately below.
  #
  # Likewise no dynamodb:GetItem/Scan or sqs:ReceiveMessage: Describe/List
  # return table and queue configuration, never their contents.
  app_service_read_actions = [
    "lambda:Get*",
    "lambda:List*",
    "sqs:Get*",
    "sqs:List*",
    "sns:Get*",
    "sns:List*",
    "logs:Describe*",
    "logs:List*",
    "logs:GetLogDelivery",
    "cloudfront:Get*",
    "cloudfront:List*",
    "apigateway:GET",
    # CloudFront Functions use DescribeFunction, which matches neither the Get*
    # nor the List* prefix — a reminder that verb-prefix wildcards are a
    # heuristic, not a guarantee of coverage.
    "cloudfront:DescribeFunction",
    "acm:Describe*",
    "acm:List*",
    "acm:GetCertificate",
    "dynamodb:Describe*",
    "dynamodb:List*",
  ]

  # iam:PassRole is how a role gets handed to a service. Unconstrained it is a
  # privilege-escalation primitive — pass a powerful role to a service you
  # control and inherit it. Constrained to the services below, it is just
  # ordinary wiring.
  app_pass_role_services = [
    "lambda.amazonaws.com",
    "edgelambda.amazonaws.com",
  ]

  # Taking over a pre-existing unbounded role is how a boundary-wearing
  # principal escapes: rewrite that role's trust policy to trust a service it
  # controls (the apply role has no sts:AssumeRole, but it can pass a role to
  # Lambda), and the boundary no longer applies. DenyRoleWorkWithoutBoundary
  # only covers roles being created or having policies attached.
  #
  # Denied outside `${project}-*` by DenyRoleTakeoverOutsideApplicationRoles in
  # the app guardrails. This list existed for a while without being attached
  # to any statement; that was the gap.
  role_takeover_actions = [
    "iam:UpdateAssumeRolePolicy",
    "iam:AttachRolePolicy",
    "iam:PutRolePolicy",
    "iam:DetachRolePolicy",
    "iam:DeleteRolePolicy",
  ]

  iam_mutating_actions = [
    "iam:Create*",
    "iam:Delete*",
    "iam:Update*",
    "iam:Put*",
    "iam:Attach*",
    "iam:Detach*",
    "iam:Add*",
    "iam:Remove*",
    "iam:Set*",
    "iam:Tag*",
    "iam:Untag*",
  ]
}

# ---------------------------------------------------------------------------
# Trust policies
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "plan_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github_actions.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    # Note this subject is identical for a pull request opened from a fork —
    # GitHub does not distinguish them here. That is precisely why this role is
    # read-only and cannot read application data.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["${local.github_sub_prefix}:pull_request"]
    }
  }
}

data "aws_iam_policy_document" "apply_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github_actions.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["${local.github_sub_prefix}:environment:${var.apply_environment}"]
    }
  }
}

# ---------------------------------------------------------------------------
# Shared guardrails — attached to BOTH roles.
#
# These are pure Deny. An explicit Deny always beats any Allow, so nothing added
# to either role's allowlist later can override what is refused here.
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "ci_guardrails" {
  statement {
    sid         = "DenyAllOutsideAllowedRegions"
    effect      = "Deny"
    not_actions = local.global_service_actions
    resources   = ["*"]

    condition {
      test     = "StringNotEquals"
      variable = "aws:RequestedRegion"
      values   = var.allowed_regions
    }
  }

  statement {
    sid       = "DenyExpensiveServices"
    effect    = "Deny"
    actions   = local.expensive_service_actions
    resources = ["*"]
  }

  statement {
    sid       = "DenyLongLivedCredentials"
    effect    = "Deny"
    actions   = local.long_lived_credential_actions
    resources = ["*"]
  }

  statement {
    sid       = "DenyTamperingWithCIControlPlane"
    effect    = "Deny"
    actions   = local.iam_mutating_actions
    resources = local.ci_control_plane_arns
  }

  # Belt and braces. The apply role is not granted any of these in the first
  # place; this makes re-granting them impossible without also editing the
  # guardrail policy, which requires human-applied bootstrap access.
  statement {
    sid    = "DenyRoleAndPolicyCreation"
    effect = "Deny"
    actions = [
      # Role creation is NO LONGER denied outright — the application needs
      # execution roles. It is instead permitted only with the permissions
      # boundary attached, by DenyRoleWorkWithoutBoundary below. Removing a
      # boundary is still never allowed.
      "iam:DeleteRolePermissionsBoundary",
      "iam:PutUserPolicy",
      "iam:AttachUserPolicy",
      "iam:PutGroupPolicy",
      "iam:AttachGroupPolicy",
      "iam:CreateGroup",
      "iam:AddUserToGroup",
      "iam:CreateInstanceProfile",
      "iam:AddRoleToInstanceProfile",
    ]
    resources = ["*"]
  }


  # State is the map of the account and its version history is the record of
  # every change. Neither may be destroyed or re-encrypted under a key CI holds.
  # Covers the CloudTrail bucket too — the sid promised audit protection but the
  # resource list previously named only the state bucket, leaving log
  # destruction blocked merely by absence from the allowlist. One careless
  # future PR adding s3:Delete* would have silently re-opened it.
  statement {
    sid     = "DenyStateAndAuditDestruction"
    effect  = "Deny"
    actions = local.state_audit_destruction_actions
    resources = [
      local.state_bucket_arn,
      "${local.state_bucket_arn}/*",
      local.trail_bucket_arn,
      "${local.trail_bucket_arn}/*",
    ]
  }

  # DeleteObject is granted on the state bucket for the .tflock key, so it can
  # only be denied on the trail bucket. Previously the audit log was protected
  # from DeleteObjectVersion but not from a plain delete marker.
  # The control that makes iam:CreateRole safe to grant.
  #
  # Every role CI creates must carry the permissions boundary, which caps it at
  # local.app_service_actions no matter what policy is attached. On CreateRole
  # the condition key holds the boundary being set; if none is set the key is
  # absent, and an absent key makes StringNotEquals TRUE — so the deny fires.
  # No boundary, no role.
  statement {
    sid    = "DenyRoleWorkWithoutBoundary"
    effect = "Deny"
    actions = [
      "iam:CreateRole",
      "iam:PutRolePolicy",
      "iam:AttachRolePolicy",
      "iam:PutRolePermissionsBoundary",
      # Stripping a boundary-less role's policies is not an escalation, but it
      # is tampering with something CI did not create, and the key is
      # available for these two as well.
      "iam:DetachRolePolicy",
      "iam:DeleteRolePolicy",
    ]
    resources = ["${local.iam_root}:role/*"]

    condition {
      test     = "StringNotEquals"
      variable = "iam:PermissionsBoundary"
      values   = [local.boundary_arn]
    }
  }

  # PassRole unconstrained is an escalation primitive: hand a powerful role to a
  # service you control and inherit it. Constrained to the app services it is
  # ordinary wiring. A missing iam:PassedToService key fails closed here too.
  #
  # This confines WHERE a role may go. WHICH role may be passed is confined by
  # name in the app guardrails (DenyPassRoleOutsideExecutionRoles); without
  # that half, a re-trusted unbounded role passed to Lambda runs with no
  # boundary and no guardrail at all.
  statement {
    sid       = "DenyPassRoleExceptToAppServices"
    effect    = "Deny"
    actions   = ["iam:PassRole"]
    resources = ["*"]

    condition {
      test     = "StringNotEquals"
      variable = "iam:PassedToService"
      values   = local.app_pass_role_services
    }
  }

  statement {
    sid       = "DenyDeletingAuditLogs"
    effect    = "Deny"
    actions   = ["s3:DeleteObject"]
    resources = ["${local.trail_bucket_arn}/*"]
  }

  # Defence in depth behind the key-scoped grant above: even if the apply
  # allowlist is widened later, bootstrap's state stays unwritable by CI.
  statement {
    sid    = "DenyWritingBootstrapState"
    effect = "Deny"
    actions = [
      "s3:PutObject",
      "s3:DeleteObject",
    ]
    resources = ["${local.state_bucket_arn}/bootstrap/*"]
  }

  statement {
    sid       = "DenySilencingTheAuditTrail"
    effect    = "Deny"
    actions   = local.audit_silencing_actions
    resources = ["*"]
  }

  # Ransomware defence: a key that cannot be deleted or disabled cannot be used
  # to hold data hostage, and a policy that cannot be rewritten cannot be
  # narrowed to an attacker-held principal.
  statement {
    sid       = "DenyKeyDestruction"
    effect    = "Deny"
    actions   = local.key_destruction_actions
    resources = ["*"]
  }

  # Grants are how a principal hands key use to something else, so an
  # unconstrained CreateGrant is a way to widen access to a key. But AWS
  # services create grants on AWS-managed keys as normal operation — ACM does it
  # to store a certificate's private key.
  #
  # kms:GrantIsForAWSResource is set only when a service makes the call.
  # BoolIfExists is load-bearing: on a direct user call the key is ABSENT, and
  # IfExists makes the condition true, so the deny fires. A plain Bool would
  # evaluate false on the absent key and let exactly the case we care about
  # through.
  statement {
    sid       = "DenyUserInitiatedKeyGrants"
    effect    = "Deny"
    actions   = ["kms:CreateGrant"]
    resources = ["*"]

    condition {
      test     = "BoolIfExists"
      variable = "kms:GrantIsForAWSResource"
      values   = ["false"]
    }
  }

  statement {
    sid       = "DenyAccountAndIdentityCenterControl"
    effect    = "Deny"
    actions   = local.account_control_actions
    resources = ["*"]
  }
}

resource "aws_iam_policy" "ci_guardrails" {
  name        = local.guardrail_name
  description = "Deny-only guardrails attached to both CI roles. Explicit Deny beats any Allow, so these bound the blast radius of a compromised pipeline."
  policy      = data.aws_iam_policy_document.ci_guardrails.json
}

# ---------------------------------------------------------------------------
# Application guardrails — the second deny-only policy, attached to BOTH roles.
#
# A second policy rather than more statements in the first, because IAM caps a
# managed policy at 6144 characters and ci_guardrails sits within a few hundred
# of it. Splitting on subject keeps each one readable: the policy above is
# about the account, this one is about the roles CI manages and the data the
# application keeps. Both ARNs are in ci_control_plane_arns, so neither can be
# edited or detached by the roles they bind.
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "ci_app_guardrails" {
  # ManageApplicationRoles is already scoped to `${project}-*` by resource,
  # which is what actually keeps Identity Center's roles and the budgets
  # executor out of reach. This restates the same boundary as a Deny, so the
  # protection survives a later widening of that Allow — which is the whole
  # reason the guardrail policies exist.
  statement {
    sid           = "DenyRoleTakeoverOutsideApplicationRoles"
    effect        = "Deny"
    actions       = concat(local.role_takeover_actions, ["iam:DeleteRole", "iam:UpdateRole", "iam:PutRolePermissionsBoundary"])
    not_resources = [local.app_role_arn_pattern]
  }

  # The other half of DenyPassRoleExceptToAppServices. The CI roles and the
  # budgets executor are `${project}-*` too, so the pattern is deliberately
  # narrower than the one above: only an execution role may be handed to a
  # service. Every role infra/ creates for a function must be named
  # `${project}-<name>-execution`, or CreateFunction fails on PassRole.
  statement {
    sid           = "DenyPassRoleOutsideExecutionRoles"
    effect        = "Deny"
    actions       = ["iam:PassRole"]
    not_resources = [local.execution_role_arn_pattern]
  }

  # The reading history cannot be reconstructed, and the permissions boundary
  # already denies these to any role CI creates. The apply role itself holds
  # dynamodb:* and was not denied them — so a compromised pipeline could
  # switch off point-in-time recovery and drop the table. UpdateContinuousBackups
  # is the load-bearing one: rows can always be deleted through the data plane,
  # and PITR is the recovery for that.
  #
  # Consequence worth knowing: CI cannot recreate the application table, and
  # cannot enable PITR on a new table — both call UpdateContinuousBackups.
  # That is intended. Replacing the table is a human decision.
  statement {
    sid    = "DenyApplicationDataDestruction"
    effect = "Deny"
    actions = [
      "dynamodb:DeleteTable",
      "dynamodb:DeleteBackup",
      "dynamodb:UpdateContinuousBackups",
      "dynamodb:DeleteTableReplica",
    ]
    resources = ["*"]
  }

  # Uploaded PDFs are versioned, and the noncurrent versions are what make a
  # bad delete recoverable for thirty days. DeleteObjectVersion and suspending
  # versioning are the two ways past that. Lifecycle changes are not denied:
  # infra/ manages that configuration through CI, and a rule that expires
  # objects is a slow delete rather than an instant one.
  statement {
    sid       = "DenyDocumentDestruction"
    effect    = "Deny"
    actions   = ["s3:DeleteBucket", "s3:DeleteObjectVersion", "s3:PutBucketVersioning"]
    resources = [local.docs_bucket_arn, "${local.docs_bucket_arn}/*"]
  }

  # CI only reads the Cloudflare tokens. If CI could write them, a compromised
  # pipeline could put in its own token, or move the edit token to the path
  # that the plan role reads. This is here, not in ci_guardrails, because that
  # policy is at the 6144-character limit.
  statement {
    sid    = "DenyWritingCloudflareTokens"
    effect = "Deny"
    actions = [
      "ssm:PutParameter",
      "ssm:DeleteParameter",
      "ssm:DeleteParameters",
      "ssm:LabelParameterVersion",
      "ssm:UnlabelParameterVersion",
      "ssm:AddTagsToResource",
      "ssm:RemoveTagsFromResource",
    ]
    resources = ["${local.cloudflare_parameter_prefix}/*"]
  }
}

resource "aws_iam_policy" "ci_app_guardrails" {
  name        = local.app_guardrail_name
  description = "Deny-only guardrails for the roles CI manages and the data the application keeps. Attached to both CI roles alongside the account guardrails."
  policy      = data.aws_iam_policy_document.ci_app_guardrails.json
}

# ---------------------------------------------------------------------------
# Plan role — enumerated read-only.
#
# Deliberately NOT ReadOnlyAccess. That managed policy grants s3:GetObject on
# every bucket in the account, so a compromised plan job could exfiltrate all
# application data. Here object reads are confined to the state bucket.
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "plan_permissions" {
  statement {
    sid       = "ReadState"
    effect    = "Allow"
    actions   = ["s3:GetObject", "s3:GetObjectVersion"]
    resources = ["${local.state_bucket_arn}/*"]
  }

  statement {
    sid       = "ListStateBucket"
    effect    = "Allow"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
    resources = [local.state_bucket_arn]
  }

  # Describe-level reads needed to refresh the resources this repo manages.
  # None of these return object contents or secret material.
  # Bucket metadata for the two buckets this repo manages. Scoped to those
  # buckets rather than "*", so a compromised plan job cannot enumerate the
  # configuration of buckets the application may hold later.
  statement {
    sid       = "ReadManagedBucketMetadata"
    effect    = "Allow"
    actions   = local.s3_bucket_read_actions
    resources = [local.state_bucket_arn, local.trail_bucket_arn]
  }

  # IAM reads scoped to the four objects this repo manages. Previously these
  # were Resource "*", so a compromised plan job could enumerate every policy
  # in the account — well beyond "reads needed to refresh what this repo owns".
  statement {
    sid    = "ReadManagedIAMObjects"
    effect = "Allow"
    actions = [
      "iam:GetRole",
      "iam:GetRolePolicy",
      "iam:ListRolePolicies",
      "iam:ListAttachedRolePolicies",
      "iam:ListRoleTags",
      "iam:GetPolicy",
      "iam:GetPolicyVersion",
      "iam:ListPolicyVersions",
    ]
    # Widened from the four managed objects to all roles and policies, because
    # CI now creates application execution roles and `tofu plan` must refresh
    # them. Still read-only, and still excludes users and groups (there are
    # none, and creating them is denied).
    resources = [
      "${local.iam_root}:role/*",
      "${local.iam_root}:policy/*",
    ]
  }

  # Config parameters only. Granting /secret/* here would hand the JWT signing
  # key to anyone who can open a pull request.
  statement {
    sid    = "ReadApplicationConfigParameters"
    effect = "Allow"
    actions = [
      "ssm:GetParameter",
      "ssm:GetParameters",
      "ssm:GetParametersByPath",
      "ssm:DescribeParameters",
      "ssm:ListTagsForResource",
    ]
    resources = ["arn:${local.partition}:ssm:*:${local.account_id}:parameter/${var.project}/config/*"]
  }

  statement {
    sid       = "ReadApplicationResources"
    effect    = "Allow"
    actions   = local.app_service_read_actions
    resources = ["*"]
  }

  # The homelab zone (bootstrap/homelab.tf), for `tofu plan` to refresh it
  # and its records. Scoped to that one zone; its records are public DNS.
  statement {
    sid    = "ReadHomelabZone"
    effect = "Allow"
    actions = [
      "route53:GetHostedZone",
      "route53:ListResourceRecordSets",
      "route53:ListTagsForResource",
    ]
    resources = [aws_route53_zone.homelab.arn]
  }

  # The homelab issuer's IAM OIDC provider. GetOpenIDConnectProvider is
  # granted below; the provider also reads its tags.
  statement {
    sid     = "ReadHomelabOIDCProviderTags"
    effect  = "Allow"
    actions = ["iam:ListOpenIDConnectProviderTags"]
    # A string, not the resource: IAM creates the provider only once the
    # issuer is served, which is after this policy.
    resources = ["${local.iam_root}:oidc-provider/oidc.home.marcusdunn.ca"]
  }

  # Bucket-level metadata for application buckets. Object CONTENT is not
  # included — s3:GetObject stays confined to the state bucket above.
  statement {
    sid       = "ReadApplicationBucketMetadata"
    effect    = "Allow"
    actions   = local.s3_bucket_read_actions
    resources = ["*"]
  }

  statement {
    sid    = "DescribeManagedResources"
    effect = "Allow"
    actions = [
      "sts:GetCallerIdentity",
      "iam:GetOpenIDConnectProvider",
      "iam:ListOpenIDConnectProviders",
      "iam:ListAccountAliases",
      "iam:GetAccountPasswordPolicy",
      # For the health job's root-account assertions (MFA present, no root
      # access keys, no IAM users). Returns counts only, no credential material.
      "iam:GetAccountSummary",
      # Per-bucket metadata is granted separately, scoped to the two managed
      # buckets. These two are account-level and have no bucket to scope to.
      "s3:GetAccountPublicAccessBlock",
      "s3:ListAllMyBuckets",
      "cloudtrail:DescribeTrails",
      "cloudtrail:GetTrail",
      "cloudtrail:GetTrailStatus",
      "cloudtrail:GetEventSelectors",
      "cloudtrail:GetInsightSelectors",
      "cloudtrail:ListTags",
      "access-analyzer:GetAnalyzer",
      "access-analyzer:ListAnalyzers",
      "access-analyzer:ListTagsForResource",
      "ec2:GetEbsEncryptionByDefault",
      "ec2:GetEbsDefaultKmsKeyId",
      "account:GetAlternateContact",
      # Cost tripwires managed in bootstrap/. Read-only: these return budget
      # thresholds and monitor configuration, not spend data or contents.
      "budgets:ViewBudget",
      "budgets:DescribeBudget",
      "budgets:DescribeBudgetAction",
      "budgets:ListTagsForResource",
      "ce:GetAnomalyMonitors",
      "ce:GetAnomalySubscriptions",
      "ce:ListTagsForResource",
      "sns:GetTopicAttributes",
      "sns:ListTagsForResource",
      "sns:GetSubscriptionAttributes",
      "sns:ListSubscriptionsByTopic",
      "kms:DescribeKey",
      "kms:GetKeyRotationStatus",
      "kms:GetKeyPolicy",
      "kms:ListAliases",
      "kms:ListResourceTags",
      "tag:GetResources",
    ]
    resources = ["*"]
  }

  # The Cloudflare token that can only READ DNS. Any pull request from this
  # repository gets this role, so this token must never be able to edit.
  statement {
    sid       = "ReadCloudflareDnsReadToken"
    effect    = "Allow"
    actions   = ["ssm:GetParameter"]
    resources = [local.cloudflare_dns_read_arn]
  }

  # SSM encrypts each SecureString with its parameter ARN as the encryption
  # context. This condition lets the role decrypt that one parameter only.
  statement {
    sid       = "DecryptCloudflareDnsReadToken"
    effect    = "Allow"
    actions   = ["kms:Decrypt"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ssm.${var.aws_region}.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:EncryptionContext:PARAMETER_ARN"
      values   = [local.cloudflare_dns_read_arn]
    }
  }

  # Not granted above, so this deny changes nothing today. It stops a later
  # change from giving pull requests the token that can edit DNS.
  # GetParametersByPath is checked against the path, not against each
  # parameter below it, so the parent paths are named too.
  statement {
    sid    = "DenyCloudflareDnsEditToken"
    effect = "Deny"
    actions = [
      "ssm:GetParameter",
      "ssm:GetParameters",
      "ssm:GetParametersByPath",
      "ssm:GetParameterHistory",
    ]
    resources = [
      local.cloudflare_dns_edit_arn,
      local.cloudflare_parameter_prefix,
      trimsuffix(local.cloudflare_parameter_prefix, "/cloudflare"),
    ]
  }
}

resource "aws_iam_role" "plan" {
  name                 = local.plan_role_name
  description          = "Enumerated read-only role assumed by pull_request jobs to run `tofu plan`."
  assume_role_policy   = data.aws_iam_policy_document.plan_assume_role.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy" "plan_permissions" {
  name   = "permissions"
  role   = aws_iam_role.plan.id
  policy = data.aws_iam_policy_document.plan_permissions.json
}

resource "aws_iam_role_policy_attachment" "plan_guardrails" {
  role       = aws_iam_role.plan.name
  policy_arn = aws_iam_policy.ci_guardrails.arn
}

resource "aws_iam_role_policy_attachment" "plan_app_guardrails" {
  role       = aws_iam_role.plan.name
  policy_arn = aws_iam_policy.ci_app_guardrails.arn
}

# ---------------------------------------------------------------------------
# Apply role — enumerated write access, deliberately narrow.
#
# The account's security floor (CloudTrail, public access block, password
# policy, EBS encryption default, alternate contacts) lives in this bootstrap
# module and is applied by a human. CI is not granted permission to change any
# of it, so a compromised pipeline cannot weaken the account's defences or hide
# what it did. CI owns operational and, in future, application resources.
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "apply_permissions" {
  # State backend, scoped to the EXACT keys infra/ uses.
  #
  # This was `${state_bucket_arn}/*`, which included bootstrap/terraform.tfstate
  # and was a critical hole. bootstrap/ is applied by a human holding
  # AdministratorAccess, and OpenTofu gathers provider requirements from STATE,
  # not only from configuration. A compromised CI job could therefore write a
  # reference to an attacker-published provider into bootstrap's state; the next
  # `scripts/bootstrap.sh` run would download and execute that provider binary
  # during `init`/`plan` — remote code execution on the operator's workstation,
  # inside a live admin session, before the apply prompt is ever shown. The
  # committed .terraform.lock.hcl does not prevent this; init simply adds the
  # state-referenced provider to it.
  #
  # Enumerating the two keys also removes CI's ability to use the state bucket
  # as an unbounded blob store, which was a denial-of-wallet path through an
  # otherwise-allowed action.
  statement {
    sid    = "ReadWriteInfraState"
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:GetObjectVersion",
      "s3:PutObject",
    ]
    resources = [
      "${local.state_bucket_arn}/infra/terraform.tfstate",
      "${local.state_bucket_arn}/infra/terraform.tfstate.tflock",
    ]
  }

  # DeleteObject is needed ONLY to release the state lock. Granting it on the
  # state object too let CI put a delete marker over live infra state — a free
  # disruption primitive with no operational purpose. Recoverable, since prior
  # versions are Object-Lock retained, but pointless to allow.
  statement {
    sid       = "ReleaseStateLock"
    effect    = "Allow"
    actions   = ["s3:DeleteObject"]
    resources = ["${local.state_bucket_arn}/infra/terraform.tfstate.tflock"]
  }

  statement {
    sid       = "ListStateBucket"
    effect    = "Allow"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation", "s3:GetBucketVersioning"]
    resources = [local.state_bucket_arn]
  }

  statement {
    sid     = "Identity"
    effect  = "Allow"
    actions = ["sts:GetCallerIdentity", "tag:GetResources"]

    resources = ["*"]
  }

  # Everything CI currently manages in infra/. Expand this list, in a pull
  # request, when the application needs more.
  statement {
    sid    = "ManageOperationalResources"
    effect = "Allow"
    actions = [
      "access-analyzer:GetAnalyzer",
      "access-analyzer:ListAnalyzers",
      "access-analyzer:ListTagsForResource",
      "access-analyzer:CreateAnalyzer",
      "access-analyzer:TagResource",
      "access-analyzer:UntagResource",
      # Read-only. The alias itself is owned by bootstrap — see
      # DenyAccountAliasHijack for why CI must not be able to release it.
      "iam:ListAccountAliases",
    ]
    resources = ["*"]
  }

  # Inference, confined to the approved model families.
  statement {
    sid       = "InvokeApprovedBedrockModels"
    effect    = "Allow"
    actions   = local.bedrock_invoke_actions
    resources = local.bedrock_allowed_model_arns
  }

  # ACM stores certificate private keys under the AWS-managed aws/acm key and
  # needs a grant to do so. Conditioned so this only ever covers grants a
  # service makes on our behalf, never a hand-rolled one.
  statement {
    sid       = "AllowServiceInitiatedKeyGrants"
    effect    = "Allow"
    actions   = ["kms:CreateGrant"]
    resources = ["*"]

    condition {
      test     = "Bool"
      variable = "kms:GrantIsForAWSResource"
      values   = ["true"]
    }
  }

  statement {
    sid       = "ReadKeyMetadata"
    effect    = "Allow"
    actions   = ["kms:DescribeKey", "kms:ListGrants", "kms:ListAliases", "kms:RetireGrant"]
    resources = ["*"]
  }

  # Certificates for the CloudFront distribution. Must be issued in us-east-1 —
  # CloudFront accepts certificates from nowhere else — which the region lock
  # already permits.
  statement {
    sid    = "ManageCertificates"
    effect = "Allow"
    actions = [
      "acm:RequestCertificate",
      "acm:DeleteCertificate",
      "acm:DescribeCertificate",
      "acm:ListCertificates",
      "acm:ListTagsForCertificate",
      "acm:AddTagsToCertificate",
      "acm:RemoveTagsFromCertificate",
      "acm:GetCertificate",
    ]
    resources = ["*"]
  }

  # Non-secret application configuration only. SECRETS ARE NOT MANAGED HERE —
  # see the namespace split documented in the boundary below.
  statement {
    sid    = "ManageApplicationConfigParameters"
    effect = "Allow"
    actions = [
      "ssm:PutParameter",
      "ssm:GetParameter",
      "ssm:GetParameters",
      "ssm:GetParametersByPath",
      "ssm:DeleteParameter",
      "ssm:DescribeParameters",
      "ssm:AddTagsToResource",
      "ssm:RemoveTagsFromResource",
      "ssm:ListTagsForResource",
    ]
    resources = ["arn:${local.partition}:ssm:*:${local.account_id}:parameter/${var.project}/config/*"]
  }

  # Application infrastructure. Same list the boundary caps created roles at, so
  # CI cannot build something it could not also grant a role access to.
  statement {
    sid       = "ManageApplicationServices"
    effect    = "Allow"
    actions   = local.app_service_actions
    resources = ["*"]
  }

  # Execution roles for the application. Safe to grant only because
  # DenyRoleWorkWithoutBoundary forces every one of them to carry the boundary,
  # DenyPassRoleExceptToAppServices confines where they can be handed, and the
  # resources below confine WHICH roles this reaches.
  #
  # Not "*". With "*", iam:UpdateAssumeRolePolicy reached every boundary-less
  # role in the account — the budgets executor, Identity Center's roles — and
  # re-trusting one to lambda.amazonaws.com then passing it to a function is a
  # complete escape from both the boundary and the guardrails. The app
  # guardrails deny the same by name; this is the Allow being honest.
  #
  # iam:CreateServiceLinkedRole is deliberately absent. Its resource is
  # role/aws-service-role/..., which no prefix here matches, and the
  # conditioned statement below grants it for the one service that needs it.
  statement {
    sid    = "ManageApplicationRoles"
    effect = "Allow"
    actions = [
      "iam:CreateRole",
      "iam:DeleteRole",
      "iam:GetRole",
      "iam:UpdateRole",
      "iam:UpdateAssumeRolePolicy",
      "iam:PassRole",
      "iam:PutRolePolicy",
      "iam:DeleteRolePolicy",
      "iam:GetRolePolicy",
      "iam:ListRolePolicies",
      "iam:AttachRolePolicy",
      "iam:DetachRolePolicy",
      "iam:ListAttachedRolePolicies",
      "iam:PutRolePermissionsBoundary",
      "iam:TagRole",
      "iam:UntagRole",
      "iam:ListRoleTags",
      "iam:CreatePolicy",
      "iam:DeletePolicy",
      "iam:CreatePolicyVersion",
      "iam:DeletePolicyVersion",
      "iam:GetPolicy",
      "iam:GetPolicyVersion",
      "iam:ListPolicyVersions",
      "iam:ListEntitiesForPolicy",
      "iam:TagPolicy",
      "iam:UntagPolicy",
    ]
    resources = [
      local.app_role_arn_pattern,
      local.app_policy_arn_pattern,
    ]
  }

  # Access Analyzer provisions its own service-linked role on first use. This is
  # narrowly conditioned so it cannot be used to create a service-linked role
  # for any other service.
  statement {
    sid       = "AccessAnalyzerServiceLinkedRole"
    effect    = "Allow"
    actions   = ["iam:CreateServiceLinkedRole"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "iam:AWSServiceName"
      values   = ["access-analyzer.amazonaws.com"]
    }
  }

  # The Cloudflare token that can edit DNS. Only the `production` environment
  # can assume this role, so only the main branch gets this token.
  statement {
    sid       = "ReadCloudflareDnsEditToken"
    effect    = "Allow"
    actions   = ["ssm:GetParameter"]
    resources = [local.cloudflare_dns_edit_arn]
  }

  statement {
    sid       = "DecryptCloudflareDnsEditToken"
    effect    = "Allow"
    actions   = ["kms:Decrypt"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ssm.${var.aws_region}.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:EncryptionContext:PARAMETER_ARN"
      values   = [local.cloudflare_dns_edit_arn]
    }
  }
}

resource "aws_iam_role" "apply" {
  name                 = local.apply_role_name
  description          = "Enumerated write role assumed by main-branch apply jobs via the protected `${var.apply_environment}` environment."
  assume_role_policy   = data.aws_iam_policy_document.apply_assume_role.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy" "apply_permissions" {
  name   = "permissions"
  role   = aws_iam_role.apply.id
  policy = data.aws_iam_policy_document.apply_permissions.json
}

resource "aws_iam_role_policy_attachment" "apply_guardrails" {
  role       = aws_iam_role.apply.name
  policy_arn = aws_iam_policy.ci_guardrails.arn
}

resource "aws_iam_role_policy_attachment" "apply_app_guardrails" {
  role       = aws_iam_role.apply.name
  policy_arn = aws_iam_policy.ci_app_guardrails.arn
}

# ---------------------------------------------------------------------------
# Permissions boundary.
#
# In use: the apply role creates the two Lambda execution roles in infra/, and
# DenyRoleWorkWithoutBoundary refuses to create or attach a policy to any role
# that does not carry this. It is the ceiling on what a CI-created role can do
# whatever its inline policy says, which is what makes iam:CreateRole safe to
# grant at all.
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "ci_permissions_boundary" {
  # IAM caps a managed policy at 6144 bytes and this hit it. What follows is
  # deliberately trimmed, on a specific argument:
  #
  # The Allow below is a narrow app-service allowlist, so a deny for anything
  # OUTSIDE that list is unreachable and pure weight — ec2, rds, sagemaker, all
  # of iam:*, cloudtrail, and kms beyond SSM-decrypt are already denied by
  # simply not being allowed. Only denies that constrain actions INSIDE the
  # allowed services do real work, and those are kept.
  #
  # THE COUPLING THIS CREATES: if app_service_actions is ever widened, the
  # dropped denies stop being unreachable. Widening that list means revisiting
  # this policy in the same change. The guardrail attached to the CI roles keeps
  # the full set — it is the one that has to hold against a broad allow.

  statement {
    sid       = "AllowOnlyApplicationServices"
    effect    = "Allow"
    actions   = local.app_service_actions
    resources = ["*"]
  }

  statement {
    sid       = "InvokeApprovedBedrockModels"
    effect    = "Allow"
    actions   = local.bedrock_invoke_actions
    resources = local.bedrock_allowed_model_arns
  }

  # /secret/* included: the application genuinely needs its signing key. Scoped
  # to this project's prefix, so no other parameter is reachable.
  statement {
    sid       = "ReadApplicationParameters"
    effect    = "Allow"
    actions   = ["ssm:GetParameter", "ssm:GetParameters", "ssm:GetParametersByPath"]
    resources = ["arn:${local.partition}:ssm:*:${local.account_id}:parameter/${var.project}/*"]
  }

  # SecureString reads need Decrypt on the key behind the parameter. ViaService
  # confines it to SSM, so it cannot decrypt anything else.
  statement {
    sid       = "DecryptParametersViaSSM"
    effect    = "Allow"
    actions   = ["kms:Decrypt"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ssm.${var.aws_region}.amazonaws.com"]
    }
  }

  statement {
    sid         = "DenyAllOutsideAllowedRegions"
    effect      = "Deny"
    not_actions = local.global_service_actions
    resources   = ["*"]

    condition {
      test     = "StringNotEquals"
      variable = "aws:RequestedRegion"
      values   = var.allowed_regions
    }
  }

  # s3:* is allowed, so these are reachable and matter: state and the audit log
  # must not be destroyable by an application role.
  statement {
    sid       = "DenyStateAndAuditDestruction"
    effect    = "Deny"
    actions   = local.state_audit_destruction_actions
    resources = [local.state_bucket_arn, "${local.state_bucket_arn}/*", local.trail_bucket_arn, "${local.trail_bucket_arn}/*"]
  }

  # Reachable tampering within the allowed services: silencing the cost alerts
  # (sns is allowed), reopening public access (s3 is allowed), and destroying
  # the application table or its backups (dynamodb is allowed).
  statement {
    sid    = "DenyProtectedResourceDestruction"
    effect = "Deny"
    actions = [
      "sns:DeleteTopic",
      "sns:SetTopicAttributes",
      "sns:SetSubscriptionAttributes",
      "sns:Unsubscribe",
      "sns:RemovePermission",
      "s3:PutAccountPublicAccessBlock",
      "dynamodb:DeleteTable",
      "dynamodb:DeleteBackup",
      "dynamodb:UpdateContinuousBackups",
    ]
    resources = ["*"]
  }
}

# The description below is FROZEN at its original, now-stale wording.
# `description` on aws_iam_policy forces replacement, and replacing this policy
# means deleting the boundary every execution role carries and every guardrail
# condition names, then recreating it under the same name. The header comment
# above is where the accurate wording lives.
resource "aws_iam_policy" "ci_permissions_boundary" {
  name        = local.boundary_name
  description = "Maximum privilege any future CI-created role may hold. Not yet in use — the apply role cannot create roles."
  policy      = data.aws_iam_policy_document.ci_permissions_boundary.json
}
