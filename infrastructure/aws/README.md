# Release Notes on AWS (Terraform)

The production shape of the local kind stack: same Helm chart, same `gitops/environments/`
folders, same CI. What changes is where things run.

> **Status:** written, validated and security-scanned (`make validate-aws`), **not applied** to an
> account. It contains no account IDs, keys or bucket names; everything account-specific is a
> variable or lives in git-ignored `backend.hcl` / `terraform.tfvars`.

```mermaid
flowchart LR
  subgraph vpc["VPC 10.40.0.0/16, 3 AZs"]
    subgraph pub["public subnets"]
      nat[NAT gateway]
    end
    subgraph priv["private subnets"]
      subgraph eks["EKS (private nodes, IMDSv2, KMS secrets)"]
        argo[Argo CD] --> app["release-notes dev / prod<br/>(same chart)"]
        eso[External Secrets] -- "Secret release-notes-db" --> app
        prom[Prometheus + SLO rules] -- scrape --> app
      end
    end
    subgraph data["database subnets"]
      rdsd[("RDS dev")]
      rdsp[("RDS prod<br/>Multi-AZ")]
    end
  end
  app -- "TLS 5432<br/>node SG only" --> rdsd & rdsp
  sm[(Secrets Manager<br/>RDS-managed passwords)] -- "IRSA, read-only,<br/>these secrets only" --> eso
  gh[("GitHub repo")] -- polled --> argo
  ci((GitHub Actions)) -- "OIDC, terraform plan<br/>(read-only role)" --> aws((AWS APIs))
  priv -- egress --> nat
```

## What gets created

| File | Resources | Why it looks like this |
|---|---|---|
| `main.tf` | VPC (3 AZs, private/public/database subnets, flow logs), EKS 1.33 with a managed node group, EBS CSI driver, default encrypted gp3 StorageClass | API endpoint public only to `api_allowed_cidrs`; nodes private; IMDSv2 hop limit 1 so pods can't use the node role; access entries instead of `aws-auth`; control-plane audit logs to CloudWatch |
| `database.tf` | one RDS PostgreSQL 17 per environment, parameter group, security group | `manage_master_user_password`: RDS generates and rotates the password in Secrets Manager, so it never appears in Terraform state; `rds.force_ssl`; reachable only from the node security group; prod Multi-AZ, 14-day backups, deletion protection |
| `platform.tf` | External Secrets (IRSA), Prometheus with the **same values and SLO rules** as kind, Argo CD, `bootstrap-chart` | the ESO role can read only the RDS secrets; Prometheus gets persistence here |
| `bootstrap-chart/` | namespaces (Pod Security *restricted*), `ExternalSecret` per environment, `ClusterSecretStore`, AppProject, ApplicationSet | Terraform hands over once; after that every change is a Git commit, exactly as locally |
| `ci-and-cost.tf` | GitHub OIDC provider + `ci-plan` role, monthly AWS Budget | CI runs `terraform plan` with short-lived credentials (PRs and `main` of this repo only, read-only); no access keys anywhere; alerts at 80% actual / 100% forecast |

The app's environments are unchanged: the AWS ApplicationSet renders
`gitops/environments/<env>/values.yaml` + `image.yaml` and adds cluster facts as Helm parameters
(`database.external.host`, `sslMode`, `service.type=ClusterIP`). CI, `make promote` and
`make rollback` don't know which cluster they target.

## Apply (one-time, by a human)

```bash
cd infrastructure/aws
cp backend.hcl.example backend.hcl            # state bucket + lock table (created once per account)
cp terraform.tfvars.example terraform.tfvars  # owner, region, api_allowed_cidrs, budget emails
terraform init -backend-config=backend.hcl
terraform plan -out=tfplan
terraform apply tfplan                         # about 20 min, most of it EKS and RDS
$(terraform output -raw kubeconfig_command)
kubectl -n argocd get applications             # release-notes-dev / -prod Synced + Healthy
```

Destroy: set `deletion_protection = false` for prod in `terraform.tfvars`, apply, then
`terraform destroy`.

## Cost (eu-west-1, on-demand, approximate)

| Item | Per month |
|---|---|
| EKS control plane | ~$73 |
| 2 × t3.large nodes | ~$120 |
| NAT gateway (single) + data | ~$35 |
| RDS dev db.t4g.micro + prod db.t4g.small Multi-AZ | ~$60 |
| CloudWatch logs, EBS, Secrets Manager | ~$10 |
| **Total** | **~$300 / month, ~$0.40 / hour** |

A test run (apply, verify, destroy the same day) costs a few dollars. The budget alarm defaults to
$150/month for that reason.

## Validation without an account

```bash
make validate-aws
```

1. `terraform fmt -check`, `init -backend=false`, `validate`
2. Trivy on the Terraform, including module internals. Two findings are accepted on purpose, with
   the reason, in [`.trivyignore.yaml`](.trivyignore.yaml): the API endpoint is public but limited
   to known CIDRs, and node egress to the internet goes through NAT for image pulls.
3. `helm lint` + `helm template` of the bootstrap chart and of the app chart with the AWS parameters,
   then kubeconform against Kubernetes 1.33 plus the Argo CD and External Secrets CRD schemas.

## Next steps for a real production account

- TLS and an Ingress (AWS Load Balancer Controller + ACM), WAF in front.
- VPC endpoints (ECR, S3, STS, Secrets Manager) and an egress allow-list instead of open NAT egress.
- `sslMode=verify-full` with the RDS CA bundle mounted.
- Admission policy that only admits images signed by this repository's CI (cosign verification).
- Separate accounts for dev and prod (AWS Organizations), one Argo CD per account or a hub.
