#!/usr/bin/env bash
#
# Publish the images that were built into the local registry to Docker Hub.
#
# Nothing is rebuilt here: the images are copied out of the local registry
# exactly as the build left them. The copy keeps the whole manifest list,
# so all architectures go over in one go.
#
# The nginx base is never published -- the controller image contains it.
#
# Usage: publish.sh <image-tag> <namespace> [publish-tag]
#
#   image-tag    tag of the images in the local registry (e.g. v1.15.16)
#   namespace    Docker Hub namespace to publish into (e.g. dyrnq)
#   publish-tag  tag to publish under (default: the image tag)
#
# Environment:
#   LOCAL_REGISTRY  where the images are now (default localhost:5000)
#   BUILDER         the buildx builder to go through (default: the current one)
#   DRY_RUN         only print what would be published (default false)
#
# The copy goes through the builder, not through the docker CLI: the local
# registry speaks plain http, and it is the builder that is configured for
# that (buildkitd.toml). The builder also holds the registry credentials,
# which is why `docker login` has to have run before this -- and why it
# runs right before the publish: the nginx base takes hours to compile, and
# a Docker Hub session does not survive that.

set -euo pipefail

image_tag="${1:?usage: publish.sh <image-tag> <namespace> [publish-tag]}"
namespace="${2:?usage: publish.sh <image-tag> <namespace> [publish-tag]}"
publish_tag="${3:-${image_tag}}"

local_registry="${LOCAL_REGISTRY:-localhost:5000}"
builder="${BUILDER:-}"
dry_run="${DRY_RUN:-false}"

# The credentials come from the docker config; without them the copy to
# Docker Hub would fail with an opaque authentication error.
docker_config="${DOCKER_CONFIG:-${HOME}/.docker}/config.json"
if [ "${dry_run}" != "true" ] &&
   ! grep -q '"https://index.docker.io/v1/"' "${docker_config}" 2>/dev/null; then
  echo "not logged in to Docker Hub -- run 'docker login' first" >&2
  exit 1
fi

builder_args=()
if [ -n "${builder}" ]; then
  builder_args=(--builder "${builder}")
fi

echo "==> source registry: ${local_registry}"
echo "==> namespace:       ${namespace}"
echo "==> tag:             ${publish_tag}"
if [ "${dry_run}" = "true" ]; then
  echo "==> dry run: nothing is published"
fi

published=()

if ! docker buildx imagetools inspect "${builder_args[@]}" \
     "${local_registry}/ingress-nginx-controller:${image_tag}" >/dev/null 2>&1; then
  echo "no controller image ${local_registry}/ingress-nginx-controller:${image_tag}" >&2
  exit 1
fi

# copy <source-ref> <destination-ref>
copy() {
  local src="$1" dst="$2"
  echo
  echo "==> ${src}"
  echo "    -> ${dst}"
  if [ "${dry_run}" != "true" ]; then
    docker buildx imagetools create "${builder_args[@]}" -t "${dst}" "${src}"
  fi
  published+=("${dst}")
}

copy "${local_registry}/ingress-nginx-controller:${image_tag}" \
     "${namespace}/ingress-nginx-controller:${publish_tag}"

# The short alias is a second repository on Docker Hub.
copy "${local_registry}/ingress-nginx-controller:${image_tag}" \
     "${namespace}/controller:${publish_tag}"

# The chroot variant is only there when it was built.
if docker buildx imagetools inspect "${builder_args[@]}" \
     "${local_registry}/ingress-nginx-controller-chroot:${image_tag}" \
     >/dev/null 2>&1; then
  copy "${local_registry}/ingress-nginx-controller-chroot:${image_tag}" \
       "${namespace}/ingress-nginx-controller-chroot:${publish_tag}"
  copy "${local_registry}/ingress-nginx-controller-chroot:${image_tag}" \
       "${namespace}/controller-chroot:${publish_tag}"
else
  echo
  echo "==> no chroot image in ${local_registry}, skipping it"
fi

if [ "${dry_run}" = "true" ]; then
  echo
  echo "==> would publish ${#published[@]} image(s):"
  for ref in "${published[@]}"; do
    echo "    ${ref}"
  done
  exit 0
fi

echo
echo "==> published:"
for ref in "${published[@]}"; do
  platforms="$(docker buildx imagetools inspect "${builder_args[@]}" --raw "${ref}" 2>/dev/null |
    jq -r '.manifests[]?.platform |
           "\(.os)/\(.architecture)\(if .variant then "/\(.variant)" else "" end)"' |
    sort -u | tr '\n' ' ')"
  echo "    ${ref}  ${platforms}"
done
