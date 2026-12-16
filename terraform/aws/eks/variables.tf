variable "cluster_name" {
  description = "EKS cluster name, used as a prefix for all resources"
  type        = string
  default     = "s6r-onprem"
}

variable "region" {
  description = "AWS region"
  type        = string
}

variable "cluster_version" {
  description = "Kubernetes version"
  type        = string
  default     = "1.36"
}

variable "vpc_cidr" {
  description = "CIDR block for the VPC. Ignored when vpc_id is set (bring-your-own-VPC)."
  type        = string
  default     = "10.0.0.0/16"
}

variable "availability_zones" {
  description = "List of AZs to register subnets in. EKS's control plane requires >=2 regardless of provision_strategy (AWS rejects CreateCluster with fewer) -- this is what actually gets subnets/registered with the cluster; provision_strategy separately controls how much of it real workloads/NAT actually use. Required unless vpc_id is set, in which case AZs are instead derived from the supplied subnet IDs."
  type        = list(string)
  default     = null
  validation {
    condition     = var.vpc_id != null || var.availability_zones != null
    error_message = "availability_zones is required unless vpc_id (bring-your-own-VPC) is set."
  }
}

variable "vpc_id" {
  description = <<-EOT
    Bring-your-own VPC: set to use an existing VPC instead of creating one
    (e.g. when an SCP denies ec2:CreateVpc). Requires private_subnet_ids and
    public_subnet_ids together. Leave null (default) to create a VPC as today.

    IAM needed instead of ec2:CreateVpc/CreateSubnet/CreateNatGateway/...:
      ec2:DescribeVpcs, ec2:DescribeSubnets, ec2:DescribeRouteTables,
      ec2:CreateTags, ec2:DeleteTags (to tag the supplied subnets
      kubernetes.io/role/*-elb and karpenter.sh/discovery -- Karpenter's
      EC2NodeClasses discover subnets by that tag, not by ID, and this
      cannot be changed chart-side without much larger surgery).

    This module does NOT create a NAT gateway in this mode -- the supplied
    private subnets must already have outbound internet routing.
  EOT
  type        = string
  default     = null
  validation {
    condition     = var.vpc_id == null || (var.private_subnet_ids != null && var.byo_vpc_confirm)
    error_message = "When vpc_id is set, private_subnet_ids and byo_vpc_confirm=true are required (public_subnet_ids is optional: leave it out for a private-only VPC)."
  }
  validation {
    condition     = var.vpc_id == null || length(coalesce(var.private_subnet_ids, [])) >= 2
    error_message = "private_subnet_ids must contain at least 2 subnets (EKS control-plane minimum)."
  }
}

variable "private_subnet_ids" {
  description = "Required when vpc_id is set. Order matters under provision_strategy=min: only the first subnet's AZ is used for the system node group and Karpenter-launched nodes."
  type        = list(string)
  default     = null
  validation {
    # Catches a leading/trailing/doubled comma from a CSV source (e.g. a
    # shell script building this list) turning into a "" element -- caught a
    # real install where that empty ID reached an aws_ec2_tag resource and
    # failed with a cryptic "InvalidID: The ID '' is not valid" instead of
    # a clear message here.
    condition     = var.private_subnet_ids == null || alltrue([for id in var.private_subnet_ids : id != ""])
    error_message = "private_subnet_ids must not contain empty entries (check for a leading/trailing/doubled comma)."
  }
}

variable "public_subnet_ids" {
  description = "Optional when vpc_id is set (null or empty = a private-only VPC; an internet-facing load balancer then has no subnets to use, so only internal edge types work). Tagged kubernetes.io/role/elb for the AWS Load Balancer Controller."
  type        = list(string)
  default     = null
  validation {
    condition     = var.public_subnet_ids == null || alltrue([for id in var.public_subnet_ids : id != ""])
    error_message = "public_subnet_ids must not contain empty entries (check for a leading/trailing/doubled comma)."
  }
}

variable "byo_vpc_confirm" {
  description = "Must be true when vpc_id is set. Deliberate speed bump, since BYO mode changes nuke-eks.sh's blast radius (it must never delete a customer-owned VPC)."
  type        = bool
  default     = false
}

variable "system_node_instance_types" {
  description = "Instance types for the system managed node group (runs Karpenter + addons). Graviton by default (m7g.xlarge, 4 vCPU / 16 GiB); the types must match system_node_ami_type."
  type        = list(string)
  default     = ["m7g.xlarge"]
}

variable "system_node_ami_type" {
  description = "AMI type of the system managed node group. AL2023_ARM_64_STANDARD for Graviton (default); use AL2023_x86_64_STANDARD together with x86 types in system_node_instance_types."
  type        = string
  default     = "AL2023_ARM_64_STANDARD"
}

variable "provision_strategy" {
  description = <<-EOT
    min (default): cheapest/smallest footprint (PoC only) -- single NAT
      gateway, system node group and Karpenter-launched nodes confined to
      the first AZ in availability_zones. Accepts that an outage of that
      one AZ takes the whole service down; the EKS control plane itself
      still spans every registered AZ regardless (AWS-managed, not ours to
      shrink).
    ha: multi-AZ -- one NAT gateway per registered AZ, system node group
      spread across all of them.
    max: same as ha plus extra system-node headroom for maximum resilience.
  EOT
  type        = string
  default     = "min"
  validation {
    condition     = contains(["min", "ha", "max"], var.provision_strategy)
    error_message = "provision_strategy must be one of: min, ha, max"
  }
}

variable "single_nat_gateway" {
  description = <<-EOT
    Overrides how many NAT gateways (and therefore how many Elastic IPs) the
    created VPC gets, independently of provision_strategy. null (default)
    keeps the historical coupling: one NAT under provision_strategy=min, one
    per registered AZ under ha/max.

    Set true to run multi-AZ nodes (ha/max) behind a SINGLE NAT gateway. The
    reason to want this is usually egress-IP allow-listing, not cost: one NAT
    means one stable source address for a downstream firewall/vendor allowlist
    to pin, where ha/max otherwise present 3 different egress IPs that all
    have to be listed and re-listed whenever a NAT is replaced.

    Trade-offs: the single NAT becomes an AZ-level single point of failure for
    outbound traffic (nodes in the other AZs keep running, but lose egress if
    that AZ goes away), and their egress crosses AZ boundaries, which incurs
    inter-AZ data transfer charges. Ignored entirely in bring-your-own-VPC
    mode -- this module creates no NAT gateway there at all.
  EOT
  type        = bool
  default     = null
}

variable "cluster_endpoint_public_access" {
  description = <<-EOT
    Whether the Kubernetes API server is reachable from the internet. true
    (default) preserves this installer's historical behaviour.

    Set false for a private-only endpoint. AWS then resolves the cluster
    endpoint through PUBLIC DNS to its PRIVATE VPC address, so kubectl works
    from anywhere with routed connectivity to the VPC (Transit Gateway, Direct
    Connect, VPN) with no bastion, no Route 53 Resolver inbound endpoint and
    no CloudShell VPC environment. It does NOT work from a host that can only
    reach the VPC over the public internet.

    Two things must hold before flipping this, or you lock yourself out:
      - cluster_endpoint_private_access_cidrs below must cover whatever
        network your operators (and any CI running helm) actually come from.
      - The nodes keep working either way; private access is already enabled
        unconditionally by the upstream module's own default.
  EOT
  type        = bool
  default     = true
}

variable "cluster_endpoint_public_access_cidrs" {
  description = <<-EOT
    Source CIDRs allowed to reach the PUBLIC API endpoint. Defaults to
    0.0.0.0/0 (AWS's own default). Narrowing this to a corporate egress range
    is the lighter-touch alternative to disabling public access outright --
    it needs no VPC routing at all, so it is often the right first step for a
    customer who wants the endpoint off the open internet but is not ready to
    depend on Transit Gateway/Direct Connect reachability. Ignored when
    cluster_endpoint_public_access is false.
  EOT
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "cluster_endpoint_private_access_cidrs" {
  description = <<-EOT
    Source CIDRs allowed to reach the PRIVATE API endpoint on 443, added to
    the EKS-managed cluster security group. Empty (default) leaves that group
    as the upstream module builds it, which admits the node security group and
    nothing else -- fine while public access is on, but it means a
    connected-network operator cannot reach a private-only endpoint.

    Set this to the on-prem/corporate ranges that reach the VPC over Transit
    Gateway, Direct Connect or VPN whenever cluster_endpoint_public_access is
    false. AWS documents this cluster-security-group rule as a requirement for
    the "connected network" access pattern.
  EOT
  type        = list(string)
  default     = []
}

variable "kms_layout" {
  description = <<-EOT
    "single" (default; every existing install): PersistentVolumes use the AWS-managed EBS key. "split": a customer-managed
    "ebs" KMS key (alias/<cluster>-ebs) is created, granted to the EBS CSI driver, and the installer's gp3 StorageClass
    encrypts new volumes with it. Existing volumes keep their key (EBS cannot re-key in place), so the installer sets "split"
    only on a fresh install. Node root volumes keep the default key in both layouts.
  EOT
  type        = string
  default     = "single"
  validation {
    condition     = contains(["single", "split"], var.kms_layout)
    error_message = "kms_layout must be \"single\" or \"split\"."
  }
}

variable "encrypt_node_volumes" {
  description = <<-EOT
    Encrypt the node root volumes (the system node group's and every Karpenter node's) with the customer-managed "ebs" KMS key
    instead of the AWS-managed default. Creates the ebs key if kms_layout is not "split", lets the Auto Scaling service-linked role
    and the Karpenter controller use it, and sets the system node group's root volume (encrypted, kms_key_id).
    The Karpenter nodes pick the key up from the straiker-system chart (eks.ebsKmsKeyId, set by the installer).
    CHANGING THIS ON A RUNNING CLUSTER REPLACES EVERY NODE (the launch template and the node classes change), so the installer only
    sets it on a fresh install. The Auto Scaling service-linked role (AWSServiceRoleForAutoScaling) must exist before the apply:
    the installer creates it when missing; `aws iam create-service-linked-role --aws-service-name autoscaling.amazonaws.com`.
  EOT
  type        = bool
  default     = false
}

variable "system_node_volume_size_gb" {
  description = "Root volume size (GiB) of the system node group when encrypt_node_volumes is set (the module default is 20)."
  type        = number
  default     = 50
}

variable "private_vpc" {
  description = <<-EOT
    Air-gapped installs: create the VPC with private subnets only -- no public subnets, no internet gateway, no NAT gateway.
    Nodes then reach AWS only through VPC endpoints (create_vpc_endpoints, or ones the customer provides) and pull every image
    from this account's ECR. Only for a VPC this module creates (vpc_id unset); with vpc_id the customer's VPC is used as it is.
    Fixed once the VPC exists: changing it replaces the whole network.
  EOT
  type        = bool
  default     = false
}

variable "create_vpc_endpoints" {
  description = <<-EOT
    Create the interface and gateway endpoints for the AWS services an install uses (endpoints.tf), with private DNS on, in the
    VPC. true for a private_vpc. In a bring-your-own VPC (vpc_id) it is false when the customer's VPC already has them (the
    installer checks) and true to have this module add the missing ones.
  EOT
  type        = bool
  default     = false
}

variable "isolated_vpc" {
  description = <<-EOT
    Air-gapped installs: Karpenter cannot reach the IAM API (IAM has no VPC endpoint), so this module creates the nodes' EC2
    instance profile (KarpenterNodeProfile-<cluster>) and the EC2NodeClasses name it (eks.nodeInstanceProfile) instead of the role.
    Karpenter is installed with settings.isolatedVPC=true (no Pricing API calls).
  EOT
  type        = bool
  default     = false
}

variable "vpc_endpoint_extra_services" {
  description = "Additional interface endpoint services to create beside the standard set, as the short service name after com.amazonaws.<region>. (for example \"ssmmessages\")."
  type        = list(string)
  default     = []
}

variable "skip_endpoint_services" {
  description = "Short service names the VPC already has an endpoint for, so create_vpc_endpoints leaves them out (the installer fills this in a bring-your-own VPC with --vpc-endpoints create). Never lists endpoints this module created."
  type        = list(string)
  default     = []
}
