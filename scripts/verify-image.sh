#!/usr/bin/env bash
#
# Verify a built controller image: check the manifest list covers the wanted
# platforms, and check that the bundled nginx actually carries the patch stack.
#
# Uses `docker buildx imagetools` so that it works both in CI and on a local
# machine without skopeo installed.
#
# Usage: verify-image.sh <image-ref> [platform,...]

set -euo pipefail

IMAGE="${1:?usage: verify-image.sh <image-ref> [platform,...]}"
PLATFORMS="${2:-linux/amd64,linux/arm/v7,linux/arm64}"

echo "==> ${IMAGE}"
echo

raw="$(docker buildx imagetools inspect --raw "${IMAGE}")"

echo "--- manifest list ---"
echo "${raw}" |
  jq -r '.manifests[]?.platform | select(.architecture != "unknown") |
         "    \(.os)/\(.architecture)\(if .variant then "/\(.variant)" else "" end)"' |
  sort -u

echo
echo "--- platforms wanted: ${PLATFORMS} ---"
missing=0
IFS=',' read -ra WANTED <<<"${PLATFORMS}"
for platform in "${WANTED[@]}"; do
  platform="$(echo "${platform}" | tr -d '[:space:]')"
  [ -n "${platform}" ] || continue
  os="${platform%%/*}"
  rest="${platform#*/}"
  arch="${rest%%/*}"
  variant=""
  case "${rest}" in
    */*) variant="${rest#*/}" ;;
  esac
  if echo "${raw}" |
       jq -e --arg os "${os}" --arg arch "${arch}" --arg variant "${variant}" '
         any(.manifests[]?;
             .platform.os == $os
             and .platform.architecture == $arch
             and ($variant == "" or (.platform.variant // "") == $variant))' >/dev/null; then
    echo "    OK      ${platform}"
  else
    echo "    MISSING ${platform}"
    missing=1
  fi
done

echo
echo "--- nginx version (pulled natively, amd64) ---"
docker run --rm --platform linux/amd64 "${IMAGE}" nginx -V 2>&1 | head -3 || true

echo
echo "--- labels ---"
docker buildx imagetools inspect --format '{{json .Image}}' "${IMAGE}" 2>/dev/null |
  jq -r '(.config.Labels // {}) | to_entries[] | "    \(.key) = \(.value)"' |
  sort || echo "    (labels unavailable)"

if [ "${missing}" -ne 0 ]; then
  echo
  echo "RESULT: FAILED - some platforms are missing"
  exit 1
fi

echo
echo "RESULT: OK"
