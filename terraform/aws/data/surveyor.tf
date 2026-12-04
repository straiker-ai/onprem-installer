# AWS side of surveyor (prism + job-watcher + scanner jobs) for AWS-hosted customers (var.surveyor): the blob bucket the
# scan intake, job manifests and scanner outputs live in (prism's blob.url). Mirrors SaaS infra live/<env>/tf/27_surveyor's
# bucket with this module's conventions (name "<cluster>-<account>-surveyor-blob", SSE-KMS, TLS only). The cache is the
# data tier's ElastiCache and the database one more Aurora database (charts/straiker-data), so neither is made here.
# Off by default, so existing installs plan no change. Pod Identity access: pod_identities.<key>.surveyor_data.

locals {
  surveyor = var.surveyor != null
}

resource "aws_s3_bucket" "surveyor_blob" {
  count = local.surveyor ? 1 : 0

  bucket = "${local.name}-${data.aws_caller_identity.current.account_id}-surveyor-blob"

  tags = merge(local.common_tags, { Name = "${local.name}-surveyor-blob" })
}

resource "aws_s3_bucket_public_access_block" "surveyor_blob" {
  count = local.surveyor ? 1 : 0

  bucket                  = aws_s3_bucket.surveyor_blob[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "surveyor_blob" {
  count = local.surveyor ? 1 : 0

  bucket = aws_s3_bucket.surveyor_blob[0].id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "surveyor_blob" {
  count = local.surveyor ? 1 : 0

  bucket = aws_s3_bucket.surveyor_blob[0].id

  rule {
    bucket_key_enabled = true
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = local.kms_key_arn
    }
  }
}

# Uploads can be browser PUTs through presigned URLs (the console's CSP allows PRISM_BLOB_BASE_URL): they need CORS.
resource "aws_s3_bucket_cors_configuration" "surveyor_blob" {
  count = local.surveyor && length(var.surveyor.cors_origins) > 0 ? 1 : 0

  bucket = aws_s3_bucket.surveyor_blob[0].id

  cors_rule {
    allowed_methods = ["PUT", "GET", "HEAD"]
    allowed_origins = var.surveyor.cors_origins
    allowed_headers = ["*"]
    expose_headers  = ["ETag"]
    max_age_seconds = 3000
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "surveyor_blob" {
  count = local.surveyor ? 1 : 0

  bucket = aws_s3_bucket.surveyor_blob[0].id

  rule {
    id     = "ExpireScanArtifacts"
    status = "Enabled"

    filter {}

    expiration {
      days = var.surveyor.blob_retention_days
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 2
    }
  }
}

data "aws_iam_policy_document" "surveyor_blob_tls" {
  count = local.surveyor ? 1 : 0

  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.surveyor_blob[0].arn, "${aws_s3_bucket.surveyor_blob[0].arn}/*"]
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

resource "aws_s3_bucket_policy" "surveyor_blob" {
  count = local.surveyor ? 1 : 0

  bucket = aws_s3_bucket.surveyor_blob[0].id
  policy = data.aws_iam_policy_document.surveyor_blob_tls[0].json

  depends_on = [aws_s3_bucket_public_access_block.surveyor_blob]
}
