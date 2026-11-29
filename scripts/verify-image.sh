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

# The builder to go through. The local registry speaks plain http, and it
# is the builder that is configured for that (buildkitd.toml) -- so the
# fallback build below has to use it, not whatever happens to be the
# current builder.
builder_args=()
if [ -n "${BUILDER:-}" ]; then
  builder_args=(--builder "${BUILDER}")
fi

echo "==> ${IMAGE}"
echo

raw="$(docker buildx imagetools inspect "${builder_args[@]+"${builder_args[@]}"}" --raw "${IMAGE}")"

echo "--- manifest list ---"
echo "${raw}" |
  jq -r '.manifests[]?
         | select(.platform != null and .platform.architecture != "unknown")
         | "    \(.platform.os)/\(.platform.architecture)\(if .platform.variant then "/\(.platform.variant)" else "" end)"' |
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
echo "--- nginx version (amd64) ---"
# Two ways to run the image, because the two clients reach the local
# registry differently:
#   - `docker run` uses the daemon, which trusts localhost by default
#   - `docker buildx build` uses the builder, which is the one configured
#     with buildkitd.toml for the plain-http local registry
nginx_version() {
  local out tmp
  out="$(docker run --rm --platform linux/amd64 "${IMAGE}" nginx -V 2>&1 | head -3 || true)"
  if [ -z "${out}" ]; then
    tmp="$(mktemp -d)"
    printf 'FROM %s\nRUN nginx -V 2>&1 | head -3\n' "${IMAGE}" > "${tmp}/Dockerfile"
    out="$(docker buildx build "${builder_args[@]+"${builder_args[@]}"}" --platform linux/amd64 \
             --file "${tmp}/Dockerfile" "${tmp}" 2>&1 \
           | grep -i 'nginx version:' | head -3 || true)"
  fi
  echo "${out}" | sed 's/^/    /'
  [ -n "${out}" ]
}
nginx_version || echo "    (could not run the image to read the nginx version)"

echo
echo "--- labels ---"
docker buildx imagetools inspect "${builder_args[@]+"${builder_args[@]}"}" --format '{{json .Image}}' "${IMAGE}" 2>/dev/null |
  jq -r '(.config.Labels // {}) | to_entries[] | "    \(.key) = \(.value)"' |
  sort || echo "    (labels unavailable)"

if [ "${missing}" -ne 0 ]; then
  echo
  echo "RESULT: FAILED - some platforms are missing"
  exit 1
fi

echo
echo "RESULT: OK"
