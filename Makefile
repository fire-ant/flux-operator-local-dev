# Copyright 2024 Stefan Prodan.
# SPDX-License-Identifier: AGPL-3.0

# Makefile for deploying the Flux Operator on a Kubernetes KinD cluster
# using a local registry as the cluster desired state.

# Prerequisites:
# - Docker
# - Kind
# - Kubectl
# - Flux CLI
# - Flux Operator CLI
# - Go (for building Karpenter KWOK provider)

SHELL = /usr/bin/env bash -o pipefail
.SHELLFLAGS = -ec

.PHONY: all
all: up

##@ General

.PHONY: up
up: cluster-up karpenter-build flux-push flux-up ## Create the local cluster and registry, install Flux and the cluster addons

.PHONY: down
down: cluster-down ## Delete the local cluster and registry

.PHONY: sync
sync: flux-push flux-sync ## Build, push and reconcile the local manifests with the cluster

.PHONY: ls
ls: ## List all deployed resources
	flux-operator -n flux-system tree ks flux-system

.PHONY: verify
verify: ## Verify LocalStack resources created by ACK controllers
	@echo "=== LocalStack Health ==="
	@curl -sf http://localhost:30566/_localstack/health | python3 -c "import sys,json;svcs=json.load(sys.stdin)['services'];enabled=['ec2','iam','sts','s3','sns','sqs','kinesis','secretsmanager','cloudwatch'];print('\n'.join(f'  {s}: {svcs.get(s,\"not found\")}' for s in enabled))"
	@echo ""
	@echo "=== S3 Buckets (LocalStack) ==="
	@curl -sf http://s3.localhost.localstack.cloud:30566/ | python3 -c "import sys,xml.etree.ElementTree as ET; [print(b.find('{http://s3.amazonaws.com/doc/2006-03-01/}Name').text) for b in ET.fromstring(sys.stdin.read()).findall('.//{http://s3.amazonaws.com/doc/2006-03-01/}Bucket')]" 2>/dev/null || echo "No S3 buckets"
	@echo ""
	@echo "=== Kubernetes ACK Resources ==="
	@kubectl get bucket.s3.services.k8s.aws -A 2>/dev/null || echo "No S3 buckets"

##@ Cluster

cluster-up: ## Creates a Kubernetes KinD cluster and a local registry bind to localhost:5050.
	./scripts/kind-up.sh

cluster-down: ## Shutdown the Kubernetes KinD cluster and the local registry.
	./scripts/kind-down.sh

##@ Karpenter

karpenter-build: ## Build and install Karpenter with KWOK provider
	./scripts/karpenter-build.sh

.PHONY: scale
scale: ## Deploy stream pods + inference DaemonSet to trigger autoscaling
	kubectl apply -f kubernetes/apps/a10-stream-test.yaml
	@echo "Watching nodes (Ctrl+C to stop)..."
	@kubectl get nodes -w

.PHONY: descale
descale: ## Remove stream workload and let Karpenter consolidate nodes
	kubectl delete -f kubernetes/apps/a10-stream-test.yaml --ignore-not-found
	@echo "Watching nodes (Ctrl+C to stop)..."
	@kubectl get nodes -w

##@ Artifacts

flux-push: ## Push the Kubernetes manifests to the local registry.
	./scripts/flux-push.sh

##@ Flux

flux-up: ## Deploy Flux Operator on the Kubernetes KinD cluster.
	./scripts/flux-up.sh

flux-sync: ## Sync the local cluster with the cluster.
	./scripts/flux-sync.sh

##@ Tools

tools: ## Install Kubernetes kind, kubectl, FLux CLI and Helm Homebrew
	brew bundle

## Location to install Go tools
LOCALBIN ?= $(shell pwd)/bin
$(LOCALBIN):
	mkdir -p $(LOCALBIN)

# go-install-tool will 'go install' any package with custom target and name of binary, if it doesn't exist
# $1 - target path with name of binary (ideally with version)
# $2 - package url which can be installed
# $3 - specific version of package
define go-install-tool
@[ -f $(1) ] || { \
set -e; \
package=$(2)@$(3) ;\
echo "Downloading $${package}" ;\
GOBIN=$(LOCALBIN) go install $${package} ;\
mv "$$(echo "$(1)" | sed "s/-$(3)$$//")" $(1) ;\
}
endef

.PHONY: help
help: ## Display this help.
	@awk 'BEGIN {FS = ":.*##"; printf "\nUsage:\n  make \033[36m<target>\033[0m\n"} /^[a-zA-Z_0-9-]+:.*?##/ { printf "  \033[36m%-15s\033[0m %s\n", $$1, $$2 } /^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5) } ' $(MAKEFILE_LIST)
