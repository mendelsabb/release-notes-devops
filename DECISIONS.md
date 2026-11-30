# Design decisions

Short records of the choices that shape this platform: what was chosen, why, and what it costs.

## 1. GitOps with Argo CD; CI never deploys

CI builds, tests, signs and publishes the image, then commits its digest. Argo CD pulls desired
state from Git. A compromised or misconfigured runner can't change a cluster; every deployment is a
reviewed commit and a rollback is a revert.
*Cost:* deploys are asynchronous, so tooling must wait on Argo CD health instead of a pipeline step.

## 2. One chart; environments are folders on one branch

`gitops/environments/<env>/values.yaml` (configuration) and `image.yaml` (digest). An ApplicationSet
creates one Argo CD Application per folder. No branch-per-environment drift, no duplicated manifests.
Promotion copies the exact digest dev ran.
*Cost:* code and deployment config share a repository; at larger scale a separate config repo gives
cleaner history and access control. The CI loop that risks is avoided with `paths-ignore` and
`GITHUB_TOKEN` commits.

## 3. Zero downtime is designed, then measured

`maxSurge 1 / maxUnavailable 0`, readiness that checks the database, `minReadySeconds 5`, a 5 s
`preStop`, 20 s graceful drain, 35 s grace period (chart-tested to exceed both). Measured with an
in-cluster generator: 0 failed of 6,004 requests across a release, 0 of 24,001 through a failed
release and its rollback.

What still breaks it, and the answer:
- A crash skips the drain (SIGKILL: 4-8 refused connections in a few ms) → client/proxy retries, more replicas.
- Keep-alive connections closed by a draining pod (11 of 6,003 without retries) → retrying clients or an L7 proxy.
- Load balancers propagate slower than kube-proxy → longer `preStop` behind an ELB/Ingress.
- Non-backward-compatible migrations → expand/contract only; migrations run once per deploy as a sync hook.
- Database failover → Multi-AZ RDS fails over in about a minute; readiness takes pods out instead of restarting them.

## 4. Managed PostgreSQL in the cloud, in-cluster only for development

RDS per environment (Multi-AZ, 14-day backups and deletion protection in prod). The chart keeps an
in-cluster StatefulSet for local work and switches with `database.external.host`. RDS generates and
rotates the master password in Secrets Manager (`manage_master_user_password`), so it is never in
Terraform state; External Secrets syncs it with an IAM role scoped to those secret ARNs.

## 5. No static cloud credentials

GitHub Actions assumes a read-only `terraform plan` role through OIDC, limited to this repository's
pull requests and `main`. Images are signed keylessly (Sigstore, GitHub OIDC identity), so there is
no signing key to protect. Apply stays a human action.

## 6. SLOs with multi-window burn-rate alerts

99.5% availability and p95 < 250 ms on the user-facing route. Fast burn (14.4x over 1h and 5m)
pages, slow burn (6x over 6h and 30m) opens a ticket, following the SRE workbook. Rules are
unit-tested with promtool so a refactor can't silently stop an alert from firing.
*Not included:* Alertmanager routing, which depends on the on-call tooling in use.

## 7. Node baseline in Ansible, not only in an image

The same controls must be re-applied to running nodes and drift must surface as `changed`, which a
golden image alone can't give. The role is idempotent (second run `changed=0` in CI), rolls out in
25% batches and stops on the first failure. A hardened AMI would complement it for boot time.

## 8. Accepted risks (Trivy)

- EKS API endpoint is public, restricted to `api_allowed_cidrs`; fully private needs a VPN or bastion into the VPC.
- Node egress goes to the internet through NAT for image pulls; the next step is VPC endpoints (ECR, S3, STS, Secrets Manager) and an egress allow-list.

Both are recorded with reasons in `infrastructure/aws/.trivyignore.yaml`; any new HIGH/CRITICAL fails CI.

## Next

TLS and Ingress (AWS Load Balancer Controller + ACM), admission policy that only runs images signed
by this repository's CI, canary analysis (Argo Rollouts) gated on the SLOs, separate AWS accounts per
environment, a separate config repository, multi-cluster rollout in waves (ApplicationSet cluster
generator).
