#!/usr/bin/env bash
# Render all Kustomize overlays (with Helm) and validate with kubeconform.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

KUBERNETES_VERSION="${KUBERNETES_VERSION:-1.34.0}"
export KUBECONFORM="${KUBECONFORM:-kubeconform}"

if ! command -v kubeconform >/dev/null 2>&1; then
  echo "kubeconform not found; install from https://github.com/yannh/kubeconform"
  exit 1
fi

KUSTOMIZE_BIN="${KUSTOMIZE_BIN:-}"
if [[ -z "${KUSTOMIZE_BIN}" ]]; then
  if command -v kustomize >/dev/null 2>&1; then
    KUSTOMIZE_BIN="$(command -v kustomize)"
  elif command -v kubectl >/dev/null 2>&1; then
    KUSTOMIZE_BIN="kubectl kustomize"
  else
    echo "Need kustomize or kubectl"
    exit 1
  fi
fi

build_kustomize() {
  local dir="$1"
  if [[ "$KUSTOMIZE_BIN" == "kubectl kustomize" ]]; then
    kubectl kustomize --enable-helm "$dir"
  else
    kustomize build --enable-helm "$dir"
  fi
}

validate_dir() {
  local dir="$1"
  echo "==> $dir"
  build_kustomize "$dir" | kubeconform \
    -strict \
    -ignore-missing-schemas \
    -kubernetes-version "$KUBERNETES_VERSION" \
    -schema-location default \
    -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
}

shopt -s nullglob
for d in "$ROOT"/infra/*/; do
  [[ -f "${d}kustomization.yaml" ]] && validate_dir "$d"
done
for d in "$ROOT"/apps/*/; do
  [[ -f "${d}kustomization.yaml" ]] && validate_dir "$d"
done

# Runner sets: render the runner chart with each runners/sets/*.yaml, the same
# way clusters/homelab-staging/appset-runners.yaml does.
RUNNER_CHART_VERSION="$(sed -n 's/^ *targetRevision: \([0-9][0-9.]*\)$/\1/p' clusters/homelab-staging/appset-runners.yaml)"
RUNNER_CHART_DIR="$(mktemp -d)"
trap 'rm -rf "$RUNNER_CHART_DIR"' EXIT
helm pull oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set \
  --version "$RUNNER_CHART_VERSION" --untar --untardir "$RUNNER_CHART_DIR" >/dev/null
for f in "$ROOT"/runners/sets/*.yaml; do
  echo "==> $f"
  helm template "$(basename "$f" .yaml)" "$RUNNER_CHART_DIR/gha-runner-scale-set" \
    --namespace runners --kube-version "$KUBERNETES_VERSION" \
    -f "$ROOT/runners/defaults.yaml" -f "$f" | kubeconform \
    -strict \
    -ignore-missing-schemas \
    -kubernetes-version "$KUBERNETES_VERSION" \
    -schema-location default \
    -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
done

echo "OK"
