# VPC endpoints for an air-gapped install (create_vpc_endpoints): every AWS service the cluster, its add-ons, Karpenter and the
# Straiker services call, reachable from private subnets with no NAT or internet gateway. Interface endpoints have private DNS on,
# so the services' normal names resolve to the endpoint inside the VPC. IAM, Route 53, ACM and WAF have no endpoint and are only
# called from the machine that runs the installer (doc/airgap-egress-audit.md section 4).
#
# bedrock-runtime is created by terraform/aws/edge (--bedrock-vpc-endpoint), which skips it when the VPC has one.

locals {
  create_endpoints = var.create_vpc_endpoints

  # Short service names (com.amazonaws.<region>.<name>).
  interface_endpoint_services = toset(concat([
    "ecr.api",
    "ecr.dkr",
    "sts",
    "eks",
    "eks-auth",
    "ec2",
    "ssm",
    "sqs",
    "elasticloadbalancing",
    "autoscaling",
    "logs",
    "monitoring",
    "secretsmanager",
    "kms",
    "elasticfilesystem",
    "xray",
    "kinesis-streams",
    "tagging",
  ], var.vpc_endpoint_extra_services))

  gateway_endpoint_services = toset(["s3", "dynamodb"])
}

data "aws_vpc" "this" {
  count = local.create_endpoints ? 1 : 0
  id    = local.vpc_id
}

# Pods and nodes reach the endpoints on 443 from anywhere in the VPC.
resource "aws_security_group" "vpc_endpoints" {
  count = local.create_endpoints ? 1 : 0

  name_prefix = "${var.cluster_name}-vpce-"
  description = "HTTPS from the VPC to the interface endpoints of ${var.cluster_name}"
  vpc_id      = local.vpc_id
  tags        = merge(local.common_tags, { Name = "${var.cluster_name}-vpce" })

  ingress {
    description = "HTTPS from the VPC"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = [data.aws_vpc.this[0].cidr_block]
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_endpoint" "interface" {
  for_each = local.create_endpoints ? local.interface_endpoint_services : toset([])

  vpc_id              = local.vpc_id
  service_name        = "com.amazonaws.${var.region}.${each.value}"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = local.private_subnet_ids
  security_group_ids  = [aws_security_group.vpc_endpoints[0].id]
  private_dns_enabled = true
  tags                = merge(local.common_tags, { Name = "${var.cluster_name}-${each.value}" })
}

# Gateway endpoints add a route to every route table of the private subnets.
data "aws_route_tables" "private" {
  count  = local.create_endpoints ? 1 : 0
  vpc_id = local.vpc_id

  filter {
    name   = "association.subnet-id"
    values = local.private_subnet_ids
  }

  depends_on = [module.vpc]
}

resource "aws_vpc_endpoint" "gateway" {
  for_each = local.create_endpoints ? local.gateway_endpoint_services : toset([])

  vpc_id            = local.vpc_id
  service_name      = "com.amazonaws.${var.region}.${each.value}"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = data.aws_route_tables.private[0].ids
  tags              = merge(local.common_tags, { Name = "${var.cluster_name}-${each.value}" })
}
