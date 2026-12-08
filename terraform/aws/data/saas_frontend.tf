# AWS backends of the console (the SaaS frontend is the only frontend): the guardrail table and the audit stream. The environment
# table is in dynamodb.tf (one table, as in SaaS: platform/cognito-environment-api). Schema mirrors SaaS
# platform/cognito-environment-api/tf/dynamodb.tf (guardrail table) and platform/audit-logs (Kinesis stream).

locals {
  saas_ddb_prot = coalesce(var.saas_frontend.deletion_protection, local.ha)
}

resource "aws_dynamodb_table" "saas_guardrail" {
  name                        = "${local.name}-guardrail"
  billing_mode                = "PAY_PER_REQUEST"
  hash_key                    = "pk"
  range_key                   = "sk"
  deletion_protection_enabled = local.saas_ddb_prot

  dynamic "attribute" {
    for_each = { pk = "S", sk = "S", type = "S" }
    content {
      name = attribute.key
      type = attribute.value
    }
  }

  global_secondary_index {
    name               = "gsi_pk_type"
    hash_key           = "type"
    projection_type    = "INCLUDE"
    non_key_attributes = ["straikerId", "id", "isGlobal", "data", "targetAppId", "guardrailId"]
  }

  server_side_encryption {
    enabled     = true
    kms_key_arn = local.kms_key_arn
  }

  point_in_time_recovery {
    enabled = true
  }

  tags = merge(local.common_tags, { Name = "${local.name}-guardrail" })
}

# Audit events the frontend writes (AUDIT_LOGS_STREAM). Delivery into OpenSearch (Firehose) is a follow-up.
resource "aws_kinesis_stream" "saas_audit" {
  name             = "${local.name}-audit-logs"
  retention_period = var.saas_frontend.audit_retention_hours

  stream_mode_details {
    stream_mode = "ON_DEMAND"
  }

  encryption_type = "KMS"
  kms_key_id      = local.kms_key_arn

  tags = merge(local.common_tags, { Name = "${local.name}-audit-logs" })
}
