#!/usr/bin/env bash
#
# Compile the ingress-nginx controller binaries for one or more target
# architectures.
#
# This mirrors chainguard-forks/ingress-nginx build/build.sh. The upstream
# wrapper (build/run-in-docker.sh) mounts the docker socket and pulls an
# e2e-test-runner image to stage /etc/ingress-controller; neither is needed
# here, so we drive `go build` directly inside the same golang image that
# upstream's Makefile uses.
#
# Output layout matches what upstream/rootfs/Dockerfile expects:
#   <repo-dir>/rootfs/bin/<arch>/nginx-ingress-controller
#   <repo-dir>/rootfs/bin/<arch>/dbg
#   <repo-dir>/rootfs/bin/<arch>/wait-shutdown
#
# Usage: build-controller-bin.sh <repo-dir> <platform[,platform...]>
#   e.g. build-controller-bin.sh upstream linux/amd64,linux/arm64

set -euo pipefail

REPO_DIR="${1:?usage: build-controller-bin.sh <repo-dir> <platform[,platform...]>}"
PLATFORMS="${2:?usage: build-controller-bin.sh <repo-dir> <platform[,platform...]>}"

# Upstream pins the toolchain in GOLANG_VERSION (1.26.2 on controller-v1.15.16)
# and builds with `golang:$(GO_VERSION)-alpine3.23`.
GO_IMAGE="${GO_IMAGE:-golang:1.26.2-alpine3.23}"
PKG="k8s.io/ingress-nginx"

RELEASE="${RELEASE:?RELEASE is required, e.g. v1.15.16}"
COMMIT_SHA="${COMMIT_SHA:?COMMIT_SHA is required}"
REPO_INFO="${REPO_INFO:-https://github.com/chainguard-forks/ingress-nginx}"

CACHE_DIR="${CACHE_DIR:-${REPO_DIR}/.cache}"
mkdir -p "${CACHE_DIR}/gomod" "${CACHE_DIR}/gobuild"

REPO_DIR="$(cd "${REPO_DIR}" && pwd)"

echo "==> repo:       ${REPO_DIR}"
echo "==> go image:   ${GO_IMAGE}"
echo "==> release:    ${RELEASE}"
echo "==> commit:     ${COMMIT_SHA}"
echo "==> platforms:  ${PLATFORMS}"

IFS=',' read -ra PLATFORM_LIST <<<"${PLATFORMS}"

for platform in "${PLATFORM_LIST[@]}"; do
  platform="$(echo "${platform}" | tr -d '[:space:]')"
  [ -n "${platform}" ] || continue
  arch="${platform#linux/}"

  echo
  echo "==> building controller binaries for ${platform} (GOARCH=${arch})"

  # NOTE: deliberately no `--platform` on the container. The golang image runs
  # natively on the runner and GOARCH drives the output, so cross-compiling to
  # arm64 needs neither QEMU nor an arm64 container.
  docker run --rm \
    -v "${REPO_DIR}:/src" \
    -v "${CACHE_DIR}/gomod:/go/pkg/mod" \
    -v "${CACHE_DIR}/gobuild:/root/.cache/go-build" \
    -w /src \
    -e CGO_ENABLED=0 \
    -e GOOS=linux \
    -e GOARCH="${arch}" \
    -e PKG="${PKG}" \
    -e RELEASE="${RELEASE}" \
    -e COMMIT_SHA="${COMMIT_SHA}" \
    -e REPO_INFO="${REPO_INFO}" \
    "${GO_IMAGE}" \
    sh -c '
      set -eu
      ldflags="-buildid= -w -s \
        -X ${PKG}/version.RELEASE=${RELEASE} \
        -X ${PKG}/version.COMMIT=${COMMIT_SHA} \
        -X ${PKG}/version.REPO=${REPO_INFO}"
      build() {
        cmd="$1"; out="$2"
        echo "  go build ${PKG}/cmd/${cmd} -> rootfs/bin/${GOARCH}/${out}"
        go build -trimpath -ldflags="${ldflags}" -buildvcs=false \
          -o "rootfs/bin/${GOARCH}/${out}" "${PKG}/cmd/${cmd}"
      }
      build nginx         nginx-ingress-controller
      build dbg           dbg
      build waitshutdown  wait-shutdown
    '

  echo "==> built:"
  ls -l "${REPO_DIR}/rootfs/bin/${arch}/"
done

echo
echo "==> all controller binaries are in ${REPO_DIR}/rootfs/bin/"
find "${REPO_DIR}/rootfs/bin" -type f -printf '    %p (%s bytes)\n' | sort
