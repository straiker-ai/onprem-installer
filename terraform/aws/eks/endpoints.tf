# VPC endpoints for an air-gapped install (create_vpc_endpoints): every AWS service the cluster, its add-ons, Karpenter and the
# Straiker services call, reachable from private subnets with no NAT or internet gateway. Interface endpoints have private DNS on,
# so the services' normal names resolve to the endpoint inside the VPC. IAM, Route 53, ACM and WAF have no endpoint and are only
# called from the machine that runs the installer (doc/airgap-egress-audit.md section 4).
#
# bedrock-runtime is created by terraform/aws/edge (--bedrock-vpc-endpoint), which skips it when the VPC has one.

locals {
  create_endpoints = var.create_vpc_endpoints

  # Short service names (com.amazonaws.<region>.<name>).
  interface_endpoint_services = setsubtract(toset(concat([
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
    "bedrock",
  ], var.vpc_endpoint_extra_services)), toset(var.skip_endpoint_services))

  gateway_endpoint_services = setsubtract(toset(["s3", "dynamodb"]), toset(var.skip_endpoint_services))
}

data "aws_vpc" "this" {
  count = local.create_endpoints ? 1 : 0
  id    = local.vpc_id
}

# Pods and nodes reach the endpoints on 443 from anywhere in the VPC, secondary CIDRs (custom pod networking) included.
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
    cidr_blocks = distinct(concat(
      [data.aws_vpc.this[0].cidr_block],
      [for a in data.aws_vpc.this[0].cidr_block_associations : a.cidr_block if a.state == "associated"],
    ))
  }

  lifecycle {
    create_before_destroy = true
  }
}

# The zones each interface service is offered in (an endpoint in a zone the service lacks fails the apply; this also fails early,
# at plan, when a service does not exist in the region).
data "aws_vpc_endpoint_service" "interface" {
  for_each     = local.create_endpoints ? local.interface_endpoint_services : toset([])
  service      = each.value
  service_type = "Interface"
}

data "aws_subnet" "endpoint" {
  count = local.create_endpoints ? length(local.private_subnet_ids) : 0
  id    = local.private_subnet_ids[count.index]
}

resource "aws_vpc_endpoint" "interface" {
  for_each = local.create_endpoints ? local.interface_endpoint_services : toset([])

  vpc_id            = local.vpc_id
  service_name      = "com.amazonaws.${var.region}.${each.value}"
  vpc_endpoint_type = "Interface"
  # At most one subnet per zone (the first by ID), and only zones the service is offered in.
  subnet_ids = [
    for az in sort(distinct([for s in data.aws_subnet.endpoint : s.availability_zone])) :
    sort([for s in data.aws_subnet.endpoint : s.id if s.availability_zone == az])[0]
    if contains(data.aws_vpc_endpoint_service.interface[each.value].availability_zones, az)
  ]
  security_group_ids  = [aws_security_group.vpc_endpoints[0].id]
  private_dns_enabled = true
  tags                = merge(local.common_tags, { Name = "${var.cluster_name}-${each.value}" })
}

# Gateway endpoints add a route to the route table of every private subnet. (BYO VPCs only; see gateway_route_table_ids.) A subnet with no explicit association uses the VPC's main
# route table, which the association.subnet-id filter does not return: look the main table up as well, and use it when any subnet
# has no explicit one (otherwise S3, so ECR layer pulls, would be unreachable with no error).
data "aws_route_tables" "explicit" {
  count  = local.create_endpoints && !local.create_vpc ? length(local.private_subnet_ids) : 0
  vpc_id = local.vpc_id
  filter {
    name   = "association.subnet-id"
    values = [local.private_subnet_ids[count.index]]
  }
}

data "aws_route_tables" "main" {
  count  = local.create_endpoints && !local.create_vpc ? 1 : 0
  vpc_id = local.vpc_id
  filter {
    name   = "association.main"
    values = ["true"]
  }
}

locals {
  explicit_route_tables = [for d in data.aws_route_tables.explicit : d.ids]
  # A VPC this module creates: its own private route tables, by reference. A lookup by subnet would run in the same apply as the
  # subnets' route table associations, with nothing making it wait, and could return the main table only.
  gateway_route_table_ids = local.create_vpc ? module.vpc[0].private_route_table_ids : distinct(concat(
    flatten(local.explicit_route_tables),
    anytrue([for ids in local.explicit_route_tables : length(ids) == 0]) ? flatten(data.aws_route_tables.main[*].ids) : [],
  ))
}

resource "aws_vpc_endpoint" "gateway" {
  for_each = local.create_endpoints ? local.gateway_endpoint_services : toset([])

  vpc_id            = local.vpc_id
  service_name      = "com.amazonaws.${var.region}.${each.value}"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = local.gateway_route_table_ids
  tags              = merge(local.common_tags, { Name = "${var.cluster_name}-${each.value}" })
}

# An air-gapped VPC reaches ECR, STS and the other services only through these endpoints, so they must exist before nodes join. The
# system node group's subnets come through this gate (its `input`, which is known at plan time: an unknown value would replace the
# node group of a cluster that existed before the gate did). (A module-wide depends_on would defer every data source in the EKS module to
# apply time and replace the cluster-admin access entry whenever an endpoint changes.)
resource "terraform_data" "endpoints_ready" {
  count      = local.create_endpoints ? 1 : 0
  input      = local.system_node_subnet_ids
  depends_on = [aws_vpc_endpoint.interface, aws_vpc_endpoint.gateway]
}
