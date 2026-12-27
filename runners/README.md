# GitHub Actions runners

Self-hosted runners on the homelab cluster, built on actions-runner-controller
(ARC). A job gets a fresh pod and the pod is deleted when the job ends. Idle
runners cost nothing.

## Use them in a workflow

```yaml
runs-on: ${{ vars.RUNNER || 'homelab' }}
```

`homelab` is the label every runner set carries, except the sets that only build
images, which carry `homelab-image`. To send a repository back to
cloud runners without a code change, set the repository variable `RUNNER`
(Settings → Secrets and variables → Actions → Variables), for example
`RUNNER=ubuntu-latest` or `RUNNER=ubicloud-standard-8`. Delete the variable to
come back to the homelab.

The runners have **no Docker**. Docker-in-Docker needs a privileged container,
which would give any CI job root on the node. A job cannot use `docker run`,
`services:` or `container:`. It can build an image, see below.

## Build images

`infra/51-image-builder/` runs BuildKit in rootless mode. A job on a runner
sends its build there with the Docker client that the runner image has:

```yaml
# runs-on: homelab-image
- uses: docker/setup-buildx-action@v3
  with:
    driver: remote
    endpoint: tcp://image-builder.image-builder.svc:1234
```

The job logs in to the registry with its own `GITHUB_TOKEN`, so the builder
holds no secret. Only the runner sets named in
`infra/51-image-builder/networkpolicy.yaml` reach the builder.

A build step could take over the builder, and with it a later image. So the
checks of a repository never share a set with its image job. To let another
repository build, add a set like `runners/sets/arozhdan-pockets2-image.yaml`
with the label `homelab-image`, and name it in the network policy.

## Add a repository

**Organization `opside-cloud`:** nothing to do. The `opside-cloud` set serves
every repository in the organization.

**Personal repository (`Arozhdan/<repo>`):** GitHub only allows runners per
repository on a personal account, so each repository needs its own set. Add
`runners/sets/arozhdan-<repo>.yaml`:

```yaml
runnerScaleSetName: arozhdan-<repo>
githubConfigUrl: https://github.com/Arozhdan/<repo>
githubConfigSecret: arc-app-arozhdan
```

Commit and push. Argo CD creates the Application `runners-arozhdan-<repo>`.
The GitHub App `homelab-runners-arozhdan` is installed on all personal
repositories, so no new credentials are needed.

**Another organization:** create a GitHub App in that organization (below),
add its credentials to `secrets/arc-runners/github-apps.enc.yaml` as a new
`arc-app-<org>` entry, and add `runners/sets/<org>.yaml` with
`githubConfigUrl: https://github.com/<org>`.

Any value from `runners/defaults.yaml` can be overridden in a set file, for
example `maxRunners: 4`.

## Limits

| Where | Limit |
|---|---|
| `runners/defaults.yaml` | one job: 2 CPU, 4 GiB, 20 GiB disk (requests equal limits); at most 2 jobs per set, 3 for `arozhdan-pockets2`, 1 for `arozhdan-pockets2-image`, 4 for `opside-cloud` |
| `infra/50-runners/limitrange.yaml` | defaults for any container without its own values; at most 4 CPU, 8 GiB per container |
| `infra/50-runners/resourcequota.yaml` | all runners together: 8 CPU, 16 GiB, 80 GiB disk (4 jobs at once) |
| `infra/51-image-builder/deployment.yaml` | the image builder, on top of that quota: 2 CPU, 4 GiB, 40 GiB disk |

Runners and builder together may use at most 10 CPU, 20 GiB and 120 GiB disk.

A job over the total waits in GitHub's queue until a slot frees up. The
rest of the host, 6 CPU / 10 GiB while an image is built, stays for the node
and the other workloads.

Requests equal limits on purpose: the scheduler only counts requests, and
requests below real use let it overpack the node. The pod also sets
`NODE_OPTIONS`, `UV_THREADPOOL_SIZE` and `VITEST_MAX_*`, because Node, Vitest
and friends read the host's 16 CPUs, not the container's 2. Repositories should
also cap workers in their own test config.

## Layout

| Path | What |
|---|---|
| `infra/35-arc-controller/` | ARC controller (namespace `arc-systems`) |
| `infra/50-runners/` | namespace `runners` with the resource caps, and what the pockets2 jobs may reach |
| `infra/51-image-builder/` | BuildKit, which builds images for the jobs |
| `runners/defaults.yaml` | Helm values shared by every set |
| `runners/sets/*.yaml` | one runner set per file |
| `clusters/homelab-staging/appset-runners.yaml` | turns each set file into an Argo CD Application |
| `secrets/arc-runners/github-apps.enc.yaml` | GitHub App credentials, one Kubernetes Secret per App |

The controller and runner chart versions must match: `infra/35-arc-controller/kustomization.yaml`
and `targetRevision` in `appset-runners.yaml`.

## GitHub Apps

| App | Owner | Permissions | Used by |
|---|---|---|---|
| `homelab-runners-opside` | opside-cloud | Organization: Self-hosted runners (read and write) | `arc-app-opside-cloud` |
| `homelab-runners-arozhdan` | Arozhdan | Repository: Administration (read and write) | `arc-app-arozhdan` |

Both have their webhook turned off and are installed on all repositories.
To create one for a new owner: Settings → Developer settings → GitHub Apps →
New GitHub App, with the permissions above. Then generate a private key and
install the App. The Secret needs `github_app_id`,
`github_app_installation_id` and `github_app_private_key`.

## Check that it works

```bash
kubectl -n argocd get app | grep runners-
kubectl -n arc-systems get pods          # one listener pod per set
kubectl -n runners get pods              # job pods while jobs run
kubectl -n runners describe resourcequota runners-total
```

A listener that restarts in a loop usually means wrong App credentials or a
repository that no longer exists: `kubectl -n arc-systems logs <listener-pod>`.

## Node protection (host config, not in Git)

k3s reads `/etc/rancher/k3s/config.yaml.d/60-runner-headroom.yaml` (root-only,
added 2026-12-16 for issue #2). It reserves 1 CPU, 2 GiB memory and 4 GiB disk
for k3s and the OS, and evicts pods before the node runs out:

```yaml
kubelet-arg:
  - "kube-reserved=cpu=500m,memory=1Gi,ephemeral-storage=2Gi"
  - "system-reserved=cpu=500m,memory=1Gi,ephemeral-storage=2Gi"
  - "eviction-hard=memory.available<1Gi,nodefs.available<10%"
  - "eviction-minimum-reclaim=memory.available=500Mi"
```

Allocatable after the change: 15 CPU, about 27.9 GiB. Recreate this file when
rebuilding the host, then `sudo systemctl restart k3s`.
