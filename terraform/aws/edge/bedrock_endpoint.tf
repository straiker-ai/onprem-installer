# Optional: a VPC interface endpoint for Amazon Bedrock's runtime API, for a customer whose network has no outbound internet. With
# private DNS on, bedrock-runtime.<region>.amazonaws.com resolves to private addresses inside the cluster's VPC, so model calls
# (--inference-mode bedrock, --ai-provider-mode bedrock) never leave it. Off by default: with outbound internet (a NAT gateway) the
# calls reach Bedrock without it. Needs no other endpoint of its own: a cluster with no egress at all needs more endpoints (see
# doc/egress-allowlist.md); this adds only this one.
variable "bedrock_vpc_endpoint" {
  description = "Create the bedrock-runtime interface endpoint (private DNS on) in the cluster's VPC. The installer sets this to false when the VPC already has one (it is the customer's)."
  type        = bool
  default     = false
}

data "aws_vpc" "cluster" {
  id = data.aws_eks_cluster.this.vpc_config[0].vpc_id
}

data "aws_subnet" "private_each" {
  for_each = var.bedrock_vpc_endpoint ? toset(data.aws_subnets.private.ids) : toset([])
  id       = each.value
}

# The zones Bedrock runtime is offered in: an endpoint in a zone the service lacks fails the apply.
data "aws_vpc_endpoint_service" "bedrock_runtime" {
  count        = var.bedrock_vpc_endpoint ? 1 : 0
  service      = "bedrock-runtime"
  service_type = "Interface"
}

locals {
  # An interface endpoint takes at most one subnet per Availability Zone: the first private subnet (by ID) of each zone the service is in.
  bedrock_endpoint_subnets = var.bedrock_vpc_endpoint ? [
    for az in sort(distinct([for s in data.aws_subnet.private_each : s.availability_zone])) :
    sort([for s in data.aws_subnet.private_each : s.id if s.availability_zone == az])[0]
    if contains(data.aws_vpc_endpoint_service.bedrock_runtime[0].availability_zones, az)
  ] : []
}

resource "aws_security_group" "bedrock_endpoint" {
  count       = var.bedrock_vpc_endpoint ? 1 : 0
  name        = "${var.prefix}-bedrock-endpoint"
  description = "HTTPS from inside the VPC to the bedrock-runtime interface endpoint"
  vpc_id      = data.aws_vpc.cluster.id

  ingress {
    description = "HTTPS from the VPC"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = distinct(concat(
      [data.aws_vpc.cluster.cidr_block],
      [for a in data.aws_vpc.cluster.cidr_block_associations : a.cidr_block if a.state == "associated"],
    ))
  }

  tags = { Name = "${var.prefix}-bedrock-endpoint" }
}

resource "aws_vpc_endpoint" "bedrock_runtime" {
  count               = var.bedrock_vpc_endpoint ? 1 : 0
  vpc_id              = data.aws_vpc.cluster.id
  service_name        = "com.amazonaws.${var.region}.bedrock-runtime"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = local.bedrock_endpoint_subnets
  security_group_ids  = [aws_security_group.bedrock_endpoint[0].id]
  private_dns_enabled = true

  lifecycle {
    precondition {
      condition     = data.aws_vpc.cluster.enable_dns_support && data.aws_vpc.cluster.enable_dns_hostnames
      error_message = "Private DNS for an interface endpoint needs DNS support and DNS hostnames enabled on the VPC (${data.aws_vpc.cluster.id})."
    }
    precondition {
      condition     = length(local.bedrock_endpoint_subnets) > 0
      error_message = "No private subnet tagged kubernetes.io/role/internal-elb=1 was found in the cluster's VPC to place the endpoint in."
    }
  }

  tags = { Name = "${var.prefix}-bedrock-runtime" }
}

output "bedrock_vpc_endpoint_id" {
  value       = var.bedrock_vpc_endpoint ? aws_vpc_endpoint.bedrock_runtime[0].id : ""
  description = "ID of the bedrock-runtime interface endpoint this stack created. Empty when bedrock_vpc_endpoint=false."
}
