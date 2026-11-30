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
