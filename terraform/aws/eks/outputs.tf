output "configure_kubectl" {
  description = "Run this to configure kubectl after apply"
  value       = "aws eks update-kubeconfig --region ${var.region} --name ${module.eks.cluster_name}"
}

output "cluster_name" {
  value = module.eks.cluster_name
}

output "cluster_endpoint" {
  value = module.eks.cluster_endpoint
}

output "cluster_certificate_authority_data" {
  value     = module.eks.cluster_certificate_authority_data
  sensitive = true
}

output "vpc_id" {
  value = local.vpc_id
}

output "private_subnet_ids" {
  value = local.private_subnet_ids
}

output "public_subnet_ids" {
  value = local.public_subnet_ids
}

output "vpc_managed_by_installer" {
  description = "true if this module created the VPC (safe for nuke-eks.sh to delete); false if customer-supplied via vpc_id (bring-your-own-VPC)."
  value       = local.create_vpc
}

output "karpenter_node_role_name" {
  value = module.karpenter.node_iam_role_name
}

output "karpenter_node_role_arn" {
  value = module.karpenter.node_iam_role_arn
}

output "karpenter_queue_name" {
  value = module.karpenter.queue_name
}

output "ebs_kms_key_arn" {
  description = "Customer-managed EBS key (kms_layout = split and/or encrypt_node_volumes); empty otherwise."
  value       = local.ebs_cmk ? aws_kms_key.ebs[0].arn : ""
}

output "karpenter_node_instance_profile_name" {
  description = "EC2 instance profile of the Karpenter nodes (isolated_vpc only; empty otherwise: Karpenter then creates profiles itself through the IAM API)."
  value       = var.isolated_vpc ? aws_iam_instance_profile.karpenter_node[0].name : ""
}

output "vpc_endpoint_ids" {
  description = "VPC endpoints this module created (service short name => id); empty when create_vpc_endpoints is false."
  value       = merge({ for k, v in aws_vpc_endpoint.interface : k => v.id }, { for k, v in aws_vpc_endpoint.gateway : k => v.id })
}
