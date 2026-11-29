#!/usr/bin/env bash
#
# Is the nginx base in the local registry, and does it cover exactly the
# wanted platforms?
#
# A base that was built for other platforms has to be rebuilt, so the
# check is on the platform set and not only on the tag.
#
# Prints what is there when the platforms differ, and exits 1. Exits 0
# when the base is there and matches.
#
# Usage: base-present.sh <image-ref> <platform[,platform...]>

set -euo pipefail

image="${1:?usage: base-present.sh <image-ref> <platform[,platform...]>}"
platforms="${2:?usage: base-present.sh <image-ref> <platform[,platform...]>}"

builder_args=()
if [ -n "${BUILDER:-}" ]; then
  builder_args=(--builder "${BUILDER}")
fi

raw="$(docker buildx imagetools inspect "${builder_args[@]+"${builder_args[@]}"}" \
        --raw "${image}" 2>/dev/null || true)"
if [ -z "${raw}" ]; then
  exit 1
fi

# The attestation manifests buildx adds do not count: depending on the
# buildx version they carry the platform "unknown/unknown" or none at all
# (null), and neither is a platform the base was built for.
have="$(echo "${raw}" |
  jq -r '.manifests[]?
         | select(.platform != null and .platform.architecture != "unknown")
         | "\(.platform.os)/\(.platform.architecture)\(if .platform.variant then "/\(.platform.variant)" else "" end)"' |
  sort -u)"

# "linux/arm" is the same platform as "linux/arm/v7" -- the manifest always
# spells the variant out.
want="$(echo "${platforms}" | tr ',' '\n' |
  sed 's/[[:space:]]//g' |
  sed 's|^linux/arm$|linux/arm/v7|' |
  sort -u)"

if [ "${have}" = "${want}" ]; then
  exit 0
fi

echo "the base in the registry does not match the wanted platforms:" >&2
echo "  have: $(echo ${have})" >&2
echo "  want: $(echo ${want})" >&2
exit 1
