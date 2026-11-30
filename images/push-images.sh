#!/usr/bin/env bash
# Push every image of the stack to ONE transport repository (observability.registry.mirrorUrl,
# e.g. ECR), one tag per image, so no per-image repository has to be created there:
#   123456789012.dkr.ecr.eu-west-1.amazonaws.com/my-project/images:<TAG>
# The pods pull from observability.registry.url/<name>:<tag> (e.g. Harbor, mirroring the above).
# TAG = <image name>-<upstream tag>, e.g.
#   docker.io/grafana/grafana:13.3.2-distroless -> my-project/images:grafana-13.3.2-distroless
#
# - rootless upstream images are copied registry-to-registry with all
#   architectures (docker buildx imagetools create)
# - "build:<dir>" entries are rebuilt from images/<dir>/Dockerfile for
#   linux/amd64 + linux/arm64 (rootless, + custom CAs from certs/) and pushed
#
# Usage: images/push-images.sh            # push
#        DRY_RUN=1 images/push-images.sh  # only print what would be done
#        ONLY="mimir loki tempo" images/push-images.sh   # only these images
# Needs PROJECT_CONFIG=<project config file> (reads its "observability" key).
set -euo pipefail
cd "$(dirname "$0")"

# Settings come from the "observability" key of the project config ($PROJECT_CONFIG)
: "${PROJECT_CONFIG:?set PROJECT_CONFIG to the project config file (see values/observability/project-config.example.yaml)}"
PROJECT_CONFIG=$(cd "$OLDPWD" && realpath "$PROJECT_CONFIG")
# extract the "observability:" top-level block, de-indented by 2 spaces
CONFIG_BLOCK=$(awk '/^[^ #]/{inblk=($0 ~ /^observability:/); next} inblk{sub(/^  /,""); print}' "$PROJECT_CONFIG")
[[ -n "$CONFIG_BLOCK" ]] || { echo "no \"observability:\" key in $PROJECT_CONFIG" >&2; exit 1; }

export AWS_PROFILE=${AWS_PROFILE:?set AWS_PROFILE to the AWS CLI profile with push access to the ECR repository}
# push target: REPOSITORY_URL env, else observability.registry.mirrorUrl (single transport repo)
REPOSITORY_URL=${REPOSITORY_URL:-$(sed -n '/^registry:/,/^[^ ]/s/^  mirrorUrl: *\([^ ]*\).*/\1/p' <<<"$CONFIG_BLOCK")}
REGISTRY=${REPOSITORY_URL%%/*}               # 123456789012.dkr.ecr.eu-west-1.amazonaws.com
REPOSITORY=${REPOSITORY_URL#*/}              # my-project/images
AWS_REGION=${AWS_REGION:-$(cut -d. -f4 <<<"$REGISTRY")}
PLATFORMS=${PLATFORMS:-linux/amd64,linux/arm64}
DEST="$REGISTRY/$REPOSITORY"

run() { if [[ "${DRY_RUN:-}" == 1 ]]; then echo "+ $*"; else "$@"; fi; }

# <registry>/<path>/<name>:<tag> -> <name>-<tag>  (ECR tag charset: [A-Za-z0-9_.-], max 128)
to_tag() {
  local ref=${1%@*} name tag
  name=${ref##*/}; tag=${name#*:}; name=${name%%:*}
  [[ "$tag" == "$name" ]] && tag=latest
  echo "${name}-${tag}" | tr -c 'A-Za-z0-9_.\n-' '_' | cut -c1-128
}

# ---- parse images.txt
declare -a SRC=() KIND=() TAGS=()
while read -r first second _; do
  [[ -z "$first" || "$first" == \#* ]] && continue
  if [[ "$first" == build:* ]]; then KIND+=("${first#build:}"); SRC+=("$second")
  else KIND+=("copy"); SRC+=("$first"); fi
  TAGS+=("$(to_tag "${SRC[-1]}")")
done < images.txt

dups=$(printf '%s\n' "${TAGS[@]}" | sort | uniq -d)
[[ -z "$dups" ]] || { echo "duplicate tags: $dups" >&2; exit 1; }

# tags must match what the charts reference (observability.images.<x>: name-tag)
expected=$(sed -n '/^images:/,/^[^ ]/p' <<<"$CONFIG_BLOCK" | sed -nE 's/.*\{ *name: *([^,]+), *tag: *([^ }]+) *\}.*/\1-\2/p' | sort)
if ! diff <(printf '%s\n' "${TAGS[@]}" | sort) <(echo "$expected") >&2; then
  echo "images.txt and $PROJECT_CONFIG (observability.images) are out of sync (< images.txt, > project config)" >&2; exit 1
fi

# ---- login / repository
echo ">> AWS_PROFILE=$AWS_PROFILE  ->  $DEST"
if [[ "${DRY_RUN:-}" != 1 ]]; then
  aws sts get-caller-identity --query Arn --output text
  aws ecr describe-repositories --region "$AWS_REGION" --repository-names "$REPOSITORY" >/dev/null 2>&1 || \
    aws ecr create-repository --region "$AWS_REGION" --repository-name "$REPOSITORY" \
      --image-scanning-configuration scanOnPush=true >/dev/null
  aws ecr get-login-password --region "$AWS_REGION" | docker login --username AWS --password-stdin "$REGISTRY"
fi

# multi-platform builds need a docker-container buildx builder
BUILDER=${BUILDER:-observability-multiarch}
if [[ "${DRY_RUN:-}" != 1 ]] && ! docker buildx inspect "$BUILDER" >/dev/null 2>&1; then
  docker buildx create --name "$BUILDER" --driver docker-container >/dev/null
fi

# custom CAs baked into the "build:" images (certs/*.crt, git-ignored)
CA_FILES=$(find ../certs -maxdepth 1 -type f \( -name '*.crt' -o -name '*.pem' \) | sort)
# build context with ONLY the certificates (not README.md / .gitkeep)
CERTS_CTX=$(mktemp -d); trap 'rm -rf "$CERTS_CTX"' EXIT
[[ -n "$CA_FILES" ]] && cp $CA_FILES "$CERTS_CTX"/
if [[ -n "$CA_FILES" ]]; then
  echo ">> custom CAs from certs/: $(echo "$CA_FILES" | xargs -n1 basename | tr '\n' ' ')"
else
  echo ">> no custom CA in certs/ (*.crt / *.pem): images built with the default CA bundle only"
fi

# ---- optional subset: ONLY="mimir loki tempo" (image names = tag prefix before the version)
selected() {
  [[ -z "${ONLY:-}" ]] && return 0
  local t=$1 n
  for n in $ONLY; do [[ "$t" == "$n-"* ]] && return 0; done
  return 1
}
PUSHED=()

# ---- push
for i in "${!SRC[@]}"; do
  selected "${TAGS[$i]}" || continue
  PUSHED+=("$i")
  src=${SRC[$i]} dst="$DEST:${TAGS[$i]}"
  if [[ "${KIND[$i]}" == copy ]]; then
    echo ">> copy  $src -> $dst"
    run docker buildx imagetools create --tag "$dst" "$src"
  else
    echo ">> build ${KIND[$i]}/Dockerfile (BASE_IMAGE=$src) -> $dst"
    run docker buildx build --builder "$BUILDER" --platform "$PLATFORMS" --build-arg "BASE_IMAGE=$src" \
      --build-context certs="$CERTS_CTX" \
      --provenance=false --pull --tag "$dst" --push "${KIND[$i]}"
  fi
done

# ---- summary (only reached when everything above succeeded)
echo
echo "== pushed images =="
for i in "${PUSHED[@]}"; do echo "$DEST:${TAGS[$i]}"; done

# where the pods pull them from (observability.registry.url/<name>:<tag>)
PULL_URL=$(sed -n '/^registry:/,/^[^ ]/s/^  url: *\([^ ]*\).*/\1/p' <<<"$CONFIG_BLOCK")
if [[ -n "$PULL_URL" ]]; then
  echo
  echo "== mirror mapping (pushed -> pulled by the pods) =="
  sed -n '/^images:/,/^[^ ]/p' <<<"$CONFIG_BLOCK" \
    | sed -nE 's/.*\{ *name: *([^,]+), *tag: *([^ }]+) *\}.*/\1 \2/p' \
    | while read -r n t; do if selected "$n-$t"; then echo "$DEST:$n-$t -> $PULL_URL/$n:$t"; fi; done
fi
