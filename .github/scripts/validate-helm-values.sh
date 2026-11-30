#!/usr/bin/env bash
# Render every changed TrueCharts HelmRelease with its own values against the
# chart version it pins, so a chart whose values schema rejects our values
# fails the PR instead of being auto-merged.
#
# Why: TrueCharts' common library moved to a CLOSED values schema (common
# 3.4 / common2026, Nov 2026). Jellyfin chart 25.3.6 arrived as a PATCH
# update, was auto-merged, and rejected our values -> Flux upgrades failed
# silently. helm template catches exactly that.
#
# Usage: validate-helm-values.sh <file>...   (paths to helm-release.yaml files)
# Flux ${VARS} are replaced with shape-correct placeholders (real values come
# from the SOPS-encrypted cluster config at reconcile time).
set -uo pipefail

fail=0; checked=0
for f in "$@"; do
  [ -f "$f" ] || continue
  # Only TrueCharts-sourced HelmReleases (other repos are out of scope here).
  read -r kind chart version src rel ns < <(python3 - "$f" <<'PY'
import sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1])):
    if not d or d.get("kind") != "HelmRelease":
        continue
    spec = d.get("spec", {})
    c = spec.get("chart", {}).get("spec", {})
    print("HelmRelease", c.get("chart", "-"), c.get("version", "-"),
          c.get("sourceRef", {}).get("name", "-"),
          spec.get("releaseName") or d["metadata"]["name"],
          spec.get("targetNamespace") or d["metadata"].get("namespace", "default"))
    break
else:
    print("none - - - - -")
PY
)
  [ "$kind" = "HelmRelease" ] && [ "$src" = "truecharts" ] || continue
  checked=$((checked+1))

  vals=$(mktemp)
  python3 - "$f" > "$vals" <<'PY'
import sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1])):
    if d and d.get("kind") == "HelmRelease":
        yaml.safe_dump(d.get("spec", {}).get("values") or {}, sys.stdout)
        break
PY
  sed -i -E \
    -e 's#\$\{S3URL\}#https://s3.example.test#g' \
    -e 's#\$\{[A-Z0-9_]*_IP\}#192.168.10.250#g' \
    -e 's#\$\{VIP\}#192.168.10.167#g' \
    -e 's#\$\{[A-Z0-9_]+\}#placeholder#g' "$vals"

  if out=$(helm template "$rel" "oci://oci.trueforge.org/truecharts/$chart" \
             --version "$version" -n "$ns" -f "$vals" 2>&1 >/dev/null); then
    echo "ok    $f ($chart $version)"
  else
    fail=1
    echo "::error file=$f::$chart $version rejects these values"
    echo "FAIL  $f ($chart $version)"
    printf '%s\n' "$out" | grep -E "^\s+- at |^Error" | grep -vE "validation failed$|' failed$" | head -20 | sed 's/^/      /'
  fi
  rm -f "$vals"
done

echo "checked $checked TrueCharts HelmRelease(s)"
exit $fail
