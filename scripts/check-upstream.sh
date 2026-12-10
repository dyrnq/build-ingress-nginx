#!/usr/bin/env bash
#
# Look for new controller releases upstream and build them.
#
# The upstream project publishes source tags and GitHub releases, but never
# container images, so every release has to be built here. This script is
# what the scheduled workflow runs: it finds the releases that are not built
# yet, records them in upstream.lock (the pinning that scripts/check-source.sh
# enforces) and dispatches build.yml for each of them -- one at a time, so
# that the next version can pick up the build cache the previous one left.
#
# The state is kept in two places that both survive a restart:
#
#   upstream.lock   which sources are approved. A tag that is not listed
#                   there is refused by the build, so recording a tag here
#                   is what makes it buildable.
#   the build runs  which versions were built, published or failed. The run
#                   name carries the version ("build controller-vX.Y.Z"), so
#                   the run list says what is done and how often a version
#                   has been tried.
#
# Only the versions from the frontier on are considered. The frontier is the
# newest version this repository ever started to build: a release that comes
# out later is a new version to build, not an invitation to go back and build
# the ones that were skipped years ago.
#
# A version counts as published only when the run succeeded *and* its "Push
# the images to Docker Hub" step succeeded -- a build that was dispatched
# with publish=false is not a publication.
#
# The publishing path this script drives: a new upstream tag is approved and
# the built images are published unattended, to the four Docker Hub
# repositories under the dyrnq namespace -- ingress-nginx-controller,
# controller, ingress-nginx-controller-chroot and controller-chroot -- under
# the version tag only. Never "latest", never the nginx base, and never
# anything outside those four repositories.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOCK_FILE="${REPO_ROOT}/upstream.lock"

UPSTREAM_REPO="chainguard-forks/ingress-nginx"
BUILD_WORKFLOW="build.yml"
PUBLISH_NAMESPACE="dyrnq"
# The identity the lock file commits are made with. A runner has no git
# identity of its own, so without this the commit fails with "Author
# identity unknown" -- and, because the commit is made inside a function
# that is called as a condition, the failure used to pass unnoticed. The
# same identity the workflow sets, so the two agree.
BOT_NAME="${BOT_NAME:-github-actions[bot]}"
BOT_EMAIL="${BOT_EMAIL:-github-actions[bot]@users.noreply.github.com}"
PUBLISH="true"
DRY_RUN="false"
FLOOR=""
MAX_ATTEMPTS=3
WAIT_TIMEOUT=330
JOB_TIMEOUT=330
POLL_INTERVAL=60
PLATFORMS="linux/amd64,linux/arm/v7,linux/arm64"

API="${GITHUB_API_URL:-https://api.github.com}"
TARGET_REPO="${GITHUB_REPOSITORY:-}"

while [ $# -gt 0 ]; do
  case "$1" in
    --upstream-repo) UPSTREAM_REPO="$2"; shift 2 ;;
    --build-workflow) BUILD_WORKFLOW="$2"; shift 2 ;;
    --publish-namespace) PUBLISH_NAMESPACE="$2"; shift 2 ;;
    --publish) PUBLISH="true"; shift ;;
    --no-publish) PUBLISH="false"; shift ;;
    --dry-run) DRY_RUN="true"; shift ;;
    --floor) FLOOR="$2"; shift 2 ;;
    --max-attempts) MAX_ATTEMPTS="$2"; shift 2 ;;
    --wait-timeout) WAIT_TIMEOUT="$2"; shift 2 ;;
    --job-timeout) JOB_TIMEOUT="$2"; shift 2 ;;
    -h|--help)
      sed -n '/^# Usage:/,/^$/p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "ERROR: unknown option '$1'" >&2
      exit 2
      ;;
  esac
done

die() {
  echo "ERROR: $*" >&2
  exit 1
}

if [ -z "${TARGET_REPO}" ]; then
  TARGET_REPO="$(git -C "${REPO_ROOT}" remote get-url origin |
    sed -E 's#^git@github\.com:##; s#^https?://github\.com/##; s#\.git$##')"
fi
[ -n "${TARGET_REPO}" ] || die "cannot tell which repository to dispatch the build in"

if [ -z "${GH_TOKEN:-}" ]; then
  die "GH_TOKEN is not set"
fi

# The end of the job: when this is passed, the remaining versions are left to
# the next run instead of being started too late to finish.
JOB_DEADLINE="$(( $(date -u +%s) + JOB_TIMEOUT * 60 ))"

# The API is talked to with curl rather than gh, because curl can retry: a
# scheduled job that dies on one flaky connection would otherwise wait a day
# before it looks at the releases again.
api_get() {
  curl -fsS --retry 6 --retry-all-errors --retry-delay 5 --retry-connrefused \
    -m 60 \
    -H "Authorization: Bearer ${GH_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    "${API}$1"
}

api_post() {
  curl -fsS --retry 6 --retry-all-errors --retry-delay 5 --retry-connrefused \
    -m 60 \
    -X POST \
    -H "Authorization: Bearer ${GH_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    -H "Content-Type: application/json" \
    -d "$2" \
    "${API}$1"
}

SUMMARY=()

say() {
  echo "$*"
  SUMMARY+=("$*")
}

# --- the upstream releases -------------------------------------------------

say "==> watching ${UPSTREAM_REPO} (publish=${PUBLISH}, dry-run=${DRY_RUN})"

releases="$(api_get "/repos/${UPSTREAM_REPO}/releases?per_page=100")" ||
  die "cannot read the releases of ${UPSTREAM_REPO}"

# Only the released versions are built: a draft is not finished, and a
# prerelease is not meant to be shipped.
mapfile -t tags < <(
  echo "${releases}" | jq -r '
    .[]
    | select(.draft == false and .prerelease == false)
    | select(.tag_name | startswith("controller-"))
    | .tag_name' | sort -V
)

while read -r skipped; do
  [ -n "${skipped}" ] || continue
  say "    skipping prerelease ${skipped}"
done < <(echo "${releases}" | jq -r '
  .[]
  | select(.prerelease == true)
  | select(.tag_name | startswith("controller-"))
  | .tag_name')

[ "${#tags[@]}" -gt 0 ] || die "no controller releases found in ${UPSTREAM_REPO}"

# The commit a tag resolves to. It is asked for only when a version is about
# to be built, so a run that finds nothing to do costs no extra calls. The
# commit API peels an annotated tag, so the answer is the commit that the
# checkout ends up at -- the same thing scripts/check-source.sh compares
# against the lock file.
declare -A TAG_SHA
resolve_sha() {
  local tag="$1"
  if [ -n "${TAG_SHA[${tag}]:-}" ]; then
    printf '%s\n' "${TAG_SHA[${tag}]}"
    return 0
  fi
  local sha
  sha="$(api_get "/repos/${UPSTREAM_REPO}/commits/${tag}" | jq -r '.sha // empty')" || sha=""
  [ -n "${sha}" ] || return 1
  TAG_SHA["${tag}"]="${sha}"
  printf '%s\n' "${sha}"
}

# --- the approved sources and the build history -----------------------------

declare -A LOCK_SHA
while read -r repo tag sha _; do
  case "${repo:-}" in ''|'#'*) continue ;; esac
  LOCK_SHA["${tag}"]="${sha}"
done < "${LOCK_FILE}"

runs_json="$(api_get "/repos/${TARGET_REPO}/actions/workflows/${BUILD_WORKFLOW}/runs?per_page=100")" ||
  die "cannot read the runs of ${BUILD_WORKFLOW} in ${TARGET_REPO}"

# The runs of one version, oldest first.
runs_of() {
  echo "${runs_json}" | jq -r --arg n "build $1" '
    [.workflow_runs[] | select(.name == $n)]
    | sort_by(.id)
    | .[]
    | [.id, .status, (.conclusion // ""), .created_at] | @tsv'
}

# The steps of a run. They are fetched once per run and kept, because the
# questions below all ask about the same steps.
declare -A RUN_JOBS
run_jobs() {
  local run_id="$1"
  if [ -z "${RUN_JOBS[${run_id}]:-}" ]; then
    RUN_JOBS["${run_id}"]="$(api_get "/repos/${TARGET_REPO}/actions/runs/${run_id}/jobs?per_page=100")" ||
      return 1
  fi
  printf '%s\n' "${RUN_JOBS[${run_id}]}"
}

# Whether a run published the images. A run that was dispatched with
# publish=false has no such step, and that is not a publication.
published_by_run() {
  local conclusion
  conclusion="$(run_jobs "$1" |
    jq -r '[.jobs[].steps[]? | select(.name == "Push the images to Docker Hub") | .conclusion] | first // "missing"')" ||
    return 1
  [ "${conclusion}" = "success" ]
}

# Whether a run got as far as building. A run that failed the source check
# built nothing, so it is not an attempt to build the version: counting it
# would let a failure of the approval step use up the retry budget of the
# version it was meant to build.
started_building() {
  local conclusion
  conclusion="$(run_jobs "$1" |
    jq -r '[.jobs[].steps[]? | select(.name == "Check the source tree against upstream.lock") | .conclusion] | first // "missing"')" ||
    return 1
  [ "${conclusion}" = "success" ]
}

# The versions this repository ever published. Their newest one is the
# frontier: a release that comes out after it is a new version, the ones
# before it are history. Published, not merely attempted -- a build that
# failed tells nothing about which versions exist, and a run that was
# dispatched by hand with a mistyped tag must not push the frontier into
# the future.
declare -A RUN_PUBLISHED
run_published() {
  local run_id="$1"
  case "${RUN_PUBLISHED[${run_id}]:-}" in
    yes) return 0 ;;
    no) return 1 ;;
  esac
  if published_by_run "${run_id}"; then
    RUN_PUBLISHED["${run_id}"]="yes"
    return 0
  fi
  RUN_PUBLISHED["${run_id}"]="no"
  return 1
}

published_versions=()
while IFS=$'\t' read -r run_id name status conclusion; do
  [ "${status}" = "completed" ] && [ "${conclusion}" = "success" ] || continue
  run_published "${run_id}" || continue
  version="${name#build controller-}"
  case "${version}" in
    v*) published_versions+=("${version}") ;;
  esac
done < <(echo "${runs_json}" | jq -r '
  .workflow_runs[]
  | [.id, .name, .status, (.conclusion // "")] | @tsv')

if [ -z "${FLOOR}" ]; then
  if [ "${#published_versions[@]}" -gt 0 ]; then
    FLOOR="$(printf '%s\n' "${published_versions[@]}" | sort -V | tail -1)"
  else
    # Nothing was ever published here: the newest approved source is the
    # frontier.
    FLOOR="$(printf '%s\n' "${!LOCK_SHA[@]}" | sed -n 's/^controller-\(v.*\)$/\1/p' | sort -V | tail -1)"
  fi
fi
[ -n "${FLOOR}" ] || die "cannot tell which versions to consider"

say "==> considering ${FLOOR} and newer"

# The versions of the upstream releases that are not older than the frontier.
# The comparison runs on a version-sorted list, so that v1.15.10 is newer
# than v1.15.9.
mapfile -t candidates < <(
  {
    printf '%s\n' "${FLOOR}"
    for tag in "${tags[@]}"; do printf '%s\n' "${tag#controller-}"; done
  } | sort -V -u | awk -v f="${FLOOR}" '$0 == f { seen = 1 } seen { print }'
)

older=()
for tag in "${tags[@]}"; do
  version="${tag#controller-}"
  if ! printf '%s\n' "${candidates[@]}" | grep -qxF "${version}"; then
    older+=("${version}")
  fi
done
if [ "${#older[@]}" -gt 0 ]; then
  say "    ${#older[@]} release(s) are older than ${FLOOR} and are not built again"
fi

# --- approving a source -----------------------------------------------------

# Record the tag and its commit in upstream.lock, which is what makes the
# build accept it. The commit is the one the tag resolves to right now, so a
# tag that is moved later is refused by the build rather than silently
# changing what is compiled.
approve() {
  local tag="$1" sha="$2"

  if [ -n "${LOCK_SHA[${tag}]:-}" ]; then
    if [ "${LOCK_SHA[${tag}]}" != "${sha}" ]; then
      say "    ${tag} is recorded as ${LOCK_SHA[${tag}]} but upstream resolves it to ${sha}"
      say "    The tag was moved -- not building it."
      return 1
    fi
    return 0
  fi

  if [ "${DRY_RUN}" = "true" ]; then
    say "    would record ${tag} ${sha} in upstream.lock"
    LOCK_SHA["${tag}"]="${sha}"
    return 0
  fi

  local tmp
  tmp="$(mktemp)"
  # The header of the lock file stays as it is, apart from the date.
  sed -n '1,/^$/p' "${LOCK_FILE}" > "${tmp}"
  sed -i "s|^# Recorded from the GitHub API on .*|# Recorded from the GitHub API on $(date -u +%F).|" "${tmp}"
  {
    grep -v '^[[:space:]]*#' "${LOCK_FILE}" | grep -v '^[[:space:]]*$'
    echo "${UPSTREAM_REPO} ${tag} ${sha}"
  } | sort -V -r >> "${tmp}"
  printf '\n' >> "${tmp}"
  cat "${tmp}" > "${LOCK_FILE}"
  rm -f "${tmp}"

  git -C "${REPO_ROOT}" add "${LOCK_FILE}"
  # The identity is given on the command line rather than left to the
  # repository configuration, because a runner has neither. And the result
  # is checked: approve() is called as a condition, and bash turns "set -e"
  # off inside a function that is called that way, so a failed commit would
  # otherwise be stepped over and the lock file would not be recorded.
  if ! git -C "${REPO_ROOT}" \
    -c user.name="${BOT_NAME}" \
    -c user.email="${BOT_EMAIL}" \
    commit -q -m "Record ${tag} as an approved build source" \
    -m "Recorded by scripts/check-upstream.sh from the ${UPSTREAM_REPO} releases API." \
    -m "Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"; then
    echo "ERROR: cannot record ${tag} in ${LOCK_FILE}" >&2
    return 1
  fi

  if ! git -C "${REPO_ROOT}" push origin HEAD:main; then
    # Somebody else pushed in the meantime -- replay our commit on top.
    git -C "${REPO_ROOT}" pull --rebase origin main
    if ! git -C "${REPO_ROOT}" push origin HEAD:main; then
      echo "ERROR: cannot push ${LOCK_FILE} to origin/main" >&2
      return 1
    fi
  fi

  LOCK_SHA["${tag}"]="${sha}"
  say "    recorded ${tag} ${sha} in upstream.lock"
}

# --- dispatching a build ----------------------------------------------------

dispatch() {
  local tag="$1" version="$2"
  local payload
  payload="$(jq -n \
    --arg repo "${UPSTREAM_REPO}" \
    --arg tag "${tag}" \
    --arg version "${version}" \
    --arg platforms "${PLATFORMS}" \
    --arg ns "${PUBLISH_NAMESPACE}" \
    --arg publish "${PUBLISH}" \
    '{
       ref: "main",
       inputs: {
         upstream_repo: $repo,
         upstream_tag: $tag,
         image_tag: $version,
         platforms: $platforms,
         build_chroot: "true",
         publish: $publish,
         publish_namespace: $ns
       }
     }')"

  api_post "/repos/${TARGET_REPO}/actions/workflows/${BUILD_WORKFLOW}/dispatches" "${payload}" ||
    return 1
}

# Wait for the run of a version to show up and to finish. The run is
# identified by its name and by the time it was created, because the dispatch
# itself does not return an id.
wait_for_run() {
  local tag="$1" since="$2" deadline="$3"
  local run_id="" status="" conclusion=""

  while [ "$(date -u +%s)" -lt "${deadline}" ]; do
    if [ -z "${run_id}" ]; then
      run_id="$(api_get "/repos/${TARGET_REPO}/actions/workflows/${BUILD_WORKFLOW}/runs?event=workflow_dispatch&per_page=30" |
        jq -r --arg n "build ${tag}" --arg since "${since}" '
          [.workflow_runs[] | select(.name == $n and .created_at >= $since)]
          | sort_by(.id) | last | .id // empty')"
      if [ -z "${run_id}" ]; then
        sleep 15
        continue
      fi
      say "    run ${run_id} is queued"
    fi

    status="$(api_get "/repos/${TARGET_REPO}/actions/runs/${run_id}" | jq -r '.status')"
    if [ "${status}" = "completed" ]; then
      conclusion="$(api_get "/repos/${TARGET_REPO}/actions/runs/${run_id}" | jq -r '.conclusion // ""')"
      break
    fi
    sleep "${POLL_INTERVAL}"
  done

  if [ -z "${run_id}" ]; then
    say "    the run did not show up before the timeout"
    return 1
  fi
  if [ "${status}" != "completed" ]; then
    say "    run ${run_id} is still going (${status}); it keeps running on its own"
    return 2
  fi
  say "    run ${run_id} finished: ${conclusion}"
  [ "${conclusion}" = "success" ]
}

# --- the versions -----------------------------------------------------------

failed=()
stopped=""

for tag in "${tags[@]}"; do
  version="${tag#controller-}"

  printf '%s\n' "${candidates[@]}" | grep -qxF "${version}" || continue

  if [ "$(date -u +%s)" -gt "${JOB_DEADLINE}" ]; then
    stopped="the time for this run was up"
    break
  fi

  say ""
  say "==> ${tag} (${version})"

  while true; do
    attempts=0
    published=0
    running=""

    while IFS=$'\t' read -r run_id status conclusion _; do
      [ -n "${run_id:-}" ] || continue
      if [ "${status}" = "completed" ] && [ "${conclusion}" = "success" ] &&
         run_published "${run_id}"; then
        published=1
      fi
      if [ "${status}" != "completed" ]; then
        # A run that is still going counts: it is an attempt in progress.
        running="${run_id}"
        attempts=$((attempts + 1))
      elif started_building "${run_id}"; then
        attempts=$((attempts + 1))
      fi
    done < <(runs_of "${tag}")

    if [ "${published}" = "1" ]; then
      say "    already published"
      break
    fi

    if [ -n "${running}" ]; then
      say "    run ${running} is still building; waiting for it"
      wait_until="$(( $(date -u +%s) + WAIT_TIMEOUT * 60 ))"
      if [ "${wait_until}" -gt "${JOB_DEADLINE}" ]; then
        wait_until="${JOB_DEADLINE}"
      fi
      wait_for_run "${tag}" "1970-01-01T00:00:00Z" "${wait_until}" || true
      runs_json="$(api_get "/repos/${TARGET_REPO}/actions/workflows/${BUILD_WORKFLOW}/runs?per_page=100")"
      # A run that is still going after the wait is left to finish on its own.
      while IFS=$'\t' read -r run_id status conclusion _; do
        [ -n "${run_id:-}" ] || continue
        if [ "${status}" != "completed" ]; then
          running="${run_id}"
        fi
      done < <(runs_of "${tag}")
      if [ -n "${running}" ]; then
        say "    run ${running} is still going; leaving it alone"
        break
      fi
      continue
    fi

    if [ "${attempts}" -ge "${MAX_ATTEMPTS}" ]; then
      say "    ${attempts} attempts already, giving up on this version"
      failed+=("${tag}")
      break
    fi

    if ! sha="$(resolve_sha "${tag}")"; then
      say "    cannot read the commit that ${tag} resolves to"
      failed+=("${tag}")
      break
    fi

    if ! approve "${tag}" "${sha}"; then
      failed+=("${tag}")
      break
    fi

    if [ "${DRY_RUN}" = "true" ]; then
      say "    would dispatch ${BUILD_WORKFLOW} for ${tag} (publish=${PUBLISH})"
      break
    fi

    since="$(date -u -d '-2 minutes' +%Y-%m-%dT%H:%M:%SZ)"
    say "    dispatching ${BUILD_WORKFLOW} for ${tag}"
    if ! dispatch "${tag}" "${version}"; then
      say "    the dispatch was refused"
      failed+=("${tag}")
      break
    fi

    deadline="$(( $(date -u +%s) + WAIT_TIMEOUT * 60 ))"
    if [ "${deadline}" -gt "${JOB_DEADLINE}" ]; then
      deadline="${JOB_DEADLINE}"
    fi
    if wait_for_run "${tag}" "${since}" "${deadline}"; then
      runs_json="$(api_get "/repos/${TARGET_REPO}/actions/workflows/${BUILD_WORKFLOW}/runs?per_page=100")"
      break
    fi

    # The run failed or is still going. Either way it is retried by a later
    # run, not right now: the budget of this one is nearly spent.
    runs_json="$(api_get "/repos/${TARGET_REPO}/actions/workflows/${BUILD_WORKFLOW}/runs?per_page=100")"
    say "    leaving this version to the next run"
    failed+=("${tag}")
    break
  done

  if [ -n "${stopped}" ]; then
    break
  fi
done

say ""
if [ -n "${stopped}" ]; then
  say "==> stopped: ${stopped}"
fi
if [ "${#failed[@]}" -gt 0 ]; then
  say "==> not published: ${failed[*]}"
else
  say "==> everything is published"
fi

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "## Upstream check"
    echo
    echo '```'
    printf '%s\n' "${SUMMARY[@]}"
    echo '```'
  } >> "${GITHUB_STEP_SUMMARY}"
fi

[ "${#failed[@]}" -eq 0 ]
