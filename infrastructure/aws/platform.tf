# In-cluster platform: External Secrets, Prometheus (same values and SLO rules
# as the local stack), Argo CD, then the bootstrap chart that wires the app
# environments to RDS and hands them to Argo CD.

# ---------------------------------------------------------------- External Secrets
# Reads only the RDS-managed master secrets, nothing else in the account.
data "aws_iam_policy_document" "external_secrets" {
  statement {
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = [for db in aws_db_instance.app : db.master_user_secret[0].secret_arn]
  }
}

resource "aws_iam_policy" "external_secrets" {
  name   = "${var.name}-external-secrets"
  policy = data.aws_iam_policy_document.external_secrets.json
}

module "external_secrets_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.48"

  role_name        = "${var.name}-external-secrets"
  role_policy_arns = { secrets = aws_iam_policy.external_secrets.arn }

  oidc_providers = {
    main = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["external-secrets:external-secrets"]
    }
  }
}

resource "helm_release" "external_secrets" {
  name             = "external-secrets"
  namespace        = "external-secrets"
  create_namespace = true
  repository       = "https://charts.external-secrets.io"
  chart            = "external-secrets"
  version          = local.external_secrets_chart_version
  wait             = true

  values = [yamlencode({
    installCRDs = true
    serviceAccount = {
      name        = "external-secrets"
      annotations = { "eks.amazonaws.com/role-arn" = module.external_secrets_irsa.iam_role_arn }
    }
  })]

  depends_on = [module.eks]
}

# ---------------------------------------------------------------- Prometheus
resource "helm_release" "prometheus" {
  name             = "prometheus"
  namespace        = "monitoring"
  create_namespace = true
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "prometheus"
  version          = local.prometheus_chart_version

  values = [
    file("${path.module}/../monitoring/prometheus-values.yaml"),
    file("${path.module}/../monitoring/prometheus-slo-values.yaml"),
    # Metrics survive restarts in a real cluster (disposable on kind).
    yamlencode({ server = { retention = "15d", persistentVolume = { enabled = true, size = "20Gi" } } }),
  ]

  depends_on = [module.eks, kubernetes_storage_class_v1.gp3]
}

# ---------------------------------------------------------------- Argo CD
resource "helm_release" "argocd" {
  name             = "argocd"
  namespace        = "argocd"
  create_namespace = true
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  version          = local.argocd_chart_version
  values           = [file("${path.module}/../argocd/values.yaml")]
  wait             = true

  depends_on = [module.eks]
}

# ---------------------------------------------------------------- bootstrap
# Namespaces (Pod Security "restricted"), DB secrets synced from Secrets
# Manager, and the AWS ApplicationSet. After this, every change is a Git
# commit: CI/promote/rollback work exactly as on kind.
resource "helm_release" "bootstrap" {
  name      = "release-notes-bootstrap"
  namespace = "argocd"
  chart     = "${path.module}/bootstrap-chart"

  values = [yamlencode({
    region = var.region
    gitops = {
      repoURL  = var.gitops_repo_url
      revision = var.gitops_revision
    }
    environments = {
      for env, db in aws_db_instance.app : env => {
        dbHost      = db.address
        dbPort      = db.port
        dbSecretArn = db.master_user_secret[0].secret_arn
      }
    }
  })]

  depends_on = [helm_release.external_secrets, helm_release.argocd]
}
