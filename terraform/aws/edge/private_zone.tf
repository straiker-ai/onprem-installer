# Private DNS mode (installer --dns-mode private). Everything here is off by default (private_zone_mode = "none"), so a
# public install plans no change.
#
# The cluster's VPC exists by the time this stack runs (it is looked up from the cluster, see network.tf), which is why a
# private zone can be created or associated here and not in terraform/aws/dns (that stack runs before the VPC exists).
#
#   none      nothing (default).
#   create    create a private hosted zone for var.domain attached to the cluster's VPC. force_destroy so a teardown
#             removes the records ExternalDNS wrote into it; the installer decides when this stack is destroyed.
#   existing  var.private_zone_id is an existing private zone IN THIS ACCOUNT: associate the cluster's VPC with it.
#             Never modifies or deletes the zone itself, only the association. A zone in ANOTHER account cannot be
#             associated from here (it needs an authorization from that account first): the installer prints the commands
#             for that case and does not use this mode.

variable "private_zone_mode" {
  description = "none | create | existing. See the header of private_zone.tf."
  type        = string
  default     = "none"

  validation {
    condition     = contains(["none", "create", "existing"], var.private_zone_mode)
    error_message = "private_zone_mode must be none, create or existing."
  }
  validation {
    condition     = var.private_zone_mode != "create" || var.domain != ""
    error_message = "private_zone_mode=create needs var.domain (the zone's name)."
  }
  validation {
    condition     = var.private_zone_mode != "existing" || var.private_zone_id != ""
    error_message = "private_zone_mode=existing needs private_zone_id."
  }
}

variable "private_zone_id" {
  description = "Existing private hosted zone (same account) to associate with the cluster's VPC. Only with private_zone_mode=existing."
  type        = string
  default     = ""
}

variable "private_zone_associate" {
  description = "With private_zone_mode=existing: false when the cluster's VPC is already associated with the zone (the customer did it), so this stack neither creates nor, at teardown, removes an association it does not own. The installer sets it."
  type        = bool
  default     = true
}

data "aws_route53_zone" "private_existing" {
  count = var.private_zone_mode == "existing" ? 1 : 0

  zone_id      = var.private_zone_id
  private_zone = true
}

resource "aws_route53_zone" "private" {
  count = var.private_zone_mode == "create" ? 1 : 0

  name          = var.domain
  comment       = "Straiker on-prem install ${var.cluster_name} (private)"
  force_destroy = true

  vpc {
    vpc_id = data.aws_eks_cluster.this.vpc_config[0].vpc_id
  }

  tags = merge(local.common_tags, { Name = var.domain })

  # Further VPCs can be associated with the zone outside this stack (another VPC of the customer): do not undo that.
  lifecycle {
    ignore_changes = [vpc]
  }
}

resource "aws_route53_zone_association" "private_existing" {
  count = var.private_zone_mode == "existing" && var.private_zone_associate ? 1 : 0

  zone_id = var.private_zone_id
  vpc_id  = data.aws_eks_cluster.this.vpc_config[0].vpc_id

  lifecycle {
    precondition {
      condition     = var.domain == "" || trimsuffix(data.aws_route53_zone.private_existing[0].name, ".") == var.domain
      error_message = "The private zone's name does not match the install domain: the console hosts would not resolve from it."
    }
  }
}

output "private_zone_id" {
  value       = var.private_zone_mode == "create" ? aws_route53_zone.private[0].zone_id : (var.private_zone_mode == "existing" ? var.private_zone_id : "")
  description = "Private hosted zone in use (created here or the existing one). Empty when private_zone_mode=none."
}

output "private_zone_vpc_id" {
  value       = var.private_zone_mode == "none" ? "" : data.aws_eks_cluster.this.vpc_config[0].vpc_id
  description = "The cluster's VPC: what a zone in another account has to be associated with. Empty when private_zone_mode=none."
}
