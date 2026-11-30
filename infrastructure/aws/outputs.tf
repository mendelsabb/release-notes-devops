output "cluster_name" {
  value = module.eks.cluster_name
}

output "kubeconfig_command" {
  description = "Point kubectl at the new cluster."
  value       = "aws eks update-kubeconfig --region ${var.region} --name ${module.eks.cluster_name}"
}

output "database_endpoints" {
  description = "RDS endpoint per environment (credentials are in Secrets Manager, synced by External Secrets)."
  value       = { for env, db in aws_db_instance.app : env => db.address }
}

output "ci_plan_role_arn" {
  description = "Role GitHub Actions assumes via OIDC for terraform plan (set as AWS_PLAN_ROLE_ARN)."
  value       = aws_iam_role.ci_plan.arn
}

output "account_id" {
  value = data.aws_caller_identity.current.account_id
}
