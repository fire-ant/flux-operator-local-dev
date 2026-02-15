# flux-operator-local-dev

[![test](https://github.com/controlplaneio-fluxcd/flux-operator-local-dev/actions/workflows/test.yaml/badge.svg)](https://github.com/controlplaneio-fluxcd/flux-operator-local-dev/actions/workflows/test.yaml)
[![license](https://img.shields.io/github/license/controlplaneio-fluxcd/flux-operator-local-dev.svg)](https://github.com/controlplaneio-fluxcd/flux-operator-local-dev/blob/main/LICENSE)

[Flux Operator](https://github.com/controlplaneio-fluxcd/flux-operator)
local dev environment with Docker and Kubernetes KIND.

Demonstrates GitOps-style continuous delivery using OCI artifacts stored in a local registry,
with [KRO](https://kro.run/), [ACK controllers](https://aws-controllers-k8s.github.io/community/)
and [LocalStack](https://localstack.cloud/) for local AWS service testing.

## Get started

### Prerequisites

Start by cloning the repository locally:

```shell
git clone https://github.com/controlplaneio-fluxcd/flux-operator-local-dev.git
cd flux-operator-local-dev
```

The following tools are required:

- [Docker](https://docs.docker.com/get-docker/)
- [Kubernetes KIND](https://kind.sigs.k8s.io/docs/user/quick-start/)
- [Kubectl](https://kubernetes.io/docs/tasks/tools/install-kubectl/)
- [Flux CLI](https://fluxcd.io/docs/installation/)
- [Flux Operator CLI](https://fluxcd.control-plane.io/operator/cli/)

On macOS, you can install all the required tools with Homebrew by running:

```shell
make tools
```

### Bootstrap

Start the dev environment with:

```shell
make up
```

The `make up` command performs the following steps:
- creates the Docker registry container if it's not already running and exposes it on `localhost:5050`
- creates the Kubernetes Kind cluster if it's not already running
- patches CoreDNS with a rewrite rule for LocalStack S3 virtual-hosted addressing
- pushes the Kubernetes manifests as OCI artifacts to the local registry
    - `localhost:5050/flux-cluster-sync` is generated from `kubernetes/clusters/local`
    - `localhost:5050/flux-infra-sync` is generated from `kubernetes/infra`
    - `localhost:5050/flux-app-infra-sync` is generated from `kubernetes/app-infra`
    - `localhost:5050/flux-apps-sync` is generated from `kubernetes/apps`
- installs Flux Operator on the cluster and configures it to reconcile the manifests from the local registry
- waits for Flux to reconcile the infrastructure from `oci://flux-registry:5000/flux-infra-sync`
- waits for Flux to reconcile the app infrastructure from `oci://flux-registry:5000/flux-app-infra-sync`
- waits for Flux to reconcile the apps from `oci://flux-registry:5000/flux-apps-sync`

To list all deployed resources, run:

```shell
make ls
```

### Sync changes

To sync changes to the Kubernetes manifests, run:

```shell
make sync
```

The `make sync` command pushes the Kubernetes manifests to the local registry
and waits for Flux to reconcile the changes on the cluster.

### Verify

To verify that ACK controllers have created AWS resources in LocalStack:

```shell
make verify
```

### Dashboards

The following dashboards are accessible without port-forwarding:

| Dashboard | URL |
|-----------|-----|
| Flux Operator UI | http://localhost:9080 |
| LocalStack API | http://localhost:30566 |

### Tear down

To tear down the dev environment, run:

```shell
make down
```

The `make down` command deletes the Kind cluster and the Docker registry container.

## Architecture

### Four-Tier Resource Organization

1. **Cluster Sync Layer** (`kubernetes/clusters/local/`)
   - Entry point for the cluster configuration
   - Defines `ResourceSetInputProvider` for registry configuration
   - Creates ResourceSets for infra, app-infra, and apps sync layers

2. **Infrastructure Layer** (`kubernetes/infra/`)
   - Platform-level components: cert-manager, metrics-server, gateway-api
   - LocalStack deployment for local AWS service mocking
   - KRO (Kubernetes Resource Orchestrator) Helm release
   - ACK controllers (EC2, EKS, SNS, SQS, S3, Kinesis) as Helm releases pointing to LocalStack

3. **App Infrastructure Layer** (`kubernetes/app-infra/`)
   - AWS resources created via ACK controllers (e.g. S3 buckets)
   - Depends on the infrastructure layer being ready

4. **Application Layer** (`kubernetes/apps/`)
   - User workloads
   - Depends on infrastructure being ready

### S3 Virtual-Hosted Addressing

The ACK S3 controller uses virtual-hosted-style bucket addressing by default
(e.g. `bucket-name.s3.endpoint`). Since the AWS SDK Go v2 does not support
configuring path-style via config files or environment variables, this is handled by:

1. Setting the S3 controller endpoint to `http://s3.localhost.localstack.cloud:4566`
   (LocalStack natively recognizes `*.localhost.localstack.cloud` for virtual-hosted S3)
2. A CoreDNS rewrite rule (applied during `make up`) that resolves
   `*.localhost.localstack.cloud` to the in-cluster LocalStack service
