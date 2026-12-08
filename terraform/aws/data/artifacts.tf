# Console download artifacts bucket: the coding-agent hook packages (coding_agents/v3/...) and their manifests that the
# console's connector pages read and presign (frontend env AWS_ARTIFACTS_BUCKET). Mirrors SaaS's straiker-artifacts-<env>
# bucket with this module's conventions (name "<cluster>-<account>-artifacts", SSE-KMS, TLS only). The installer uploads
# the vendored packages (artifacts/coding_agents) after apply. Read access: pod_identities.<key>.artifacts_read.

locals {
  # Built from the name (not the resource) so policies that grant it are known at plan time.
  artifacts_bucket_name = "${local.name}-${data.aws_caller_identity.current.account_id}-artifacts"
  artifacts_bucket_arn  = "arn:aws:s3:::${local.artifacts_bucket_name}"
}

resource "aws_s3_bucket" "artifacts" {
  bucket = local.artifacts_bucket_name

  tags = merge(local.common_tags, { Name = "${local.name}-artifacts" })
}

resource "aws_s3_bucket_public_access_block" "artifacts" {
  bucket                  = aws_s3_bucket.artifacts.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  rule {
    bucket_key_enabled = true
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = local.kms_key_arn
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  rule {
    id     = "AbortIncompleteUploads"
    status = "Enabled"

    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = 2
    }
  }
}

data "aws_iam_policy_document" "artifacts_tls" {
  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.artifacts.arn, "${aws_s3_bucket.artifacts.arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id
  policy = data.aws_iam_policy_document.artifacts_tls.json

  depends_on = [aws_s3_bucket_public_access_block.artifacts]
}
