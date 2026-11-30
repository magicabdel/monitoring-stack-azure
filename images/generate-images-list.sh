#!/usr/bin/env bash
# Print every image reference the helmfile actually deploys (after values overrides).
# Usage: images/generate-images-list.sh            -> prints images
#        images/generate-images-list.sh --check    -> also prints the USER of each image (docker pull)
set -euo pipefail
[[ -n "${PROJECT_CONFIG:-}" ]] && PROJECT_CONFIG=$(realpath "$PROJECT_CONFIG")
cd "$(dirname "$0")/.."
export PROJECT_CONFIG=${PROJECT_CONFIG:-$PWD/values/observability/project-config.example.yaml}
rendered=$(helmfile template 2>/dev/null)   # needs kustomize in PATH (mimir jsonPatches)
imgs=$( {
  echo "$rendered" | grep -E '^\s+(- )?image: ' | sed -E 's/.*image: "?([^"]+)"?/\1/'
  echo "$rendered" | grep -oE -- '--(prometheus-config-reloader)=[^ "]+' | cut -d= -f2
} | sort -u)
for i in $imgs; do
  if [[ "${1:-}" == "--check" ]]; then
    docker pull -q "$i" >/dev/null && echo "$i USER=$(docker inspect -f '{{.Config.User}}' "$i")"
  else
    echo "$i"
  fi
done
