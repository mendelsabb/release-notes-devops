variable "name" {
  description = "Stack name; prefixes every resource."
  type        = string
  default     = "release-notes"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,20}$", var.name))
    error_message = "name must be 3-21 lowercase letters, digits or dashes."
  }
}

variable "region" {
  description = "AWS region."
  type        = string
  default     = "eu-west-1"
}

variable "owner" {
  description = "Team or person accountable for this stack (tag)."
  type        = string
}

variable "vpc_cidr" {
  description = "VPC CIDR. Three AZs get a /20 private and a /24 public subnet each."
  type        = string
  default     = "10.40.0.0/16"
}

variable "single_nat_gateway" {
  description = "One NAT gateway for all AZs (cheaper, one AZ is a single point of failure for egress). Set false for production."
  type        = bool
  default     = true
}

variable "kubernetes_version" {
  description = "EKS control plane version."
  type        = string
  default     = "1.33"
}

variable "api_allowed_cidrs" {
  description = "CIDRs allowed to reach the public EKS API endpoint (office/VPN). Never 0.0.0.0/0 in production."
  type        = list(string)
}

variable "node_instance_types" {
  description = "Instance types for the managed node group (first available wins)."
  type        = list(string)
  default     = ["t3.large", "t3a.large"]
}

variable "node_count" {
  description = "Managed node group size."
  type = object({
    min     = number
    desired = number
    max     = number
  })
  default = { min = 2, desired = 2, max = 4 }
}

variable "environments" {
  description = "Application environments: one namespace and one RDS instance each. Mirrors gitops/environments/."
  type = map(object({
    db_instance_class   = string
    db_allocated_gb     = number
    db_multi_az         = bool
    deletion_protection = bool
  }))
  default = {
    dev = {
      db_instance_class   = "db.t4g.micro"
      db_allocated_gb     = 20
      db_multi_az         = false
      deletion_protection = false
    }
    prod = {
      db_instance_class   = "db.t4g.small"
      db_allocated_gb     = 20
      db_multi_az         = true
      deletion_protection = true
    }
  }
}

variable "gitops_repo_url" {
  description = "Git repository Argo CD reconciles (chart + gitops/environments)."
  type        = string
  default     = "https://github.com/mendelsabb/release-notes-devops.git"
}

variable "gitops_revision" {
  description = "Branch or tag Argo CD tracks."
  type        = string
  default     = "main"
}

variable "github_repository" {
  description = "owner/repo allowed to assume the CI plan role through GitHub OIDC (no static keys)."
  type        = string
  default     = "mendelsabb/release-notes-devops"
}

variable "monthly_budget_usd" {
  description = "Monthly cost budget; alerts at 80% actual and 100% forecast."
  type        = number
  default     = 150
}

variable "budget_alert_emails" {
  description = "Who gets budget alerts."
  type        = list(string)
}
