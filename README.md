# build-ingress-nginx

Rebuild the ingress-nginx controller image from the source tree that
`chainguard-forks/ingress-nginx` publishes, with the nginx base compiled from
source so that it carries the CVE patch stack.

The point is to get the **NGINX2Root security fixes**. The upstream fork
publishes source tags and Helm charts, never container images, so those fixes
are not obtainable from any public registry today.

**Status: build first.** The pipeline compiles and verifies the images.
Publishing is opt-in: the workflow only pushes when the dispatch sets
`publish=true`. See [Publishing](#5-publishing).

**Status: watched.** A scheduled workflow checks the upstream releases every
day and builds what is new, unattended -- it approves the new tag, starts the
build and publishes the images. See
[The daily upstream check](#43-the-daily-upstream-check).

---

## 1. Why rebuild at all

### 1.1 Where the upstream publish chain stands (measured 2026-12-02)

| Location | State | How it was checked |
|---|---|---|
| `chainguard-forks/ingress-nginx` tags | `controller-v1.15.0` ... `controller-v1.15.18`, all 19 present | `GET /repos/chainguard-forks/ingress-nginx/git/matching-refs/tags/controller-v1.15` |
| GitHub Releases on that fork | only from `controller-v1.15.2` onwards; `v1.15.0`/`v1.15.1` have tags but no release | `GET /repos/chainguard-forks/ingress-nginx/releases/tags/<tag>` |
| `registry.k8s.io/ingress-nginx/controller` | 231 tags; the 1.15.x line has **only** `v1.15.0` (2026-03-09) and `v1.15.1` (2026-03-19) | `skopeo list-tags` |
| `registry.k8s.io/ingress-nginx/charts/ingress-nginx` | 48 tags, up to `v4.15.1` | same |
| `registry.k8s.io/ingress-nginx/nginx` | up to `v2.2.9`; `v2.2.25` / `v2.2.26` **do not exist** | same |
| `us-central1-docker.pkg.dev/k8s-staging-images/ingress-nginx/*` | publicly readable, but **every sub-repository has 0 tags** | `GET /v2/token?scope=...:pull`, then `GET .../tags/list?n=1000` |
| Docker Hub `chainguard/ingress-nginx` | repository does not exist | `skopeo list-tags` |
| `cgr.dev` / `ghcr.io` | 403, authentication required (commercial subscription) | `skopeo inspect` |

> How the empty staging GAR was proven to be empty rather than unreadable:
> the sibling repositories `kube-apiserver`, `pause` and
> `kube-controller-manager` in the same project return **401 UNAUTHORIZED**
> (private), while `ingress-nginx/*` returns **200 with `tags: []`** -- a
> public repository that has nothing in it.

### 1.2 Where the promote pipeline stopped

Commit history of
`kubernetes/k8s.io/registry.k8s.io/images/k8s-staging-ingress-nginx/images.yaml`:

```
2026-03-19  99c5b5ec  Ingress NGINX: Promote Controller v1.15.1/v1.14.5/v1.13.9.
2026-03-09  0069e4e9  Ingress NGINX: Promote Controller v1.15.0/v1.14.4/v1.13.8.
2026-03-09  68cc1152  Ingress NGINX: Promote Chart v4.15.0/v4.14.4/v4.13.8.
```

**Promotes for ingress-nginx stopped on 2026-03-19.** The `kubernetes/k8s.io`
repository itself is still active (it promoted other projects on 2026-11-27),
so it is this one pipeline that broke, not the promote infrastructure.

The timeline lines up one to one with the fork's tag dates:

| Date | Fork tag | Promoted | Artefact available |
|---|---|---|---|
| 2026-03-09 | `controller-v1.15.0` / `helm-chart-4.15.0` | yes | yes |
| 2026-03-19 | `controller-v1.15.1` / `helm-chart-4.15.1` | yes | yes |
| 2026-03-27 | `controller-v1.15.2` | no | no |
| 2026-05-27 | `controller-v1.15.6` | no | no |
| 2026-11-18 | `controller-v1.15.16` | no | no |
| 2026-11-30 | `controller-v1.15.17` | no | no |
| 2026-12-02 | `controller-v1.15.18` | no | no |

### 1.3 The fork does not build images either

`.github/workflows/controller-release.yml` in the fork only creates tags and
GitHub Releases. It never builds or pushes an image. Its own comment says:

> Only release if something that ends up in **the packages built from a
> release tag** changed: Go code, the go.mod and go.sum of the shipped
> modules ..., **the nginx patch stack**, ...
> **build.sh and images/nginx/TAG are not built from**; use the force input to
> release a change to them.

It exchanges a GitHub token for a Chainguard identity with `octo-sts/action`,
which means the image build happens in **Chainguard's internal systems**, not
in any public repository.

The commit that carries the backport is:

```
29e7c87140a9d88ffd3cf26ff07852bb81dc0a4a  2026-11-18
fix(nginx): backport the nginx 1.30.7 security fixes ("NGINX2Root" and others) onto 1.27.1 (#67)
```

It is an ancestor of every tag this project builds. The newest one,
`controller-v1.15.18` (`63bf40738f2b82e974ce795eee036ac95ad5c204`), is nine
commits ahead of it and touches no file under `images/nginx/` -- only Go
dependencies, the CI, the controller's Lua configuration, tests and the
release tooling -- so the nginx base it builds is the same base as
v1.15.16's.

---

## 2. The image is two layers

```
localhost:5000/ingress-nginx-controller:v1.15.18      <- final artefact
  FROM localhost:5000/nginx:v2.2.26                    <- Layer 1: compiled here (slow)
       FROM alpine:3.23.3@sha256:2510918...
       images/nginx/rootfs/build.sh (631 lines): luajit2 + njs + opentelemetry-cpp
           + mimalloc + ssdeep + ModSecurity v3 + CRS + ~20 lua/openssl modules
           + nginx 1.27.1 + patches 35..58
  + COPY rootfs/bin/<arch>/{nginx-ingress-controller,dbg,wait-shutdown}
                                                         <- Layer 2: Go build (fast)
```

`rootfs/Dockerfile` takes the base as a parameter (`ARG BASE_IMAGE` /
`FROM ${BASE_IMAGE}`), so no upstream file has to be patched.

**The base must be compiled.** The CVE patches are applied by `build.sh`
while nginx itself is being compiled, so there is no prebuilt base image that
carries them.

**The base does not have to be published.** The controller image copies the
base's layers into itself, so it is self-contained. Publication only needs the
controller images.

---

## 3. Layout

```
.
├── .github/workflows/
│   ├── build.yml                 # the pipeline
│   └── check-latest.yml          # the daily upstream check
├── buildkitd.toml                # lets the builder pull from the local registry over http
├── buildx.sh                     # builds the three images
├── upstream.lock                 # approved source repositories/tags and their commits
├── scripts/
│   ├── check-source.sh           # verifies the checkout against upstream.lock
│   ├── check-upstream.sh         # finds new upstream releases and starts their builds
│   ├── build-controller-bin.sh   # Layer 2: cross-compiles the controller binaries
│   ├── publish.sh                # copies the built images to Docker Hub
│   └── verify-image.sh           # checks the manifest list / nginx version / labels
├── Makefile                      # runs the same steps locally
└── README.md
```

### The source tree is pinned

The build compiles and runs code from the upstream tree, so the source is
pinned. `upstream.lock` records, for every approved repository/tag pair, the
commit it must resolve to:

```
chainguard-forks/ingress-nginx controller-v1.15.18 63bf40738f2b82e974ce795eee036ac95ad5c204
```

`scripts/check-source.sh` fails the build when the requested pair is not in
the lock file, and also when the checkout does not resolve to the recorded
commit -- a tag that was moved after it was recorded does not get built.

Note that the upstream tag is `controller-v1.15.18` while the image tag is
`v1.15.18`; the workflow derives the image tag by dropping the `controller-`
prefix.

### How the base tag relates to the controller version

It is not a matrix, and the two are not free-floating either:

- The **content** of the base is fixed by the upstream tree. `controller-v1.15.18`
  carries `images/nginx/TAG` = `v2.2.26` plus patches 35..58, so building it
  produces exactly that base, whatever it is called.
- The `nginx_base_tag` input only decides the **name** the base gets in the
  local registry. It is therefore derived from `images/nginx/TAG` by default
  and only exists as an override — otherwise building `controller-v1.15.15`
  (base `v2.2.25`) while leaving the input at `v2.2.26` would produce a
  correctly built but mislabelled base.
- The same applies to `image_tag`: it defaults to the upstream tag without the
  `controller-` prefix, and the controller binaries are stamped with that as
  `RELEASE`.

### Why a local registry

`buildx.sh` writes to `localhost:5000` and to nothing else. The workflow
starts a throwaway `registry:2` container for that, and the controller build
needs the base to be *in* a registry, because the controller image is built
`FROM` it.

The builder shares the host network (`driver-opt network=host`), otherwise
`localhost:5000` inside the builder would be the builder container itself.
`buildkitd.toml` declares that registry as insecure, since it speaks plain
HTTP.

The registry is published on `127.0.0.1:5000` only, so it stays on the
runner's loopback and is not reachable from outside the runner.

---

## 4. Usage

### 4.1 GitHub Actions

The workflow is `workflow_dispatch`-triggered. Inputs:

| Input | Default | Meaning |
|---|---|---|
| `upstream_repo` | `chainguard-forks/ingress-nginx` | source repository |
| `upstream_tag` | `controller-v1.15.18` | source tag (must be listed in `upstream.lock`) |
| `image_tag` | *(derived)* | tag of the built image; defaults to the upstream tag without `controller-` |
| `nginx_base_tag` | *(derived)* | tag of the rebuilt nginx base; defaults to the `images/nginx/TAG` of the upstream tag |
| `platforms` | `linux/amd64,linux/arm/v7,linux/arm64` | target architectures |
| `build_chroot` | `true` | also build the chroot variant |
| `publish` | `false` | also push the images to Docker Hub |
| `publish_namespace` | `dyrnq` | Docker Hub namespace to push into |
| `publish_tag` | *(derived)* | tag to push under; defaults to the image tag |

The secrets `DOCKER_USERNAME` and `DOCKER_PASSWORD` are only needed when
`publish` is `true`.

Each run is titled after the version it builds -- `build controller-v1.15.18`
-- so the run list shows which version is in flight instead of just "build".
That is the workflow's `run-name`, which can use the dispatch inputs.

### 4.2 Locally

```bash
make clone            # fetch the source tree
make registry         # start the throwaway local registry
make qemu             # QEMU for the cross-architecture builds
make base             # compile the nginx base (slow)
make bin              # cross-compile the controller binaries
make controller       # build the controller image
make verify           # check the manifest list and the bundled nginx
make smoke            # run the whole plumbing against a fake source tree
make publish          # copy the built images to Docker Hub
```

The architectures are `linux/amd64`, `linux/arm/v7` and `linux/arm64` -- the
same three that upstream's `v1.15.1` ships.

`make controller` and `make chroot` depend on `make base`, so the base is
never missing -- and `make base` is skipped when the base is already in the
local registry **for the same platform set** (a base that was built for
other platforms does not count), because recompiling it takes hours.

The build targets start the local registry themselves -- it is a
prerequisite, not a step you have to remember.

`make smoke` builds the fake source tree in `.smoke/` instead of the real
one: no nginx compilation and no Go build, just the image plumbing (the
multi-architecture builds, the local registry, the manifest list). It needs
the fake tree to exist; it is not tracked by git.

### 4.3 The daily upstream check

`.github/workflows/check-latest.yml` runs every day at 03:23 UTC and looks
at the GitHub releases of `chainguard-forks/ingress-nginx`. A release whose
tag starts with `controller-` and is not a prerelease is a version that has
to be built here, so the check starts that build -- and publishes it, without
anybody having to notice the release.

The work is done by `scripts/check-upstream.sh`:

1. **Find the frontier.** Only the versions from the newest version that was
   ever built here on are considered. A release that comes out later is a new
   version; the older ones (`v1.15.2` ... `v1.15.7`, which were never built
   here) are history and are not built again.
2. **Decide what is left to do.** The build runs are the history: a version
   counts as published when its run succeeded *and* its "Push the images to
   Docker Hub" step succeeded. A version that has been built three times
   without being published is given up on. Only runs that got past the
   source check count as attempts: a run that was refused before it built
   anything did not try to build the version (see pitfall 13).
3. **Approve the source.** The tag and the commit it resolves to are written
   to `upstream.lock` and committed. That is what makes `check-source.sh`
   accept the source, and a tag that is moved afterwards is refused. The
   commit is made as `github-actions[bot]`, because a runner has no git
   identity of its own (see pitfall 13).
4. **Build and publish.** `build.yml` is dispatched with `publish=true`, and
   the check waits for the run to finish.

One version is built at a time, because buildkit imports one cache manifest
per scope per build: the version built last is the one whose nginx tree the
next version can restore instead of compiling it again (see pitfall 10).

The publishing targets are fixed: the four Docker Hub repositories under
`dyrnq`, under the version tag only -- never `latest`, never the nginx base,
and never anything outside those four.

The check can also be started by hand, which is what to do when a release
comes out at a time when waiting for the schedule is not good enough:

| Input | Default | Meaning |
|---|---|---|
| `publish` | `true` | publish the images while building them |
| `dry_run` | `false` | only report what would be built |

The same is possible locally, which is the way to see what the check would
do before letting it near a release:

```bash
GH_TOKEN=... scripts/check-upstream.sh --dry-run
```

---

## 5. Publishing

Publishing is implemented but **off by default**: the workflow only pushes
when it is dispatched with `publish=true`. The daily upstream check is the
one exception -- it dispatches with `publish=true`, because a version that
is built but not published is a version nobody can use.

The publish step comes *after* the build, so the Docker Hub session is fresh.
That is the reason for the `dyrnq/docker-jenkins` pattern (build without
pushing, log in, then push): a **Docker Hub login does not survive a long
build** -- the nginx base takes hours to compile under QEMU, and the session
expires long before that. Here the build already happened, so the login
happens right before the push and the session is new by construction.

`scripts/publish.sh` copies the images out of the local registry; nothing is
rebuilt. The copy goes through the builder (`docker buildx imagetools
create`) rather than through the docker CLI, because the local registry
speaks plain http and it is the builder that is configured for that
(buildkitd.toml).

| Source (local registry) | Destination (Docker Hub) |
|---|---|
| `ingress-nginx-controller:<version>` | `dyrnq/ingress-nginx-controller:<version>` |
| `ingress-nginx-controller:<version>` | `dyrnq/controller:<version>` |
| `ingress-nginx-controller-chroot:<version>` | `dyrnq/ingress-nginx-controller-chroot:<version>` |
| `ingress-nginx-controller-chroot:<version>` | `dyrnq/controller-chroot:<version>` |

The tag is the image tag (`v1.15.18` by default) -- the same name upstream
uses, so the charts only need the tag, not a new repository. `latest` is not
published. The chroot rows only happen when the chroot variant was built.

The nginx base needs **no repository of its own** -- the controller image
contains it. Since it is never published, the plain `nginx` name in the local
registry occupies nothing on Docker Hub. Should a base image ever need to be
published, it should not be called `nginx`; `ingress-nginx-base-nginx`
(mirroring the upstream `ingress-nginx/nginx` layout) would be the better
choice. The `smoke:alpine` canary from the connectivity check is not
published either.

The secrets `DOCKER_USERNAME` and `DOCKER_PASSWORD` have to exist in the
repository; the workflow uses them for the login step and nothing else.

Locally:

```bash
docker login                  # the credentials are read from the docker config
make publish                  # PUBLISH_NAMESPACE / PUBLISH_TAG override the defaults
DRY_RUN=true make publish     # only prints what would be published
```

### One caveat about the copy workflow

`dyrnq/image_sync` has `copy-ingress-nginx-controller.yml`, which copies
`registry.k8s.io/ingress-nginx/controller` to
`docker.io/dyrnq/ingress-nginx-controller` -- all of its tags, on a schedule.
Today upstream only has `v1.15.0` and `v1.15.1`, so it does not touch
`v1.15.18`. If the upstream promote pipeline ever revives and publishes a
`v1.15.18`, that workflow would replace the image built here with the
upstream one. Whether that matters depends on whether upstream's own
`v1.15.18` carries the NGINX2Root patches -- the backport lives in the
`chainguard-forks` tree, so `kubernetes/ingress-nginx` probably does not have
it. If that happens, publish under a different tag (for example
`v1.15.18-ngx2root`) or take the repository out of the copy workflow.

---

## 6. Known pitfalls (all confirmed)

1. **The `TAG` file is stuck at `v1.15.5`** -- even on the `controller-v1.15.18`
   tag. Running upstream's `make image` as-is therefore produces the wrong
   tag. This project bypasses the Makefile and passes `--build-arg` itself.
2. **`NGINX_BASE` points at `registry.k8s.io/ingress-nginx/nginx:v2.2.8`**, and
   that repository only goes up to `v2.2.9`; `v2.2.26` was never published --
   so the base has to be built.
3. **`rootfs/.gitignore` excludes `bin/*`** -- a fresh checkout has no
   binaries, they have to be generated. But `rootfs/.dockerignore` excludes
   **only** `Dockerfile` and `.dockerignore`, so `bin/` does end up in the
   build context.
4. **`rootfs/Dockerfile` uses `COPY bin/${TARGETARCH}/...`** -- `TARGETARCH` is
   injected per platform by buildx, so the binaries for **all** target
   architectures have to exist under `rootfs/bin/` at once. That is what
   makes a single multi-architecture build work.
5. **`linux/arm/v7` is `GOARCH=arm` plus `GOARM=7`** -- the variant is not
   part of `GOARCH` (`go build` rejects `arm/v7` with "unsupported
   GOOS/GOARCH pair"), and `TARGETARCH` for that platform is `arm`, so the
   arm binaries belong in `rootfs/bin/arm`, not in `rootfs/bin/arm/v7`.
   Upstream does the same: its Makefile builds with `ARCH=arm` and publishes
   `linux/arm`, which normalises to `linux/arm/v7`.
6. **Do not put `--platform` on the Go build container** -- `CGO_ENABLED=0`
   plus `GOARCH` cross-compiles natively; adding it would mean running an
   arm64 container under QEMU, which is much slower.
7. **The repository has no vendor directory** -- the Go build needs network
   access to fetch modules.
8. **The base images were checked**: the manifest-list digest of
   `alpine:3.23.3` is identical to the `sha256:25109184c71bdad752c8312a8623239686a9a2071e8825f20acb8f2198c3f659`
   that upstream's Dockerfile pins, and `golang:1.26.2-alpine3.23` exists and
   supports amd64/arm/arm64.
9. **`docker manifest create` does not work against the local registry** -- it
   talks HTTPS to it and fails with "no such manifest".
   `docker buildx imagetools create` goes through the builder, which knows
   the registry is insecure, and it keeps the platform variants
   (`linux/arm/v7` stays `linux/arm/v7`).
10. **The nginx base is cached -- but only against the version built last.**
    The base build *is* reproducible from the cache: the cache key of the
    `RUN` step is the parent chain plus the command text, so what
    `apk update && apk upgrade` would install today does not enter it, and a
    build with the same `images/nginx/rootfs` tree restores the previous base
    byte for byte. What limits that is buildkit's importer: it reads **one**
    manifest per scope per build step, the most recently exported one. The
    base is therefore a cache hit only when the tree being built is the tree
    of the version that was built last -- v1.15.18 hit (3 seconds instead of
    2h32m, every layer `CACHED`), because v1.15.17 had the same tree; and
    v1.15.17 missed, because the second-round builds of
    v1.15.9/11/13/15 had exported a different tree after v1.15.16 did. A
    miss costs 2h29m to 4h31m, almost all of it the arm platforms under
    QEMU. GitHub's 10 GB per-repository limit also evicts the older
    entries.
11. **A release is not a version to build.** The upstream releases start at
    `controller-v1.15.2` and the tags go back to `controller-v1.15.0`, while
    this repository only ever built `v1.15.8` and newer. A check that simply
    walked the release list would try to build all the older versions as
    well -- `v1.15.2` ... `v1.15.7` are in `upstream.lock` (they are approved
    sources) but were never built here. The daily check therefore starts at
    the **frontier**, the newest version this repository ever started to
    build, and only looks at the versions from there on.
12. **A GITHUB_TOKEN can dispatch a workflow, but only `workflow_dispatch`
    and `repository_dispatch`.** An event caused by the token does not
    create a run for any other trigger, so a scheduled check cannot push to
    the repository to trigger a build -- it has to dispatch the build
    workflow explicitly. `gh workflow run` does that, and so does
    `POST /repos/{owner}/{repo}/actions/workflows/{workflow}/dispatches`,
    which is what `scripts/check-upstream.sh` uses (it needs `actions:
    write`; `contents: write` is needed for the lock file commit).
13. **A runner has no git identity, and a function called as a condition
    does not stop on a failure.** The lock file commit is made on the
    runner, and `actions/checkout` does not set `user.name`/`user.email`,
    so the commit failed with "Author identity unknown". Nobody noticed,
    because `approve()` is called as `if ! approve ...`, and bash turns
    `set -e` off inside a function that is called that way: the script
    stepped over the failed commit, pushed nothing ("Everything
    up-to-date"), printed "recorded ... in upstream.lock" and went on to
    dispatch a build that the lock file did not allow. The failure only
    showed up on the first new release after the check was added -- before
    that, every run stopped at "already published" and never touched git
    at all. The identity is now given to the commit itself
    (`github-actions[bot]`, the same one the workflow sets), and the
    result of the commit is checked instead of being left to `set -e`.
    The three builds the broken approval had caused were not attempts to
    build v1.15.19 -- they died in the source check and built nothing --
    so they do not count against the retry budget either.
