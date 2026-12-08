# DynamoDB tables. The "environment" table is the one table the SaaS stack uses (platform/cognito-environment-api): pk/sk plus the
# GSIs the console, the Cognito triggers and the api-gateway read. The api-gateway queries apiKey-index (api key ->
# straikerId/environmentId), the Cognito triggers read the user records, the console reads and writes everything else. Records
# (users, applications, environments) are written by the console and its seed job.

resource "aws_dynamodb_table" "this" {
  for_each = var.dynamodb_tables

  name                        = "${local.name}-${each.key}"
  billing_mode                = "PAY_PER_REQUEST"
  hash_key                    = "pk"
  range_key                   = "sk"
  deletion_protection_enabled = coalesce(each.value.deletion_protection, local.ha)

  dynamic "attribute" {
    for_each = {
      pk                = "S"
      sk                = "S"
      apiKey            = "S"
      environmentId     = "N"
      applicationId     = "N"
      dstEntityId       = "S"
      srcEntityId       = "S"
      straikerId        = "N"
      irisApplicationId = "S"
    }
    content {
      name = attribute.key
      type = attribute.value
    }
  }

  global_secondary_index {
    name               = "apiKey-index"
    hash_key           = "apiKey"
    projection_type    = "INCLUDE"
    non_key_attributes = ["straikerId", "insertionMode", "environmentId"]
  }
  global_secondary_index {
    name            = "environmentId-applicationId-index"
    hash_key        = "environmentId"
    range_key       = "applicationId"
    projection_type = "INCLUDE"
    non_key_attributes = [
      "isDefault", "owner", "straikerId", "slack", "name", "applicationType", "entities", "inlets", "outlets",
    ]
  }
  global_secondary_index {
    name            = "environmentId-applicationId-index2"
    hash_key        = "environmentId"
    range_key       = "applicationId"
    projection_type = "ALL"
  }
  global_secondary_index {
    name               = "dstEntityId-srcEntityId-index"
    hash_key           = "dstEntityId"
    range_key          = "srcEntityId"
    projection_type    = "INCLUDE"
    non_key_attributes = ["environmentId", "relationType", "straikerId", "dir"]
  }
  global_secondary_index {
    name            = "straikerId-pk-index"
    hash_key        = "straikerId"
    range_key       = "pk"
    projection_type = "ALL"
  }
  global_secondary_index {
    name            = "straikerId-sk-index"
    hash_key        = "straikerId"
    range_key       = "sk"
    projection_type = "ALL"
  }
  global_secondary_index {
    name            = "byIrisApplicationId"
    hash_key        = "irisApplicationId"
    range_key       = "pk"
    projection_type = "ALL"
  }

  server_side_encryption {
    enabled     = true
    kms_key_arn = local.kms_key_arn
  }

  point_in_time_recovery {
    enabled = true
  }

  tags = merge(local.common_tags, each.value.tags, { Name = "${local.name}-${each.key}" })
}
