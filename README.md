# Release Notes Platform

[![CI](https://github.com/mendelsabb/release-notes-devops/actions/workflows/ci.yml/badge.svg)](https://github.com/mendelsabb/release-notes-devops/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

GitOps delivery platform for a containerised Python service on Kubernetes: infrastructure as code
for AWS (EKS, RDS, Secrets Manager), Argo CD with one Helm chart for every environment, signed
images, zero-downtime rollouts, SLO-based alerting, and an Ansible-enforced OS baseline for the
nodes.

The workload is intentionally small (a service that records what shipped in each release, backed by
PostgreSQL) so the platform around it is what you read: how it is built, shipped, secured, observed
and rolled back.

![Grafana: prod at ~40 req/s, 4 replicas, 0% 5xx, p95 ~25 ms, pods per version](docs/grafana-dashboard.jpg)

| Area | What is here |
|---|---|
| Infrastructure as code | Terraform for a 3-AZ VPC, EKS (private nodes, IMDSv2, KMS-encrypted secrets, access entries), one RDS PostgreSQL per environment, External Secrets, Argo CD, Prometheus, GitHub OIDC, AWS Budgets |
| GitOps | Argo CD ApplicationSet, one chart for every environment, environments are folders, promotion and rollback are pull requests that move an image digest |
| CI/CD and supply chain | lint, 69 tests, manifest and IaC validation, Trivy, multi-arch build with SBOM and provenance, keyless cosign signature, digest commit |
| Reliability | surge-only rollouts, DB-aware readiness, graceful drain; 0 failed requests across rollouts, a failed release and its rollback under load |
| Observability | Prometheus, Grafana, Loki/Alloy; 99.5% availability and p95 latency SLOs with multi-window burn-rate alerts |
| Security | restricted Pod Security, read-only rootfs, non-root, NetworkPolicy, secrets only from Secrets Manager, no static cloud credentials, pinned images and actions |
| Configuration management | Ansible role enforcing an OS baseline (SSH, sudo, auditd, kernel, journald, security updates) on RHEL 9 nodes, idempotence-tested |

## Architecture

```mermaid
flowchart LR
  dev((Engineer)) -- "pull request" --> gh[("GitHub<br/>app + chart + gitops/")]
  gh -- "CI: test, scan, build,<br/>sign, commit dev digest" --> ghcr[("GHCR<br/>signed images")]
  subgraph aws["AWS account (Terraform)"]
    subgraph vpc["VPC, 3 AZs"]
      subgraph eks["EKS, private nodes"]
        argo[Argo CD] --> devns["dev namespace"]
        argo --> prodns["prod namespace<br/>HPA 2-4, PDB"]
        eso[External Secrets] --> devns & prodns
        prom[Prometheus<br/>SLO rules] -.-> devns & prodns
      end
      rds1[("RDS dev")]
      rds2[("RDS prod<br/>Multi-AZ")]
    end
    sm[(Secrets Manager)]
  end
  gh -- "polled" --> argo
  ghcr -. "image by digest" .-> devns & prodns
  devns --> rds1
  prodns --> rds2
  sm --> eso
```

- **Infrastructure** is one Terraform stack in [`infrastructure/aws`](infrastructure/aws/README.md):
  network, cluster, databases, IAM, and the in-cluster platform (Argo CD, External Secrets,
  Prometheus). It hands the cluster to Argo CD once; after that every change is a Git commit.
- **Workloads** are one Helm chart ([`helm/release-notes`](helm/release-notes)) rendered per
  environment from [`gitops/environments/<env>/`](gitops/environments): `values.yaml` for
  configuration and `image.yaml` for the image digest, the only file automation changes.
- **Databases** are managed RDS instances. The chart switches from the in-cluster PostgreSQL used in
  development to RDS with `database.external.host`; credentials are the RDS-managed secret synced by
  External Secrets, so no password exists in Git, CI or Terraform state.

## Delivery

```text
PR ──► CI (lint, test, validate IaC + manifests, scan) ──► merge to main
                                                              │
         build once, push to GHCR, sign (cosign, keyless) ◄───┘
                                │
           commit digest to gitops/environments/dev/image.yaml ──► Argo CD deploys dev
                                │
   promotion PR copies the same digest to prod/image.yaml ──► Argo CD deploys prod
   rollback PR restores the previous digest            ──► Argo CD deploys prod
```

- **Build once, deploy many.** The artifact promoted to prod is byte-for-byte the one tested in dev.
- **CI never touches a cluster.** It publishes and commits; Argo CD pulls. A compromised CI runner
  cannot deploy anything that isn't reviewed in Git.
- **Environments are folders, not branches.** Adding one is a folder plus its namespace in the
  AppProject.
- Promote and rollback are scripted ([`scripts/promote.sh`](scripts/promote.sh),
  [`scripts/rollback.sh`](scripts/rollback.sh)) and available as a workflow
  ([`gitops-change.yml`](.github/workflows/gitops-change.yml)) that opens the pull request.

**Pipeline** ([`ci.yml`](.github/workflows/ci.yml)), every action pinned to a commit SHA:

| Stage | Checks |
|---|---|
| lint | ruff, shellcheck, hadolint, actionlint |
| test | unit, integration against PostgreSQL with real Alembic migrations, Helm chart policy tests |
| validate | helm lint/template per environment, kubeconform (Kubernetes + Argo CD CRDs), Trivy config scan |
| platform | promtool SLO rule tests, Ansible baseline applied twice to Rocky Linux 9, Terraform fmt/validate + Trivy, AWS manifests with kubeconform |
| build | image build, smoke test (non-root, read-only rootfs, `/version`, migrations present), Trivy image scan |
| publish (main) | multi-arch push with SBOM and provenance, keyless cosign signature + verification, dev digest commit |

## Reliability

Rollouts are `maxSurge: 1, maxUnavailable: 0` with a readiness probe that checks the database,
`minReadySeconds`, a `preStop` delay so endpoint removal propagates, graceful drain of in-flight
requests, and a termination grace period the chart tests enforce to be longer than both. Schema
migrations run once per deploy as an Argo CD sync hook and are expand/contract, so the previous
image keeps working during and after a rollout.

Load tests with an in-cluster traffic generator (new connection per request, so kube-proxy and
endpoint propagation are part of the measurement):

| Scenario | Requests | Failed |
|---|---|---|
| rolling release 1.0.0 → 1.1.0 (prod, 4 pods) | 6,004 | **0** |
| release that never becomes Ready, then rollback | 24,001 | **0** |
| graceful pod deletion | 2,400 | **0** |
| GitOps rollback under load | 4,000 | **0** |
| steady state, 180 s at ~40 req/s | 7,200 | **0** (p95 26 ms) |

What still causes errors and how it is handled (crashes skip the drain, keep-alive connections,
load balancer propagation, database failover) is in [DECISIONS.md](DECISIONS.md). Full results:
[docs/test-evidence.md](docs/test-evidence.md).

## Observability and SLOs

Prometheus scrapes the service through pod annotations; Alloy ships JSON logs to Loki with the
level as a label; Grafana is provisioned with both data sources and the dashboard above.

| SLO | Target | Alert |
|---|---|---|
| Availability of `/api/releases` (non-5xx) | 99.5% over 30 days | **page** at 14.4x burn (1h and 5m windows), **ticket** at 6x burn (6h and 30m) |
| Latency | p95 < 250 ms | ticket after 10 min above target |
| Capacity | at least one Ready pod | page after 2 min with zero available replicas |

Rules: [`infrastructure/monitoring/prometheus-slo-values.yaml`](infrastructure/monitoring/prometheus-slo-values.yaml),
unit-tested with promtool in [`tests/monitoring`](tests/monitoring). Probes and `/metrics` are
excluded from the SLI so an idle, healthy pod can't mask user-facing errors.

## Security

- Pods: restricted Pod Security Standard, non-root UID, read-only root filesystem, all capabilities
  dropped, no service-account token, CPU/memory limits; enforced by chart tests.
- Network: PostgreSQL reachable only from the API and migration pods (NetworkPolicy in-cluster,
  security group from the node group on AWS); RDS rejects non-TLS connections.
- Secrets: never in Git or Terraform state. RDS manages and rotates the master password; External
  Secrets reads only those secrets through a scoped IAM role.
- Cloud access: GitHub Actions gets short-lived credentials through OIDC for `terraform plan`; no
  access keys exist. EKS API restricted to known CIDRs, nodes are private, IMDSv2 only.
- Supply chain: images pinned by digest, signed keylessly with cosign, scanned with Trivy; actions
  pinned to commit SHAs; Terraform scanned with Trivy, accepted findings documented with reasons.

## Node OS baseline

[`ansible/roles/node_baseline`](ansible/roles/node_baseline) enforces the operating-system baseline
on RHEL 9 family nodes: key-only SSH through a validated `sshd_config.d` drop-in, wheel-only sudo
with logging, auditd rules for identity, privilege and SSH changes, kernel hardening sysctls,
blacklisted unused filesystems, a persistent size-capped journal, and automatic security-only
updates. [`ansible/site.yml`](ansible/site.yml) rolls it out in 25% batches and stops on the first
failure. Every control is a variable, so an exception is visible in review. CI applies it to a
fresh Rocky Linux 9 host twice and fails unless the second run reports `changed=0`.

## Repository layout

```text
app/                         FastAPI service, Alembic migrations in alembic/
helm/release-notes/          the chart (API, migration Job, HPA/PDB, NetworkPolicy, optional in-cluster Postgres)
gitops/                      Argo CD AppProject + ApplicationSet, one folder per environment
infrastructure/aws/          Terraform (VPC, EKS, RDS, IAM, platform) + bootstrap chart
infrastructure/monitoring/   Prometheus, Grafana, Loki, Alloy values; SLO rules; dashboard
ansible/                     node_baseline role, site.yml, inventories
tests/                       unit, integration, chart policy, promtool
scripts/                     promote / rollback / release, validation, traffic generator
.github/workflows/           ci.yml, gitops-change.yml
docs/                        local development, operations runbook, test evidence, architecture diagram
```

## Working on it

```bash
make check-all     # everything CI runs, locally: lint, tests, manifests, SLO rules, Ansible, Terraform
```

A full copy of the platform runs on a local kind cluster for development and for the rollout and
failure drills: [docs/local-development.md](docs/local-development.md). Day-2 tasks (new
environment, schema change, troubleshooting) are in [docs/operations.md](docs/operations.md).
Design decisions and trade-offs: [DECISIONS.md](DECISIONS.md).

**Status:** the AWS stack is deployment-ready (validated, plan-able, security-scanned) and is not
running in a live account; the delivery pipeline, rollout behaviour and SLO rules are exercised on
every change and in the local cluster.
