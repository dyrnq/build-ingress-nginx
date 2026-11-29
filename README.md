# build-ingress-nginx

Rebuild the ingress-nginx controller image from the source tree that
`chainguard-forks/ingress-nginx` publishes, with the nginx base compiled from
source so that it carries the CVE patch stack.

The point is to get the **NGINX2Root security fixes**. The upstream fork
publishes source tags and Helm charts, never container images, so those fixes
are not obtainable from any public registry today.

**Status: build only.** The pipeline compiles and verifies the images; it does
not publish anything. See [Publishing](#publishing-not-implemented-yet).

---

## 1. Why rebuild at all

### 1.1 Where the upstream publish chain stands (measured 2026-11-29)

| Location | State | How it was checked |
|---|---|---|
| `chainguard-forks/ingress-nginx` tags | `controller-v1.15.0` ... `controller-v1.15.16`, all 17 present | `GET /repos/chainguard-forks/ingress-nginx/git/matching-refs/tags/controller-v1.15` |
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

The commit that this project builds is:

```
29e7c87140a9d88ffd3cf26ff07852bb81dc0a4a  2026-11-18
fix(nginx): backport the nginx 1.30.7 security fixes ("NGINX2Root" and others) onto 1.27.1 (#67)
```

---

## 2. The image is two layers

```
localhost:5000/ingress-nginx-controller:v1.15.16      <- final artefact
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
├── .github/workflows/build.yml   # the pipeline
├── buildkitd.toml                # lets the builder pull from the local registry over http
├── buildx.sh                     # builds the three images
├── upstream.lock                 # approved source repositories/tags and their commits
├── scripts/
│   ├── check-source.sh           # verifies the checkout against upstream.lock
│   ├── build-controller-bin.sh   # Layer 2: cross-compiles the controller binaries
│   └── verify-image.sh           # checks the manifest list / nginx version / labels
├── Makefile                      # runs the same steps locally
└── README.md
```

### The source tree is pinned

The build compiles and runs code from the upstream tree, so the source is
pinned. `upstream.lock` records, for every approved repository/tag pair, the
commit it must resolve to:

```
chainguard-forks/ingress-nginx controller-v1.15.16 29e7c87140a9d88ffd3cf26ff07852bb81dc0a4a
```

`scripts/check-source.sh` fails the build when the requested pair is not in
the lock file, and also when the checkout does not resolve to the recorded
commit -- a tag that was moved after it was recorded does not get built.

Note that the upstream tag is `controller-v1.15.16` while the image tag is
`v1.15.16`; the workflow derives the image tag by dropping the `controller-`
prefix.

### How the base tag relates to the controller version

It is not a matrix, and the two are not free-floating either:

- The **content** of the base is fixed by the upstream tree. `controller-v1.15.16`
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
| `upstream_tag` | `controller-v1.15.16` | source tag (must be listed in `upstream.lock`) |
| `image_tag` | *(derived)* | tag of the built image; defaults to the upstream tag without `controller-` |
| `nginx_base_tag` | *(derived)* | tag of the rebuilt nginx base; defaults to the `images/nginx/TAG` of the upstream tag |
| `platforms` | `linux/amd64,linux/arm/v7,linux/arm64` | target architectures |
| `build_chroot` | `true` | also build the chroot variant |

No repository secrets are needed: nothing is published.

### 4.2 Locally

```bash
make clone            # fetch the source tree
make registry         # start the throwaway local registry
make qemu             # QEMU for the cross-architecture builds
make base             # compile the nginx base (slow)
make bin              # cross-compile the controller binaries
make controller       # build the controller image
make verify           # check the manifest list and the bundled nginx
```

The architectures are `linux/amd64`, `linux/arm/v7` and `linux/arm64` -- the
same three that upstream's `v1.15.1` ships.

---

## 5. Publishing (not implemented yet)

Publishing is deliberately left out of this repository for now. When it is
added, the plan is the one used by `dyrnq/docker-jenkins`:

```
buildx.sh --output "type=image,push=false"   # build first
docker login ...                              # then log in
buildx.sh --output "type=image,push=true"    # then build again, now pushing
```

The reason is that a **Docker Hub login does not survive a long build**: the
nginx base takes hours to compile under QEMU, and the session expires long
before that. Building first and logging in afterwards means the push runs
with a fresh session.

The targets would be:

| Image | Primary name | Alias |
|---|---|---|
| controller | `dyrnq/ingress-nginx-controller:<version>` | `dyrnq/controller:<version>` |
| controller-chroot | `dyrnq/ingress-nginx-controller-chroot:<version>` | `dyrnq/controller-chroot:<version>` |

The nginx base needs **no repository of its own** -- the controller image
contains it. Since it is never published, the plain `nginx` name in the local
registry occupies nothing on Docker Hub. Should a base image ever need to be
published, it should not be called `nginx`; `ingress-nginx-base-nginx`
(mirroring the upstream `ingress-nginx/nginx` layout) would be the better
choice.

`dyrnq/image_sync` already has `copy-ingress-nginx-controller.yml`, which
copies `registry.k8s.io/ingress-nginx/controller` to
`docker.io/dyrnq/ingress-nginx-controller`. It only copies tags that exist
upstream (`v1.15.0`, `v1.15.1`), so it will not overwrite `v1.15.16` and does
not need to change -- new artefacts simply appear in the same repository.

---

## 6. Known pitfalls (all confirmed)

1. **The `TAG` file is stuck at `v1.15.5`** -- even on the `controller-v1.15.16`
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
