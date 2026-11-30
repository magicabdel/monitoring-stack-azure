#!/usr/bin/env bash
# Vendor (re-download) the pinned charts into charts/<name>/.
# Bump a version here, run the script, commit the diff.
set -euo pipefail
cd "$(dirname "$0")"

CHARTS=(
  # repo-name  repo-url                                              chart                    version
  "prometheus-community https://prometheus-community.github.io/helm-charts kube-prometheus-stack 94.2.2"
  "grafana              https://grafana.github.io/helm-charts              mimir-distributed      6.2.2"
  "grafana-community    https://grafana-community.github.io/helm-charts    loki                   21.6.4"
  "grafana-community    https://grafana-community.github.io/helm-charts    tempo                  3.2.1"
  "grafana-community    https://grafana-community.github.io/helm-charts    grafana                14.6.1"
)

for entry in "${CHARTS[@]}"; do
  read -r repo url chart version <<<"$entry"
  echo ">> $chart $version ($url)"
  rm -rf "$chart"
  helm pull "$chart" --repo "$url" --version "$version" --untar --untardir .
done

# ---------------------------------------------------------------------------
# Local patch: mimir-distributed has no pod-level automountServiceAccountToken
# setting. Add `automountServiceAccountToken: <value, default false>` right after
# every pod-spec `serviceAccountName:` line (Deployments, StatefulSets, Jobs,
# memcached template). The GrafanaAgent CR (metamonitoring) is not a pod spec.
# Controlled by the new top-level value `automountServiceAccountToken` (default false).
patch_mimir_automount() {
  local dir=mimir-distributed/templates count=0 f
  while IFS= read -r f; do
    [[ "$f" == */metamonitoring/* ]] && continue
    grep -q 'automountServiceAccountToken' "$f" && continue
    # same indentation, same context as passed to the serviceAccountName template: . | $ | $.ctx
    sed -E -i \
      -e 's/^( +)serviceAccountName: \{\{ (template|include) "[A-Za-z.]+" \$\.ctx \}\}$/&\n\1automountServiceAccountToken: {{ $.ctx.Values.automountServiceAccountToken | default false }}/' \
      -e 's/^( +)serviceAccountName: \{\{ (template|include) "[A-Za-z.]+" \$ \}\}$/&\n\1automountServiceAccountToken: {{ $.Values.automountServiceAccountToken | default false }}/' \
      -e 's/^( +)serviceAccountName: \{\{ (template|include) "[A-Za-z.]+" \. \}\}$/&\n\1automountServiceAccountToken: {{ .Values.automountServiceAccountToken | default false }}/' \
      "$f"
    grep -q 'automountServiceAccountToken' "$f" && count=$((count+1))
  done < <(grep -rl '^ *serviceAccountName: {{' "$dir")
  echo ">> patched mimir-distributed: automountServiceAccountToken in $count templates"
  [[ $count -eq 19 ]] || { echo "!! expected 19 patched templates, got $count: check the chart" >&2; exit 1; }
}
[[ -d mimir-distributed ]] && patch_mimir_automount
