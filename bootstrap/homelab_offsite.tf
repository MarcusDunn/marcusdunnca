# ---------------------------------------------------------------------------
# Copies outside the house of more of the homelab's database backups.
#
# The same as the copy of Vaultwarden's (homelab.tf, item 5), one bucket and
# one role for each database: the ledger (the books: accounts and
# transactions) and Keycloak (the logins of the house). Each nightly job
# (k8s/apps/<name>/offsite.yaml in the homelab repository) encrypts every
# file to the owner's age key before it leaves the cluster, so this account
# holds ciphertext only. The bucket's own encryption is a second layer.
#
# A role can write and remove in its own bucket, and nothing else: not read
# (a restore is a person's, with the age key), not remove an old version.
# What a job removes or overwrites stays 30 more days. A database is added
# here with one line in local.homelab_offsite and its job in the homelab
# repository.
# ---------------------------------------------------------------------------

locals {
  # name => the one service account that may copy into the bucket.
  homelab_offsite = {
    ledger   = "system:serviceaccount:ledger:ledger-offsite"
    keycloak = "system:serviceaccount:keycloak:keycloak-offsite"
  }
}

resource "aws_s3_bucket" "homelab_offsite" {
  for_each = local.homelab_offsite

  bucket = "${var.project}-homelab-${each.key}-${data.aws_caller_identity.current.account_id}"

  # A backup bucket is never removed by an apply.
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_public_access_block" "homelab_offsite" {
  for_each = local.homelab_offsite
  bucket   = aws_s3_bucket.homelab_offsite[each.key].id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "homelab_offsite" {
  for_each = local.homelab_offsite
  bucket   = aws_s3_bucket.homelab_offsite[each.key].id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "homelab_offsite" {
  for_each = local.homelab_offsite
  bucket   = aws_s3_bucket.homelab_offsite[each.key].id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_versioning" "homelab_offsite" {
  for_each = local.homelab_offsite
  bucket   = aws_s3_bucket.homelab_offsite[each.key].id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "homelab_offsite" {
  for_each = local.homelab_offsite
  bucket   = aws_s3_bucket.homelab_offsite[each.key].id

  rule {
    id     = "expire-noncurrent-versions"
    status = "Enabled"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = 30
    }

    expiration {
      expired_object_delete_marker = true
    }
  }

  rule {
    id     = "abort-incomplete-multipart-uploads"
    status = "Enabled"

    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  depends_on = [aws_s3_bucket_versioning.homelab_offsite]
}

data "aws_iam_policy_document" "homelab_offsite_bucket" {
  for_each = local.homelab_offsite

  statement {
    sid    = "DenyInsecureTransport"
    effect = "Deny"

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    actions = ["s3:*"]
    resources = [
      aws_s3_bucket.homelab_offsite[each.key].arn,
      "${aws_s3_bucket.homelab_offsite[each.key].arn}/*",
    ]

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }

  statement {
    sid    = "DenyPrincipalsOutsideThisAccount"
    effect = "Deny"

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    actions = ["s3:*"]
    resources = [
      aws_s3_bucket.homelab_offsite[each.key].arn,
      "${aws_s3_bucket.homelab_offsite[each.key].arn}/*",
    ]

    condition {
      test     = "StringNotEquals"
      variable = "aws:PrincipalAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_s3_bucket_policy" "homelab_offsite" {
  for_each = local.homelab_offsite
  bucket   = aws_s3_bucket.homelab_offsite[each.key].id
  policy   = data.aws_iam_policy_document.homelab_offsite_bucket[each.key].json

  depends_on = [aws_s3_bucket_public_access_block.homelab_offsite]
}

data "aws_iam_policy_document" "homelab_offsite_trust" {
  for_each = local.homelab_offsite

  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.homelab.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.homelab_issuer_host}:sub"
      values   = [each.value]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.homelab_issuer_host}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

# What "aws s3 sync --delete" needs, as for Vaultwarden's role.
data "aws_iam_policy_document" "homelab_offsite" {
  for_each = local.homelab_offsite

  statement {
    sid = "Bucket"
    actions = [
      "s3:ListBucket",
      "s3:GetBucketLocation",
      "s3:ListBucketMultipartUploads",
    ]
    resources = [aws_s3_bucket.homelab_offsite[each.key].arn]
  }

  statement {
    sid = "Objects"
    actions = [
      "s3:PutObject",
      "s3:DeleteObject",
      "s3:AbortMultipartUpload",
      "s3:ListMultipartUploadParts",
    ]
    resources = ["${aws_s3_bucket.homelab_offsite[each.key].arn}/*"]
  }
}

resource "aws_iam_role" "homelab_offsite" {
  for_each = local.homelab_offsite

  name                 = "homelab-${each.key}-offsite"
  path                 = "/homelab/"
  description          = "The home cluster's job that copies ${each.key}'s encrypted database backups to one bucket."
  assume_role_policy   = data.aws_iam_policy_document.homelab_offsite_trust[each.key].json
  max_session_duration = 3600
}

resource "aws_iam_role_policy" "homelab_offsite" {
  for_each = local.homelab_offsite

  name   = "backups"
  role   = aws_iam_role.homelab_offsite[each.key].id
  policy = data.aws_iam_policy_document.homelab_offsite[each.key].json
}

output "homelab_offsite_buckets" {
  description = "Buckets of the encrypted copies of the homelab's database backups, by database (k8s/apps/<name>/offsite.yaml in the homelab repository)."
  value       = { for k, b in aws_s3_bucket.homelab_offsite : k => b.id }
}

output "homelab_offsite_role_arns" {
  description = "Role that each homelab offsite job assumes with its service-account token."
  value       = { for k, r in aws_iam_role.homelab_offsite : k => r.arn }
}
