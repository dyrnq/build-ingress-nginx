#!/usr/bin/env bash
#
# Build one of the three images of this project.
#
# Everything lands in a throwaway registry that the workflow starts on
# localhost:5000. That registry lives and dies with the CI runner, is not
# reachable from anywhere else, and holds nothing but this run's output.
#
# The nginx base has to be a real image in a registry because the controller
# image is built FROM it. It also has to be compiled rather than pulled: the
# CVE patches (images/nginx/rootfs/patches/) are applied while nginx 1.27.1
# is built, so no prebuilt base carries them.
#
# The controller image is self-contained -- the base's layers are copied into
# it -- so when publishing is added later, no separate base publication is
# needed.
#
# Usage:
#   ./buildx.sh --target base       --source-dir DIR
#   ./buildx.sh --target controller --source-dir DIR
#   ./buildx.sh --target chroot     --source-dir DIR

set -Eeo pipefail

# The only registry this script ever writes to. Not configurable on purpose:
# nothing here may reach a public registry.
LOCAL_REGISTRY="localhost:5000"

# Name of the nginx base image inside that registry. The upstream
# rootfs/Dockerfile takes the base as "ARG BASE_IMAGE", so this name is
# entirely ours to choose. The base is never published, so no Docker Hub
# repository is occupied by this name.
BASE_IMAGE_NAME="nginx"

target="${target:-controller}"
platforms="${platforms:-linux/amd64,linux/arm/v7,linux/arm64}"
version="${version:-v1.15.16}"
base_tag="${base_tag:-v2.2.26}"
builder="${builder:-}"
commit_sha="${commit_sha:-}"
build_id="${build_id:-local}"
source_dir=""
cache_from="${cache_from:-}"
cache_to="${cache_to:-}"

while [ $# -gt 0 ]; do
  case "$1" in
    --target)       target="$2"; shift 2 ;;
    --platforms)    platforms="$2"; shift 2 ;;
    --version)      version="$2"; shift 2 ;;
    --base-tag)     base_tag="$2"; shift 2 ;;
    --builder)      builder="$2"; shift 2 ;;
    --commit-sha)   commit_sha="$2"; shift 2 ;;
    --build-id)     build_id="$2"; shift 2 ;;
    --source-dir)   source_dir="$2"; shift 2 ;;
    --cache-from)   cache_from="$2"; shift 2 ;;
    --cache-to)     cache_to="$2"; shift 2 ;;
    *) echo "Illegal option $1" >&2; exit 1 ;;
  esac
done

if [ -z "${source_dir}" ]; then
  echo "--source-dir is required" >&2
  exit 1
fi
if [ ! -d "${source_dir}" ]; then
  echo "source dir '${source_dir}' does not exist" >&2
  exit 1
fi

if [ -z "${commit_sha}" ] && [ -d "${source_dir}/.git" ]; then
  commit_sha="$(git -C "${source_dir}" rev-parse HEAD)"
fi

case "${target}" in
  base)
    # Layer 1: the nginx base. The context holds Dockerfile, build.sh and
    # patches/; the Dockerfile does "COPY . /" and then runs /build.sh.
    context="${source_dir}/images/nginx/rootfs"
    dockerfile="${context}/Dockerfile"
    build_args=()
    tags=(--tag "${LOCAL_REGISTRY}/${BASE_IMAGE_NAME}:${base_tag}")
    ;;
  controller)
    # Layer 2: the controller image, laid on top of the base we just built.
    context="${source_dir}/rootfs"
    dockerfile="${context}/Dockerfile"
    build_args=(
      --build-arg "BASE_IMAGE=${LOCAL_REGISTRY}/${BASE_IMAGE_NAME}:${base_tag}"
      --build-arg "VERSION=${version}"
      --build-arg "COMMIT_SHA=${commit_sha}"
      --build-arg "BUILD_ID=${build_id}"
    )
    tags=(
      --tag "${LOCAL_REGISTRY}/ingress-nginx-controller:${version}"
      --tag "${LOCAL_REGISTRY}/controller:${version}"
    )
    ;;
  chroot)
    context="${source_dir}/rootfs"
    dockerfile="${context}/Dockerfile-chroot"
    build_args=(
      --build-arg "BASE_IMAGE=${LOCAL_REGISTRY}/${BASE_IMAGE_NAME}:${base_tag}"
      --build-arg "VERSION=${version}"
      --build-arg "COMMIT_SHA=${commit_sha}"
      --build-arg "BUILD_ID=${build_id}"
    )
    tags=(
      --tag "${LOCAL_REGISTRY}/ingress-nginx-controller-chroot:${version}"
      --tag "${LOCAL_REGISTRY}/controller-chroot:${version}"
    )
    ;;
  *)
    echo "Unknown target '${target}', expected one of: base, controller, chroot" >&2
    exit 1
    ;;
esac

echo "target:      ${target}"
echo "platforms:   ${platforms}"
echo "source dir:  ${source_dir}"
echo "context:     ${context}"
echo "dockerfile:  ${dockerfile}"
echo "commit sha:  ${commit_sha}"
echo "tags:"
for t in "${tags[@]}"; do echo "  ${t#--tag }"; done
echo

builder_args=()
if [ -n "${builder}" ]; then
  builder_args=(--builder "${builder}")
fi

cache_args=()
if [ -n "${cache_from}" ]; then
  cache_args+=(--cache-from "${cache_from}")
fi
if [ -n "${cache_to}" ]; then
  cache_args+=(--cache-to "${cache_to}")
fi

docker buildx build \
  "${builder_args[@]}" \
  "${cache_args[@]}" \
  --platform "${platforms}" \
  --output "type=image,push=true" \
  "${build_args[@]}" \
  --file "${dockerfile}" \
  "${tags[@]}" \
  "${context}"
