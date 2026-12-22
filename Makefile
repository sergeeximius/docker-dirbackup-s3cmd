APP_NAME="ssedov/dirbackup-s3cmd"
TAG ?= latest
BUILD_DATE := $(shell date -u +'%Y-%m-%dT%H:%M:%SZ')
VCS_REF := $(shell git rev-parse --short HEAD)

# HELP
# This will output the help for each task
.PHONY: help build build-local build-latest build-dev test shell
help: ## This help.
	@awk 'BEGIN {FS = ":.*?## "} /^[a-zA-Z_-]+:.*?## / {printf "\033[36m%-30s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

.DEFAULT_GOAL := help

build: ## Build and push multi-arch container image with tag (e.g. make build TAG=latest)
	@docker buildx rm multi-arch 2>/dev/null || true
	@docker buildx create --name multi-arch --driver docker-container --use
	@docker buildx inspect --bootstrap
	@docker buildx build --platform linux/amd64,linux/arm64 -t $(APP_NAME):$(TAG) --build-arg BUILD_DATE=$(BUILD_DATE) --build-arg VCS_REF=$(VCS_REF) --pull --push docker
	@docker buildx rm multi-arch

build-local: ## Build container image locally for current architecture
	@docker build -t $(APP_NAME):$(TAG) --build-arg BUILD_DATE=$(BUILD_DATE) --build-arg VCS_REF=$(VCS_REF) docker

build-latest: TAG=latest
build-latest: build ## Build the image with the 'latest' tag

build-dev: TAG=dev
build-dev: build ## Build the image with the 'dev' tag

test: ## Run unit and container stand tests
	@printf 'FROM alpine:3.23\nRUN apk add --no-cache bash s3cmd age coreutils tar gzip xz\n' | docker build -q -t s3-common-testenv:alpine3.23 - >/dev/null
	@docker run --rm -v "$(CURDIR):/repo:ro" s3-common-testenv:alpine3.23 bash -ec 'bash -n /repo/docker/entrypoint.sh /repo/docker/s3-common.sh && bash /repo/tests/test_s3_common.sh'
	@bash tests/test_stand.sh

shell: ## Creates a shell inside the container for debug purposes
	@docker run -it --rm --entrypoint /bin/bash $(APP_NAME):$(TAG)
