#!/usr/bin/env bash
# Manage SOPS-encrypted secrets under secrets/<app>/ without ever writing a
# plaintext value to disk or printing it.
#
#   scripts/secret.sh list [app]                       key names only, no values
#   scripts/secret.sh set <app> <KEY> [options]         prompt for a value (hidden)
#   scripts/secret.sh rm  <app> <KEY> [--secret NAME]   remove a key
#   scripts/secret.sh edit <app>                        open the file in $EDITOR via sops
#
# set options:
#   --secret NAME      Kubernetes Secret to put the key in. Needed only when the
#                      app's file holds more than one Secret.
#   --namespace NS     namespace for a new app (default: <app>)
#   --from-file PATH   read the value from a file (PEM keys, JSON credentials)
#
# A new app gets secrets/<app>/kustomization.yaml and
# secrets/<app>/runtime.enc.yaml, a SopsSecret that creates the Secret
# <app>-runtime. Argo CD's secret-<app> Application picks the folder up.
#
# The value goes to `sops set` as a command-line argument: sops 3.9 cannot
# read it from stdin. It is visible in the process list for a moment, to
# this user and root only.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

die() { echo "error: $*" >&2; exit 1; }

usage() { sed -n '2,23p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

# The one encrypted file of an app.
app_file() {
  local app="$1" files
  [[ -d "secrets/$app" ]] || return 1
  mapfile -t files < <(find "secrets/$app" -maxdepth 1 -name '*.enc.yaml' | sort)
  [[ ${#files[@]} -eq 1 ]] || die "secrets/$app holds ${#files[@]} encrypted files; expected 1"
  echo "${files[0]}"
}

# Prints "<index> <field>" of the template that should get KEY.
# field is stringData, or data when the key already lives under data.
template_of() {
  python3 -I - "$1" "$2" "$3" <<'EOF'
import sys, yaml
path, key, want = sys.argv[1], sys.argv[2], sys.argv[3]
doc = yaml.safe_load(open(path))
tpls = doc["spec"]["secretTemplates"]
names = [t["name"] for t in tpls]
if want:
    if want not in names:
        sys.exit(f"error: no Secret '{want}' in {path}; it has: {', '.join(names)}")
    i = names.index(want)
elif len(tpls) == 1:
    i = 0
else:
    holders = [n for n, t in enumerate(tpls) if key in (t.get("stringData") or {}) or key in (t.get("data") or {})]
    if len(holders) != 1:
        sys.exit(f"error: {path} has several Secrets ({', '.join(names)}); pass --secret NAME")
    i = holders[0]
field = "data" if key in (tpls[i].get("data") or {}) else "stringData"
print(i, field)
EOF
}

cmd_list() {
  local files
  if [[ $# -ge 1 ]]; then files=("$(app_file "$1")") || die "no secrets/$1"
  else mapfile -t files < <(find secrets -mindepth 2 -maxdepth 2 -name '*.enc.yaml' | sort)
  fi
  python3 -I - "${files[@]}" <<'EOF'
import sys, yaml
for path in sys.argv[1:]:
    doc = yaml.safe_load(open(path))
    ns = doc["metadata"].get("namespace", "?")
    print(path)
    for t in doc["spec"]["secretTemplates"]:
        keys = list((t.get("stringData") or {}).keys()) + list((t.get("data") or {}).keys())
        print(f"  Secret {ns}/{t['name']}: {', '.join(keys) or '(empty)'}")
EOF
}

new_app() {
  local app="$1" ns="$2" dir="secrets/$1"
  local file="$dir/runtime.enc.yaml"
  [[ -n "${SECRET_NAME:-}" ]] || SECRET_NAME="$app-runtime"
  mkdir -p "$dir"
  cat > "$dir/kustomization.yaml" <<EOF
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - runtime.enc.yaml
EOF
  # Only the empty skeleton is plaintext; values are added encrypted.
  cat <<EOF | sops --config .sops.yaml encrypt --filename-override "$file" --input-type yaml --output-type yaml /dev/stdin > "$file"
apiVersion: isindir.github.com/v1alpha3
kind: SopsSecret
metadata:
  name: $app-runtime
  namespace: $ns
spec:
  secretTemplates:
    - name: $SECRET_NAME
      stringData: {}
EOF
  echo "created $dir (Secret $ns/$SECRET_NAME)" >&2
}

cmd_set() {
  [[ $# -ge 2 ]] || usage 1
  local app="$1" key="$2"; shift 2
  local ns="" from_file=""
  SECRET_NAME=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --secret) SECRET_NAME="$2"; shift 2 ;;
      --namespace) ns="$2"; shift 2 ;;
      --from-file) from_file="$2"; shift 2 ;;
      *) die "unknown option $1" ;;
    esac
  done

  local file
  if ! file="$(app_file "$app")"; then
    new_app "$app" "${ns:-$app}"
    file="secrets/$app/runtime.enc.yaml"
  fi

  local where index field
  where="$(template_of "$file" "$key" "$SECRET_NAME")" || exit 1
  read -r index field <<<"$where"

  local value
  if [[ -n "$from_file" ]]; then
    value="$(cat "$from_file")"
  else
    IFS= read -rsp "Value for $key (hidden): " value; echo >&2
    [[ -n "$value" ]] || die "empty value"
  fi
  if [[ "$field" == "data" ]]; then value="$(printf '%s' "$value" | base64 -w0)"; fi

  local json_value json_key
  json_value="$(printf '%s' "$value" | python3 -I -c 'import json,sys; print(json.dumps(sys.stdin.read()))')"
  json_key="$(printf '%s' "$key" | python3 -I -c 'import json,sys; print(json.dumps(sys.stdin.read()))')"
  unset value
  sops set "$file" "[\"spec\"][\"secretTemplates\"][$index][\"$field\"][$json_key]" "$json_value"
  unset json_value

  bash scripts/check-sops.sh >/dev/null || die "check-sops failed after the change"
  echo "set $key in $file" >&2
  echo "next: git add secrets/$app && git commit && git push; Argo CD syncs secret-$app" >&2
}

cmd_rm() {
  [[ $# -ge 2 ]] || usage 1
  local app="$1" key="$2"; shift 2
  SECRET_NAME=""
  [[ "${1:-}" == "--secret" ]] && SECRET_NAME="$2"
  local file where index field json_key
  file="$(app_file "$app")" || die "no secrets/$app"
  where="$(template_of "$file" "$key" "$SECRET_NAME")" || exit 1
  read -r index field <<<"$where"
  json_key="$(printf '%s' "$key" | python3 -I -c 'import json,sys; print(json.dumps(sys.stdin.read()))')"
  sops unset "$file" "[\"spec\"][\"secretTemplates\"][$index][\"$field\"][$json_key]"
  echo "removed $key from $file" >&2
}

cmd_edit() {
  [[ $# -eq 1 ]] || usage 1
  local file
  file="$(app_file "$1")" || die "no secrets/$1"
  sops "$file"
}

[[ $# -ge 1 ]] || usage 1
command -v sops >/dev/null || die "sops not installed"
[[ -f "${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}" ]] || die "no age key at ~/.config/sops/age/keys.txt (see docs/secrets.md)"
sub="$1"; shift
case "$sub" in
  list) cmd_list "$@" ;;
  set) cmd_set "$@" ;;
  rm) cmd_rm "$@" ;;
  edit) cmd_edit "$@" ;;
  -h|--help|help) usage 0 ;;
  *) usage 1 ;;
esac
