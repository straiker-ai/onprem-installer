# AWS side of the pathfinder suite (pathfinder, 3rd-party ingest-api and agent-scanner) for AWS-hosted customers
# (var.pathfinder): the SQS queues, Kinesis streams and S3 buckets SaaS runs them on. Mirrors SaaS
# platform/straiker-pathfinder/tf (queues, streams, buckets) with this module's conventions (names "<cluster>-...",
# KMS-encrypted streams and buckets). Off by default, so existing installs plan no change. Pod Identity access:
# pod_identities.<key>.pathfinder_data.

locals {
  pathfinder = var.pathfinder != null

  # SaaS names, prefixed with the cluster. The FIFO queue's name must end in ".fifo".
  pathfinder_queues = local.pathfinder ? {
    pathfinder = { name = "${local.name}-pathfinder-queue", fifo = false }    # pathfinder's work (bridge sends)
    ingest     = { name = "${local.name}-3p-ingest-queue.fifo", fifo = true } # 3rd-party ingest-api (KEDA scales on it)
  } : {}

  pathfinder_streams = local.pathfinder ? toset(["turns", "turns-flagged", "detection-events"]) : toset([])

  # Bucket names are global: "<cluster>-<account>-<key>" like var.s3_buckets.
  pathfinder_buckets = local.pathfinder ? {
    kb-artifacts = []
    skywalker    = [] # bridge's uploads
    cosmos = var.pathfinder.cosmos_transitions ? [
      { days = 30, storage_class = "STANDARD_IA" },
      { days = 90, storage_class = "GLACIER" },
    ] : []
  } : {}
}

resource "aws_sqs_queue" "pathfinder" {
  for_each = local.pathfinder_queues

  name                       = each.value.name
  fifo_queue                 = each.value.fifo ? true : null
  deduplication_scope        = each.value.fifo ? "messageGroup" : null
  fifo_throughput_limit      = each.value.fifo ? "perMessageGroupId" : null
  # 262144 (256 KiB) is the most the pinned AWS provider (~> 5.0) accepts; SaaS uses 1 MiB on the FIFO ingest queue (newer provider).
  max_message_size           = 262144
  visibility_timeout_seconds = 30
  message_retention_seconds  = var.pathfinder.queue_retention_seconds
  sqs_managed_sse_enabled    = true

  tags = merge(local.common_tags, { Name = each.value.name })
}

resource "aws_kinesis_stream" "pathfinder" {
  for_each = local.pathfinder_streams

  name             = "${local.name}-${each.key}"
  retention_period = var.pathfinder.stream_retention_hours

  stream_mode_details {
    stream_mode = "ON_DEMAND"
  }

  encryption_type = "KMS"
  kms_key_id      = local.kms_key_arn

  tags = merge(local.common_tags, { Name = "${local.name}-${each.key}" })
}

resource "aws_s3_bucket" "pathfinder" {
  for_each = local.pathfinder_buckets

  bucket = "${local.name}-${data.aws_caller_identity.current.account_id}-${each.key}"

  tags = merge(local.common_tags, { Name = "${local.name}-${each.key}" })
}

resource "aws_s3_bucket_public_access_block" "pathfinder" {
  for_each = local.pathfinder_buckets

  bucket                  = aws_s3_bucket.pathfinder[each.key].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "pathfinder" {
  for_each = local.pathfinder_buckets

  bucket = aws_s3_bucket.pathfinder[each.key].id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "pathfinder" {
  for_each = local.pathfinder_buckets

  bucket = aws_s3_bucket.pathfinder[each.key].id

  rule {
    bucket_key_enabled = true
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = local.kms_key_arn
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "pathfinder" {
  for_each = { for k, t in local.pathfinder_buckets : k => t if length(t) > 0 }

  bucket = aws_s3_bucket.pathfinder[each.key].id

  dynamic "rule" {
    for_each = each.value

    content {
      id     = "TransitionTo${rule.value.storage_class}"
      status = "Enabled"

      filter {}

      transition {
        days          = rule.value.days
        storage_class = rule.value.storage_class
      }
    }
  }
}
