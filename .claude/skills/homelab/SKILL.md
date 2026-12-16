---
name: homelab
description: The owner's homelab k3s cluster and its GitOps repo (~/environment, github.com/Arozhdan/environment). Use when deploying or removing an app, adding, rotating or reading a secret, setting up GitHub Actions runners for a repo, or debugging anything on *.stagy.dev or in the cluster.
---

# Homelab

One machine (`homelab`, 16 CPU, 30 GiB) runs k3s. The repo `~/environment` is the cluster: Argo CD syncs `main` every few minutes. A change is a branch, a PR, green CI, a merge. `kubectl` is for reading and for the emergency fixes listed under Gotchas; anything applied by hand drifts back or gets lost.

Read `~/environment/README.md` for the layout before changing anything. The owner rarely touches this and will not remember the process: explain each step in plain words as you go.

## Secrets

Secrets are SOPS-encrypted `SopsSecret` files under `secrets/<app>/`. The age key is `~/.config/sops/age/keys.txt`. Argo CD syncs `secret-<app>`, and sops-secrets-operator turns it into a Kubernetes Secret.

Secret **values** travel from the owner's keyboard into sops, never through you. You never ask for a value in chat, and you never print one (`sops -d`, `kubectl get secret -o yaml` and `last-applied-configuration` annotations all show values). If the owner pastes one anyway, warn them that it has left the machine and should be rotated.

To add or rotate a value:

1. Run `scripts/secret.sh list <app>` to see which Secrets and key names exist.
2. Open a Rex pane for the owner to type into (load the `rex` skill):
   `rex run --split=below --ratio 30 -- bash -c 'cd ~/environment && scripts/secret.sh set <app> <KEY>; read -p "Enter to close"'`
   Add `--secret NAME` when the app has several Secrets, `--from-file PATH` for PEM keys or JSON.
3. Wait until `git status` shows the changed `secrets/<app>/` file, then commit, PR, merge.
4. Done when `kubectl -n <ns> get sopssecret` shows `Healthy` and the Secret's `resourceVersion` changed. Pods read env only at start: bump the app's `<app>/runtime-revision` pod annotation (see `apps/box/deployment.yaml`) in the same PR, or restart the Deployment.

`scripts/secret.sh --help` covers creating a new app's secret folder and removing keys.

## Deploying an app

Copy `apps/box/` as the template (drop what an app does not need: the Gotenberg deployment, the sites ingress, the init container): namespace with `restricted` pod security, Deployment, Service, Ingress on `<name>.stagy.dev` with no `tls` section, NetworkPolicy. Cloudflare terminates TLS and the tunnel already routes `*.stagy.dev` to ingress-nginx over HTTP, so DNS, certificates and cloudflared need no change. Images are pinned by digest. Removing `apps/<name>/` deletes the app, its namespace and its volumes (no backup).

Done when `kubectl -n argocd get app app-<name>` is `Synced Healthy` and the URL answers.

## Runners

`runners/README.md` is the runbook: adding a repository, limits, the two GitHub Apps. Workflows use `runs-on: ${{ vars.RUNNER || 'homelab' }}`. The runners have no Docker, so jobs that build or run images stay on `ubuntu-latest`.

## Gotchas

- **Argo lags on new folders.** A new `infra/*`, `apps/*` or `runners/sets/*` folder can take minutes to become an Application. Force it: `kubectl -n argocd annotate applicationset <name> argocd.argoproj.io/application-set-refresh=true --overwrite`. A stale app: annotate the app with `argocd.argoproj.io/refresh=hard`.
- **No sync ordering between apps.** A `SopsSecret` whose namespace does not exist yet fails until the namespace appears; Argo retries.
- **The operator never adopts a Secret it did not create** (`Child secret is not owned by controller`). Delete the hand-made Secret and let the operator recreate it. Restart pods that mount it only after the operator reports `Healthy`, or they crash on a missing Secret.
- **sudo needs a terminal.** `!` commands have none. Run sudo commands in a Rex pane for the owner to type the password.
- **Host config lives outside Git:** `/etc/rancher/k3s/config.yaml.d/` (root-only). Record anything you change there in the PR description.
- **Public URLs and Cloudflare Access:** `302` from folio and grafana is the Access login, not an error.
