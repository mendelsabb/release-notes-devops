# Test evidence

Everything below was executed on **2026-10-20 and 21** with Docker 29.4, kind 0.33 (Kubernetes 1.35.1),
Helm 4.1.1 and Argo CD 3.5 (chart 10.10.5), within the resources listed in the README. Unless noted, the numbers come from the final run in a **fresh clone**
after `make clean` (no cluster, no registry). Earlier runs during
development gave the same results within the ranges shown.

Two sets of demo runs are recorded: the first full run in local mode (next sections) and the later
runs through the GitHub flow ([GitHub mode](#github-mode-applicationset--argo-cd-watching-github)).
The README and DECISIONS quote the GitHub-mode numbers.

## Static checks and tests

| Check | Command | Result |
|---|---|---|
| Lint | `make lint` (ruff check + format, shellcheck) | clean |
| Dockerfile lint | `hadolint` 2.12 | clean |
| Workflow lint | `actionlint` 1.7.7 on `.github/workflows/*` | clean |
| Unit tests | `pytest tests/unit` | 33 passed |
| Integration tests (Postgres 17, Alembic) | `pytest tests/integration` | 9 passed |
| Chart policy tests | `pytest tests/chart` | 22 passed |
| **Total** | `make test` | **64 passed, 0 failed, 0 skipped** |
| Manifests | `make validate` (helm lint --strict, template dev+prod, kubeconform -strict incl. Argo CD CRDs) | 29 resources valid, 0 skipped |
| Misconfiguration scan | Trivy 0.67 `config` on rendered manifests + Dockerfile | 0 HIGH/CRITICAL |
| Image vulnerabilities | Trivy 0.67 `image`, fixable HIGH/CRITICAL | 0 (after replacing `psycopg[binary]`, see below) |
| CI shell logic | CI's smoke-test step, digest commit, promote/rollback PR preparation (`GITOPS_ONLY=1`) executed locally under bash | all passed |

## Bootstrap

| Run | Result |
|---|---|
| `make up` from nothing (fresh clone, registry and cluster deleted) | Synced/Healthy dev and prod in **3 min 30 s**; built the image once and committed `deploy(bootstrap): dev prod -> release-notes 1.0.0` |
| `make up` re-run on an existing cluster | converges without changes (idempotent) |
| `make e2e` | **38/38 checks passed**: UI, create/list/409/422 in both envs, `/version` = git, running digest = git, Argo CD Synced/Healthy at the GitOps repo HEAD, PVCs bound, headless DB Service, pod hardening, Prometheus `up`/counters/histograms/build info/kube-state-metrics/p95, Loki logs by env/pod/level (and no DEBUG in prod), Grafana dashboard + both data sources healthy |
| UI in a real browser | headless Chrome rendered the page; JS loaded the version badge (`v1.0.0 · <sha>`, `DEV`) and the release history |
| NetworkPolicy | pod without the API labels → `TimeoutError` to Postgres; pod with them → connected |
| Pod Security | `dev`/`prod` enforce `restricted`; app, Postgres, migration Job and traffic Job all admitted |

## Rollouts, rollback and failures: local mode (in-cluster traffic, ~40 req/s, new connection per request)

| Scenario | Requests | Failed | Notes |
|---|---|---|---|
| `make demo-rollout` 1.0.0 → 1.1.0 (prod, 4 pods via HPA) | 6,002 | **0** | 1.0.0 last seen at 46.4 s, 1.1.0 first seen at 23.6 s; p95 23 ms, max 79 ms |
| `make rollback ENV=prod` under traffic | 4,000 | **0** | one-file commit; Healthy and serving the old version about 35 s after the commit |
| `make demo-broken-rollout` | 9,599 | **0** | new pod never Ready; 4/4 old pods available; `ProgressDeadlineExceeded`; Argo CD `Synced/Degraded`; rollback restored Healthy |
| `make demo-pod-kill` (graceful delete) | 2,400 | **0** | replica replaced |
| `CRASH=1 make demo-pod-kill` (SIGKILL) | 1,801–1,803 | 4–8 | `ConnectionRefused` within a few ms of the kill, until kube-proxy/kubelet react. Expected: no drain on a crash |
| `make demo-db-restart` | 3,600 | 48–80 | HTTP 503 for about 2–3 s while Postgres restarts; same PVC, marker row intact, 0 API restarts. Expected: single DB instance |
| Rollout with `--keepalive` clients (no client retry) | 6,003 | 11 | `RemoteDisconnected`: uvicorn closes idle keep-alive connections on shutdown. Browsers and most HTTP clients retry idempotent requests in this case; Python's `http.client` does not. See DECISIONS.md |

The traffic generator is the source of truth for these numbers. It runs as a Job in the target
namespace and calls the Service DNS name, so refused connections and timeouts that never reach a
pod are counted too.

## Defects found by running the system (and fixed)

1. `alembic` CLI could not import `app` in the container → `prepend_sys_path` in `alembic.ini`.
2. Sync-wave deadlock: the HPA (wave 0) was Degraded until its Deployment (wave 2) existed, so the
   sync never progressed → HPA/PDB moved to wave 3.
3. A retrying Argo CD sync keeps its original revision, so a fix or rollback commit waited behind it.
   Fixed with faster failure (2 retries, Job `backoffLimit: 2`); the scripts also terminate a
   running sync that is pinned to an older revision.
4. `psycopg[binary]` vendors libpq/OpenSSL/pcre2 from AlmaLinux 8 (Trivy: 3 CRITICAL, 5 HIGH),
   which OS updates never patch → the image uses Debian's `libpq5`; the binary wheel is dev-only.
5. bash 3.2 (stock macOS) fails on empty arrays under `set -u` → portable expansion.
6. `*.env` in `.gitignore` silently excluded `infrastructure/versions.env`; caught only by the
   fresh-clone test.
7. Version checks right after a rollout could hit a pod still in its preStop window → scripts poll
   until the Service converges.
8. Postgres `preStop: pg_ctl stop` was redundant: containerd honours the image's `STOPSIGNAL SIGINT`
   (verified: "received fast shutdown request").
9. Two CI publish jobs racing on `main` (found on the first real release): the second one's
   `git pull --rebase` of its `dev/image.yaml` edit always conflicted, and the retry loop hid the
   error, so the job was green but dev never got 1.1.0 → `scripts/ci-deploy-dev.sh` re-applies the
   change on the latest main, skips builds that are older than the newest code, and fails loudly.

## GitHub Actions (github.com/mendelsabb/release-notes-devops)

| Step | Result |
|---|---|
| First push run | lint failed: the runner's older shellcheck reports SC2317/SC2015 where the local version didn't → fixed |
| CI on `main` ([run](https://github.com/mendelsabb/release-notes-devops/actions/runs/39455835943)) | lint, test (Postgres service), validate, build (smoke + Trivy) and publish all green, 3 min 41 s |
| publish | multi-arch image (amd64 + arm64, SBOM + provenance) at `ghcr.io/mendelsabb/release-notes@sha256:2139c4f2…`; anonymous pull works (public package) |
| Digest commit | `github-actions[bot]: deploy(dev): release-notes 1.0.0 (2139c4f2e75b) [ci]` on `main`; it did **not** trigger another CI run |
| Local dev from GHCR | `git pull` + push to the in-cluster mirror → Argo CD deployed the GHCR digest; `/version` reports the CI-built commit |
| GitOps change: promote ([run](https://github.com/mendelsabb/release-notes-devops/actions/runs/39456505149)) | opened PR #1 changing only `gitops/environments/prod/image.yaml` to dev's digest |
| Merge PR #1 → prod | Argo CD rolled prod to the GHCR image under traffic: **0 of 3,601 requests failed** |

Observed limitation: a pull request opened with `GITHUB_TOKEN` gets a CI run with no jobs (GitHub does
not run workflows for events created by `GITHUB_TOKEN`), so the promotion PR shows a failed/empty
check. The change it carries (one digest) was already built and tested on `main`. A GitHub App token
would give these PRs real CI.

## GitHub mode: ApplicationSet + Argo CD watching GitHub

After switching to a root app + ApplicationSet and pointing Argo CD at the GitHub repository:

| Step | Result |
|---|---|
| Migration of the running cluster to the ApplicationSet | old Applications deleted (no finalizers), the ApplicationSet adopted the workloads: same pods, 0 restarts |
| Continuous delivery to dev | CI's `deploy(dev)` commit on `main` was synced by Argo CD from GitHub about 50 s later, with no local action |
| Publish race (two runs on main) | the older run logged "main already has newer code … Skipping", the newer one deployed 1.1.0 |
| `make demo-rollout` (PR #4 release 1.2.0 → CI → dev; PR #5 promote) | prod 1.0.0 → 1.2.0 under traffic: **0 of 6,004 requests failed**; 1.0.0 last seen at 38 s, 1.2.0 first seen at 28 s |
| `make demo-broken-rollout` (CI fault image, PR #6 to prod, PR #7 rollback) | new pod never Ready, ProgressDeadlineExceeded, Argo CD `Synced/Degraded`, rollback Healthy: **0 of 24,001 requests failed** over 10 min |
| `make e2e` in GitHub mode | 38/38 |
| Add an environment (runbook, PR #8) | `staging` folder + namespace + AppProject entry → ApplicationSet created `release-notes-staging`, Synced/Healthy in about 50 s, API and its own DB working |
| Clean cluster, fresh clone from GitHub, only `make up` (final check before submitting) | Synced/Healthy and serving in **5 min 26 s**, while CI pushed a `deploy(dev)` commit mid-bootstrap; `make e2e` **38/38**. The first attempt found two bugs that only show up when `main` moves during a run (`make up` waiting for an outdated commit; `make e2e` reading the local checkout); both fixed |
| Remove an environment (runbook, PR #9) | Application deleted in about 10 s, workloads kept (preserveResourcesOnDeletion) until `kubectl delete namespace staging` |

## Offline GitOps mode (local mirror, final check)

The three commands at the top of the README, run from a fresh clone of GitHub on a clean cluster:

| Step | Result |
|---|---|
| `make up GITOPS_MODE=local` | Synced/Healthy and serving in 6 min 06 s |
| `make demo-rollout` | 1.2.0 → 1.3.0 built locally, promoted under traffic: **0 of 6,000 requests failed** |
| `make rollback ENV=prod` | back to 1.2.0 and serving it in 35 s |
| `make e2e` | 38/38 |

Everything in the original scope has now been run in both modes; nothing in it is left unverified.


## Platform additions (2026-11-30)

Run on macOS with Docker 29.4, Terraform 1.5.7, ansible-core 2.21.6, ansible-lint 26.11.1,
promtool 3.5.0 (container), Trivy 0.67.2 (container), kubeconform 0.7.0 (container), all through
`make check-all` from a clean `.local/`.

| Check | Command | Result |
|---|---|---|
| Lint | `make lint` | clean (ruff, shellcheck incl. the new scripts) |
| Tests | `make test` | **69 passed** (35 unit, 9 integration, 25 chart): +2 unit for `DATABASE_SSLMODE`, +3 chart for the external-database mode |
| Manifests | `make validate` | 29 resources valid (local stack unchanged) |
| SLO rules | `make rules` | `promtool check rules`: 6 recording + 4 alerting rules valid; `promtool test rules`: **5/5 scenarios pass** (healthy, fast burn pages, `/health` errors ignored, zero replicas pages, recording arithmetic) |
| Ansible baseline | `make ansible-test` | ansible-lint **production profile: 0 failures**; first run on a fresh `rockylinux/rockylinux:9` container `changed=14 failed=0` with every assertion passing (`sshd -T`, `visudo -c`, wheel membership, legacy packages absent, file modes); **second run `changed=0 failed=0`** (idempotent) |
| AWS stack | `make validate-aws` | `terraform fmt -check` and `validate` pass; Trivy config scan of the Terraform including module internals: **0 unaccepted HIGH/CRITICAL** (2 accepted with reasons: EKS public endpoint limited to `api_allowed_cidrs`, node egress via NAT); bootstrap chart 7 objects + app chart with AWS parameters: **19 resources valid** against Kubernetes 1.33 + Argo CD and External Secrets CRD schemas |
| Workflow | actionlint 1.7.7 | clean after adding the `platform` job and keyless cosign signing |

**Full stack re-run with the additions** (`make up GITOPS_MODE=local` from a fresh kind cluster, then
`make e2e`): both environments Synced/Healthy and serving 1.2.0; **39/39 checks passed**, including
the new one that the 4 SLO alerting rules are loaded in Prometheus (proves the second values file
reaches the chart through `helm_install`). A 180 s traffic run against prod right after: **7,200
requests, 0 failed**, p95 26.2 ms (screenshot: `docs/grafana-dashboard.jpg`). Grafana was mapped to
host port 3333 for this run only because 3000 was taken on the machine.

**On GitHub Actions** (PR #10 and the merge to `main`, 2026-11-30): every job green, including the
new `platform` job (SLO rules, Ansible on Rocky 9, AWS validation) and, on `main`, publish with the
first keyless cosign signature and its verification:
[PR run](https://github.com/mendelsabb/release-notes-devops/actions/runs/46428202904) ·
[main run](https://github.com/mendelsabb/release-notes-devops/actions/runs/46429455344).
The PR's first run was blocked by the Trivy image gate (4 HIGH Debian CVEs published after the base
image was built: apt, zlib, zstd); fixed by moving to Python 3.12.16-slim and applying Debian security
updates at build time.

**Not executed:** `terraform apply` (no AWS account is used by this repository; see
`infrastructure/aws/README.md` for the apply/destroy procedure and cost) and the cosign signing
step, which runs only on GitHub Actions for pushes to `main`.

Defects found while adding these:
1. The role assumed `/etc/sysctl.d` and similar drop-in directories exist; the minimal Rocky image
   has none. The role now creates them (a real RHEL install would not have caught this).
2. ansible-lint needs the role's collections installed before it can resolve
   `ansible.posix.authorized_key`; the test script now installs `requirements.yml` first.
