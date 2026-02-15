#!/usr/bin/env bash

# Copyright 2025 Christopher Lavery
# SPDX-License-Identifier: AGPL-3.0

# Builds Karpenter with KWOK provider and installs it on the KIND cluster.
# Prerequisites: go, helm, kubectl

set -o errexit

# Ensure Go binaries are in PATH
export PATH="${PATH}:$(go env GOPATH)/bin"

KARPENTER_VERSION="${KARPENTER_VERSION:=v1.8.0}"
CLUSTER_NAME="${CLUSTER_NAME:=flux}"
BUILD_DIR="$(pwd)/build"
KARPENTER_DIR="${BUILD_DIR}/karpenter"
REG_NAME="${CLUSTER_NAME}-registry"
REG_LOCALHOST_PORT="5050"

# Check prerequisites
command -v go >/dev/null 2>&1 || { echo "go is required but not installed. Run: brew install go"; exit 1; }
command -v helm >/dev/null 2>&1 || { echo "helm is required but not installed. Run: brew install helm"; exit 1; }

# Install ko if not present
if ! command -v ko >/dev/null 2>&1; then
  echo "installing ko"
  go install github.com/google/ko@latest
fi

# Clone Karpenter repo (cached in build/)
if [ ! -d "${KARPENTER_DIR}" ]; then
  echo "cloning Karpenter ${KARPENTER_VERSION}"
  mkdir -p "${BUILD_DIR}"
  git clone --depth 1 --branch "${KARPENTER_VERSION}" \
    https://github.com/kubernetes-sigs/karpenter.git "${KARPENTER_DIR}"
else
  echo "using cached Karpenter source at ${KARPENTER_DIR}"
  cd "${KARPENTER_DIR}"
  git fetch --tags
  git checkout "${KARPENTER_VERSION}" 2>/dev/null || git switch --detach "${KARPENTER_VERSION}"
  cd -
fi

# Build KWOK provider image and load into KIND
echo "building Karpenter KWOK provider image"
cd "${KARPENTER_DIR}"
export KO_DOCKER_REPO="kind.local"
export KIND_CLUSTER_NAME="${CLUSTER_NAME}"
# ko build without -B for kind.local (matches upstream Makefile's build-with-kind target)
CONTROLLER_IMG=$(ko build sigs.k8s.io/karpenter/kwok 2>/dev/null)
IMG_REPOSITORY=$(echo "${CONTROLLER_IMG}" | cut -d ":" -f 1)
IMG_TAG="latest"
echo "built image: ${CONTROLLER_IMG}"
echo "repository: ${IMG_REPOSITORY}, tag: ${IMG_TAG}"
cd -

# Install KWOK controller
echo "installing KWOK controller"
helm repo add kwok https://kwok.sigs.k8s.io/charts/ 2>/dev/null || true
helm repo update kwok
helm upgrade --install kwok kwok/kwok \
  --namespace kube-system \
  --set image.repository=registry.k8s.io/kwok/kwok \
  --set resources.limits.cpu=2 \
  --set resources.limits.memory=4Gi \
  --set resources.requests.cpu=500m \
  --set resources.requests.memory=1Gi \
  --set replicaCount=1 \
  --wait

helm upgrade --install kwok-stage kwok/stage-fast \
  --namespace kube-system \
  --wait

# Install Karpenter CRDs
echo "installing Karpenter CRDs"
kubectl apply -f "${KARPENTER_DIR}/kwok/charts/crds"

# Create instance-types ConfigMap (KWOK provider reads via INSTANCE_TYPES_FILE_PATH env var)
echo "creating instance-types ConfigMap"
kubectl create namespace karpenter 2>/dev/null || true
kubectl create configmap -n karpenter karpenter-instance-types \
  --from-file=instance-types.json=manifests/instance-types.json \
  --dry-run=client -o yaml | kubectl apply -f -

# Install Karpenter via Helm (using local chart, skip CRDs since applied above)
echo "installing Karpenter with KWOK provider"
helm upgrade --install karpenter "${KARPENTER_DIR}/kwok/charts" \
  --namespace karpenter \
  --create-namespace \
  --skip-crds \
  --set controller.image.repository="${IMG_REPOSITORY}" \
  --set controller.image.tag="${IMG_TAG}" \
  --set settings.featureGates.staticCapacity=false \
  --set settings.featureGates.spotToSpotConsolidation=false \
  --set settings.featureGates.nodeRepair=false \
  --set settings.featureGates.nodeOverlay=true \
  --set logLevel=info \
  --set-string 'controller.env[0].name=INSTANCE_TYPES_FILE_PATH' \
  --set-string 'controller.env[0].value=/etc/karpenter/instance-types/instance-types.json' \
  --set 'extraVolumes[0].name=instance-types' \
  --set 'extraVolumes[0].configMap.name=karpenter-instance-types' \
  --set 'controller.extraVolumeMounts[0].name=instance-types' \
  --set 'controller.extraVolumeMounts[0].mountPath=/etc/karpenter/instance-types' \
  --set 'controller.extraVolumeMounts[0].readOnly=true' \
  --wait

# Apply NodePool, KWOKNodeClass, and NodeOverlay
echo "creating NodePool, KWOKNodeClass, and NodeOverlay"
kubectl apply -f - <<EOF
apiVersion: karpenter.kwok.sh/v1alpha1
kind: KWOKNodeClass
metadata:
  name: default
---
apiVersion: karpenter.sh/v1
kind: NodePool
metadata:
  name: default
spec:
  template:
    spec:
      requirements:
        - key: kubernetes.io/arch
          operator: In
          values: ["amd64"]
        - key: kubernetes.io/os
          operator: In
          values: ["linux"]
        - key: karpenter.sh/capacity-type
          operator: In
          values: ["spot"]
      nodeClassRef:
        name: default
        kind: KWOKNodeClass
        group: karpenter.kwok.sh
      expireAfter: 720h
  limits:
    cpu: 10000
  disruption:
    consolidationPolicy: WhenEmptyOrUnderutilized
    consolidateAfter: 10s
---
# NodeOverlay adds vision/* capacity to instance types.
# On EKS you would target real GPU instance types (e.g. g4dn.xlarge).
# The vision device plugin DaemonSet registers these resources with kubelet.
apiVersion: karpenter.sh/v1alpha1
kind: NodeOverlay
metadata:
  name: vision-capacity
spec:
  requirements:
    - key: node.kubernetes.io/instance-type
      operator: In
      values: ["m6i.2xlarge"]
  capacity:
    vision/stream: "6"
    vision/fragment: "12"
    vision/image: "24"
EOF

echo "✔ Karpenter with KWOK provider is ready"
