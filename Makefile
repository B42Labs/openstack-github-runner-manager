# SPDX-FileCopyrightText: Copyright 2026 B42Labs contributors
# SPDX-License-Identifier: BUSL-1.1

# Makefile for ogrm (openstack-github-runner-manager).
#
# The repository is a single standalone Go module. GOWORK is pinned to off so
# every go invocation resolves against this module's own go.mod even when the
# checkout sits below an unrelated go.work workspace.

SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help

export GOWORK := off

BIN ?= bin/ogrm

# Build metadata linked into the binary via -ldflags -X. Override on the CLI:
# make build VERSION=v0.1.0
VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo 0.0.0-dev)
COMMIT  ?= $(shell git rev-parse --short HEAD 2>/dev/null || echo unknown)
DATE    ?= $(shell date -u +%Y-%m-%dT%H:%M:%SZ)
LDFLAGS := -X main.version=$(VERSION) -X main.commit=$(COMMIT) -X main.date=$(DATE)

# Every go and gofmt call runs in a throw-away golang container by default, so
# a checkout builds and tests anywhere Docker runs, without a Go toolchain on
# the host. The image follows the go directive in go.mod. The module and build
# caches live in the named volume $(GO_CACHE_VOLUME), so only the first run
# downloads and compiles everything. LOCAL=1 uses the host's own toolchain:
#   make build LOCAL=1
# CONTAINER_ENGINE=podman swaps the engine (rootless Podman also needs
# CONTAINER_RUN_ARGS=--userns=keep-id to write into the checkout).
CONTAINER_ENGINE   ?= docker
GO_VERSION         ?= $(shell awk '/^go /{print $$2; exit}' go.mod)
GO_IMAGE           ?= docker.io/library/golang:$(GO_VERSION)
GO_CACHE_VOLUME    ?= ogrm-go-cache
CONTAINER_RUN_ARGS ?=

ifeq ($(LOCAL),1)
GO_RUN :=
else
GO_RUN := $(CONTAINER_ENGINE) run --rm \
	--user "$$(id -u):$$(id -g)" \
	--volume "$(CURDIR):/src" --workdir /src \
	--volume $(GO_CACHE_VOLUME):/go --env GOCACHE=/go/cache \
	$(CONTAINER_RUN_ARGS) $(GO_IMAGE)
endif

# build targets the OS and architecture make runs on, so bin/ogrm runs here
# even when the container is Linux and the host is not. CGO stays off: the
# static binary does not depend on the C library of the container it was
# built in. Cross-compile with e.g. make build GOOS=linux GOARCH=arm64.
GOOS   ?= $(shell uname -s | tr '[:upper:]' '[:lower:]')
GOARCH ?= $(shell uname -m | sed -e 's/^x86_64$$/amd64/' -e 's/^aarch64$$/arm64/')

.PHONY: help build test test-go test-disk-guard test-upgrade-config test-install-plexd vet lint tidy fmt run clean

help: ## Print this help
	@grep -hE '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) \
		| sort \
		| awk 'BEGIN{FS=":.*?## "}{printf "  \033[36m%-16s\033[0m %s\n",$$1,$$2}'

build: ## Build the ogrm binary into bin/
	$(GO_RUN) env CGO_ENABLED=0 GOOS=$(GOOS) GOARCH=$(GOARCH) \
		go build -ldflags "$(LDFLAGS)" -o $(BIN) .

test: test-go test-disk-guard test-upgrade-config test-install-plexd ## Run every unit test (Go, the disk guard, the upgrade config, the plexd installer)

test-go: ## Run the Go unit tests
	$(GO_RUN) go test ./...

test-disk-guard: ## Exercise the disk guard install.sh generates (no root, no Docker)
	./hack/test-disk-guard.sh

test-upgrade-config: ## Parse the package-upgrade config install.sh generates (needs perl)
	./hack/test-upgrade-config.sh

test-install-plexd: ## Exercise the plexd installer the instances run (no root, no network)
	./hack/test-install-plexd.sh

vet: ## Run go vet
	$(GO_RUN) go vet ./...

lint: ## Run golangci-lint over the module (requires golangci-lint >= 1.26 toolchain)
	golangci-lint run ./...

tidy: ## Tidy go.mod and go.sum
	$(GO_RUN) go mod tidy

fmt: ## Format the Go sources
	$(GO_RUN) gofmt -w .

run: build ## Build and run, e.g. make run ARGS="create -name acme -count 2"
	$(BIN) $(ARGS)

clean: ## Remove build artifacts
	rm -rf bin
