# Local driver for the same steps .github/workflows/build.yml runs.
#
# The image builds themselves live in buildx.sh. The nginx base is pushed to
# a local registry (the workflow starts a throwaway registry:2 container for
# that) because the controller image is built FROM it. Only the "publish"
# target talks to a public registry.
#
# Targets:
#   clone      fetch the source tree to build
#   qemu       install QEMU emulation for cross-arch builds
#   base       build the nginx base image
#   bin        cross-compile the controller binaries
#   controller build the controller image
#   chroot     build the controller-chroot image
#   verify     check the built image
#   publish    push the built images to Docker Hub
#   clean      remove the source checkout and local caches

UPSTREAM_REPO      ?= chainguard-forks/ingress-nginx
UPSTREAM_TAG       ?= controller-v1.15.16
CONTROLLER_VERSION ?= v1.15.16
NGINX_BASE_TAG     ?= v2.2.26
PLATFORMS          ?= linux/amd64,linux/arm/v7,linux/arm64
LOCAL_REGISTRY ?= localhost:5000

# Where "make publish" pushes to. PUBLISH_TAG defaults to the version.
PUBLISH_NAMESPACE ?= dyrnq
PUBLISH_TAG      ?=

UPSTREAM_DIR ?= upstream
BUILDER      ?= ingress-nginx
GO_IMAGE     ?= golang:1.26.2-alpine3.23

# Names the images carry inside the local registry.
CONTROLLER_IMAGE        ?= $(LOCAL_REGISTRY)/ingress-nginx-controller
CONTROLLER_IMAGE_ALIAS  ?= $(LOCAL_REGISTRY)/controller
CONTROLLER_CHROOT_IMAGE ?= $(LOCAL_REGISTRY)/ingress-nginx-controller-chroot

.PHONY: help
help:
	@echo "targets:"
	@echo "  clone      fetch $(UPSTREAM_REPO) at tag $(UPSTREAM_TAG)"
	@echo "  qemu       install QEMU emulation for cross-arch builds"
	@echo "  registry   start a throwaway local registry on $(LOCAL_REGISTRY)"
	@echo "  base       build the nginx base image into the local registry"
	@echo "  bin        cross-compile the controller binaries for $(PLATFORMS)"
	@echo "  controller build the controller image"
	@echo "  chroot     build the controller-chroot image"
	@echo "  verify     check the built image"
	@echo "  publish    push the built images to $(PUBLISH_NAMESPACE)"
	@echo "  clean      remove the source checkout and local caches"

.PHONY: clone
clone:
	@if [ -d "$(UPSTREAM_DIR)/.git" ]; then \
	  echo "==> $(UPSTREAM_DIR) already checked out"; \
	else \
	  git clone --depth 1 --branch "$(UPSTREAM_TAG)" \
	    "https://github.com/$(UPSTREAM_REPO).git" "$(UPSTREAM_DIR)"; \
	fi
	@echo "sha=$(shell git -C $(UPSTREAM_DIR) rev-parse HEAD 2>/dev/null)"
	scripts/check-source.sh "$(UPSTREAM_REPO)" "$(UPSTREAM_TAG)" "$(UPSTREAM_DIR)"

.PHONY: qemu
qemu:
	docker run --privileged --rm tonistiigi/binfmt --install all

.PHONY: registry
registry:
	@if docker ps -q -f name=^/build-ingress-nginx-registry$$ | grep -q .; then \
	  echo "==> local registry already running"; \
	else \
	  docker run -d --restart=always --name build-ingress-nginx-registry \
	    -p 127.0.0.1:5000:5000 registry:2; \
	fi

# The builder shares the host network so that it can reach the local registry
# on localhost:5000 -- from inside the builder container "localhost" would
# otherwise be the container itself.
.PHONY: builder
builder:
	docker buildx create --name $(BUILDER) \
	  --driver-opt network=host \
	  --buildkitd-config $(CURDIR)/buildkitd.toml \
	  --bootstrap || true
	docker buildx inspect $(BUILDER)

# Layer 1: the nginx base. This is the slow one -- it compiles nginx 1.27.1
# plus ~20 modules and ModSecurity/CRS, then applies the CVE patch stack.
.PHONY: base
base: clone builder
	./buildx.sh --target base --source-dir "$(UPSTREAM_DIR)" \
	  --platforms "$(PLATFORMS)" --base-tag "$(NGINX_BASE_TAG)" \
	  --builder "$(BUILDER)"

# Layer 2: cross-compile the controller binaries into rootfs/bin/<arch>/.
.PHONY: bin
bin: clone
	RELEASE=$(CONTROLLER_VERSION) \
	COMMIT_SHA=$$(git -C $(UPSTREAM_DIR) rev-parse HEAD) \
	REPO_INFO=https://github.com/$(UPSTREAM_REPO) \
	GO_IMAGE=$(GO_IMAGE) \
	scripts/build-controller-bin.sh $(UPSTREAM_DIR) $(PLATFORMS)

# Layer 3: the controller image, on top of the base we just built.
.PHONY: controller
controller: bin builder
	./buildx.sh --target controller --source-dir "$(UPSTREAM_DIR)" \
	  --platforms "$(PLATFORMS)" --version "$(CONTROLLER_VERSION)" \
	  --base-tag "$(NGINX_BASE_TAG)" --builder "$(BUILDER)" \
	  --commit-sha "$$(git -C $(UPSTREAM_DIR) rev-parse HEAD)" \
	  --build-id "$$(git -C $(UPSTREAM_DIR) rev-parse HEAD)"

.PHONY: chroot
chroot: bin builder
	./buildx.sh --target chroot --source-dir "$(UPSTREAM_DIR)" \
	  --platforms "$(PLATFORMS)" --version "$(CONTROLLER_VERSION)" \
	  --base-tag "$(NGINX_BASE_TAG)" --builder "$(BUILDER)" \
	  --commit-sha "$$(git -C $(UPSTREAM_DIR) rev-parse HEAD)" \
	  --build-id "$$(git -C $(UPSTREAM_DIR) rev-parse HEAD)"

.PHONY: verify
verify:
	scripts/verify-image.sh $(CONTROLLER_IMAGE):$(CONTROLLER_VERSION) $(PLATFORMS)

# Push the built images to Docker Hub. Nothing is rebuilt: the images are
# copied out of the local registry. `docker login` has to have run before,
# because the credentials are read from the docker config -- and because a
# session would not survive the hours the nginx base takes to compile.
.PHONY: publish
publish: builder
	BUILDER=$(BUILDER) scripts/publish.sh "$(CONTROLLER_VERSION)" "$(PUBLISH_NAMESPACE)" "$(PUBLISH_TAG)"

.PHONY: clean
clean:
	rm -rf $(UPSTREAM_DIR) .cache
	docker buildx rm $(BUILDER) || true
