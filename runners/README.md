# GitHub Actions runners

Self-hosted runners on the homelab cluster, built on actions-runner-controller
(ARC). A job gets a fresh pod and the pod is deleted when the job ends. Idle
runners cost nothing.

## Use them in a workflow

```yaml
runs-on: ${{ vars.RUNNER || 'homelab' }}
```

`homelab` is the label every runner set carries. To send a repository back to
cloud runners without a code change, set the repository variable `RUNNER`
(Settings → Secrets and variables → Actions → Variables), for example
`RUNNER=ubuntu-latest` or `RUNNER=ubicloud-standard-8`. Delete the variable to
come back to the homelab.

Jobs can use Docker (`docker build`, `services:`, `container:`): every runner
pod has a Docker-in-Docker sidecar.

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
| `runners/defaults.yaml` | runner container: 3 GiB, 4 CPU; at most 2 jobs per set |
| `infra/50-runners/limitrange.yaml` | Docker container: 2 GiB, 2 CPU |
| `infra/50-runners/resourcequota.yaml` | all runners together: 15 GiB, 12 CPU (3 jobs at once) |

A job over the total waits in GitHub's queue until a slot frees up.

## Layout

| Path | What |
|---|---|
| `infra/35-arc-controller/` | ARC controller (namespace `arc-systems`) |
| `infra/50-runners/` | namespace `runners` with the resource caps |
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
