# Local development environment

The same GitOps flow as production (Argo CD, one chart, `gitops/environments/*`), on a
[kind](https://kind.sigs.k8s.io/) cluster on a laptop. Used to develop the chart and pipeline, and
to run the rollout and failure drills against a real Kubernetes API before they run in a shared
cluster. Production runs on AWS: see [infrastructure/aws](../infrastructure/aws/README.md).

| Mode | Argo CD watches | Images | `make release / promote / rollback` |
|---|---|---|---|
| **github** (default) | the GitHub repo (`origin`) | GHCR, built only by CI | open a pull request, wait for CI, merge, wait for Argo CD |
| **local** (`make up GITOPS_MODE=local`) | an in-cluster git server mirroring your checkout | local registry `localhost:5001` | commit locally and push to the mirror |

## Prerequisites

| Tool | Tested with | Notes |
|---|---|---|
| Docker (Desktop or Engine) | 29.4 | give it **≥ 6 GB RAM** (8 GB comfortable) and 4 CPUs |
| kind | 0.33 | node image pinned to Kubernetes 1.35.1 |
| kubectl | 1.35 | |
| Helm | 4.1 (3.x also works) | charts are installed with `--repo`, no `helm repo add` needed |
| git, curl, openssl, make | any recent | scripts are bash 3.2 compatible (stock macOS) |
| [uv](https://docs.astral.sh/uv/) | 0.12 | tests/lint, and the version bump in `make release` (GitHub mode) |
| [gh](https://cli.github.com/) | 2.x | GitHub mode only: `make release/promote/rollback` open and merge pull requests |

GitHub mode also needs `gh auth login` and push rights to the repository for
`make release/promote/rollback`; Argo CD itself reads the public repo anonymously.

Free host ports: 8080, 8081, 3000, 8090, 8418 (cluster) and 5001 (registry). They bind to
`127.0.0.1` only. The running stack uses about 4 GB of memory and about 6 GB of disk for images.


## Quick start

```bash
make up        # cluster, platform, both environments from GitHub (~4 min measured; longer on first image pulls)
make up GITOPS_MODE=local   # same, but offline: in-cluster git mirror + local registry
make status    # desired state in git vs what Argo CD / Kubernetes report
make e2e       # 38 end-to-end checks against the running stack
```

**No push access to the repository (e.g. a fork)?** `make up` works as is (Argo CD only reads
the repo), but `make release/promote/rollback` and the rollout drills open pull requests. Use
`make up GITOPS_MODE=local`: same GitOps flow, with an in-cluster git mirror and a local registry,
nothing leaves your machine.

`make up` is idempotent; rerun it to converge after a failure. It:

1. checks prerequisites, Docker memory and free ports;
2. starts a local registry and a kind cluster wired to it, then creates the namespaces (`dev`/`prod`
   enforce the *restricted* Pod Security Standard);
3. generates per-environment DB credentials and the Grafana admin password as Kubernetes Secrets
   (never written to git);
4. installs Argo CD, Prometheus, Loki, Alloy, Grafana and metrics-server (pinned chart versions in
   `infrastructure/versions.env`, installed in parallel), plus the in-cluster git server in local
   mode;
5. checks that the image digests in `gitops/environments/*/image.yaml` can be pulled. In GitHub
   mode a missing image is an error (images come only from CI). In local mode it **builds the
   current commit once and commits the digest** (`deploy(bootstrap): ...`) so Argo CD still deploys
   from git;
6. registers the root Application (pointed at your `origin`, or at the mirror in local mode) and
   waits until both environments are *Synced* **and** *Healthy* at the desired commit, then
   smoke-tests them.

Only committed (and, in GitHub mode, pushed) changes are deployed: that's GitOps.

### Access

| What | URL | Credentials |
|---|---|---|
| App, prod | http://localhost:8080 | – |
| App, dev | http://localhost:8081 | – |
| Grafana | http://localhost:3000 → *Dashboards → Release Notes* | anonymous read-only; admin password printed by `make up` |
| Argo CD | http://localhost:8090 | `admin` / printed by `make up` |
| API docs | http://localhost:8080/api/docs | – |

### Using the API

```bash
curl -s -X POST localhost:8080/api/releases -H 'Content-Type: application/json' \
  -d '{"version":"2.4.0","description":"New export button; fixed login timeout"}'   # 201
curl -s 'localhost:8080/api/releases?limit=20'      # newest first
curl -s localhost:8080/version                       # {"version":"1.0.0","git_sha":...,"environment":"prod"}
```

A duplicate version returns `409`, invalid input `422`, and a database outage `503` with
`Retry-After`. Every response carries `X-Request-ID` and `X-App-Version`.


## Zero-downtime rollout

```bash
make demo-rollout            # or VERSION=1.2.0 make demo-rollout
```

1. Releases the next version to dev (build once) and waits for dev to be Healthy.
2. Starts the **traffic generator as a Job inside the cluster**, against
   `http://release-notes.prod.svc.cluster.local`. No port-forward, so it sees kube-proxy and
   endpoint behaviour as a real client would. By default it sends about 40 req/s with a new
   connection per request and a 5 s timeout, and classifies each request as `ok`, `http_error`,
   `timeout` or `conn_error`.
3. Promotes the same digest to prod, follows `kubectl rollout status` and Argo CD health, and waits
   until the old pods have drained and terminated.
4. Prints the generator's report (totals, failure breakdown, p50/p95/p99, and first/last time each
   version was seen) and **exits non-zero if any request failed**.

Measured: **6,004 requests, 0 failed** during 1.0.0 → 1.2.0 through the GitHub flow (see [test evidence](test-evidence.md)). The switch is visible in the UI's header
badge (version and git commit), `/version` and the `X-App-Version` header. All of these come from
build arguments baked into the image, so they always describe the running artifact.

You can also measure manually: run `make traffic ENV=prod DURATION=180` in one terminal and
`make release VERSION=x` / `make promote` / `make rollback ENV=prod` in another. Extra generator flags
(`--keepalive`, `--rps`, `--max-failures`, see `scripts/traffic/traffic.py`) go through the script, e.g.
`scripts/traffic.sh prod 180 --rps 80`.

What makes it work: `maxSurge: 1, maxUnavailable: 0`; readiness gates traffic and `minReadySeconds: 5`;
a `preStop` sleep of 5 s so endpoint removal propagates before shutdown; uvicorn drains in-flight
requests on SIGTERM for up to 20 s; `terminationGracePeriodSeconds: 35` > 5 + 20 (a chart test
enforces this); `progressDeadlineSeconds: 120` turns a stuck rollout into a visible failure.


## Failure scenarios

| Command | What happens | Measured |
|---|---|---|
| `make demo-broken-rollout` | deploys an image whose `/ready` always fails, under traffic | new pod never Ready, 4 old pods keep serving, `ProgressDeadlineExceeded`, Argo CD **Synced/Degraded**; auto `make rollback` → Healthy; **0 of 24,001** requests failed (whole drill incl. rollback) |
| `make demo-pod-kill` | `kubectl delete pod` on one prod pod, under traffic | replica restored; **0 of 2,400** failed |
| `CRASH=1 make demo-pod-kill` | SIGKILL of the app process (no preStop, no drain) | kubelet restarts the container; **4–8 of ~1,800** failed (connection refused, a few ms window) |
| `make demo-db-restart` | deletes the Postgres pod, under traffic | same PVC re-attached, data intact, back in about 2–3 s, no API restarts (liveness ignores the DB); **48–80 of ~3,600** got `503`. Postgres is a single point of failure |
| `make rollback ENV=prod` | GitOps rollback under traffic | about 35 s to Healthy; **0 of 4,000** failed |
| `scripts/traffic.sh prod 150 --keepalive --max-failures 1000000` during a rollout | persistent connections, no client retry | **11 of 6,003** failed (`RemoteDisconnected` when a draining pod closes idle connections); see [DECISIONS.md](../DECISIONS.md) |

The demos only act on the local kind cluster: `scripts/lib.sh` pins every kubectl call to
`--context kind-release-notes`.


## Clean up

```bash
make down    # deletes the kind cluster: ALL data (both Postgres PVCs, metrics, logs, git mirror) is gone
make clean   # also removes the local registry container + its volume and the git remote
```


## Troubleshooting

| Symptom | Fix |
|---|---|
| `Host ports already in use` | stop whatever uses 8080/8081/3000/8090/8418, or `make down` an old cluster |
| a platform chart failed | `make up` again; logs are in `.local/logs/helm-<name>.log` |
| app stuck `OutOfSync`/`Progressing` | `make status`; `kubectl -n argocd get application release-notes-prod -o yaml`; check the migration Job logs: `kubectl -n prod logs job/release-notes-migrate` |
| changes not deployed | GitHub mode: they must be merged on `main` (`make status` shows the synced commit); local mode: commit them and rerun `make up` (pushes HEAD to the mirror) |
| `make up` says an image can't be pulled | GitHub mode uses CI-built images only: check the CI run on `main` and that the GHCR package is public, or use `make up GITOPS_MODE=local` |
| pods `ImagePullBackOff` after `make clean` | the registry was wiped; `make up` rebuilds and records new digests |
| Docker out of memory | raise Docker's memory to 6–8 GB |
