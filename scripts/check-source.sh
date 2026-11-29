#!/usr/bin/env bash
#
# Verify that the checked out source tree is an approved build source.
#
# The build compiles and runs code from the upstream tree, so the source is
# pinned: only a repository/tag pair that is listed in upstream.lock is
# accepted, and only when the checkout resolves to exactly the recorded
# commit. A tag that is not listed, or a tag that has been moved since it was
# recorded, fails here instead of silently compiling something else.
#
# Usage: check-source.sh <repo> <tag> <source-dir>

set -euo pipefail

REPO="${1:?usage: check-source.sh <repo> <tag> <source-dir>}"
TAG="${2:?usage: check-source.sh <repo> <tag> <source-dir>}"
DIR="${3:?usage: check-source.sh <repo> <tag> <source-dir>}"

LOCK_FILE="${LOCK_FILE:-$(cd "$(dirname "$0")/.." && pwd)/upstream.lock}"

if [ ! -f "${LOCK_FILE}" ]; then
  echo "ERROR: lock file ${LOCK_FILE} not found" >&2
  exit 1
fi

EXPECTED="$(awk -v r="${REPO}" -v t="${TAG}" '$1 == r && $2 == t { print $3 }' "${LOCK_FILE}")"

if [ -z "${EXPECTED}" ]; then
  echo "ERROR: '${REPO}' at tag '${TAG}' is not listed in ${LOCK_FILE}" >&2
  echo "Record it there -- repository, tag and commit -- before building it." >&2
  exit 1
fi

ACTUAL="$(git -C "${DIR}" rev-parse HEAD)"

if [ "${ACTUAL}" != "${EXPECTED}" ]; then
  echo "ERROR: ${REPO}@${TAG} resolves to ${ACTUAL}," >&2
  echo "       but ${EXPECTED} is the approved commit. The tag was moved." >&2
  echo "       Refusing to build." >&2
  exit 1
fi

echo "==> source OK: ${REPO}@${TAG} -> ${ACTUAL}"
