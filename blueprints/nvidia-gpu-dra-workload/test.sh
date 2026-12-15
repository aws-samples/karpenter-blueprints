#!/bin/bash
# Test script for the nvidia-gpu-dra-workload blueprint.
# It runs the scenarios the README describes and checks their results.
#
# Prerequisites (see README.md):
# - kubectl and helm configured for the cluster
# - Kubernetes 1.34+ (1.36+ for scenario 3, and for EKS Auto Mode)
# - Self-managed Karpenter v1.15.0+ with settings.awsFeatureGates.draNVIDIAGPU=true,
#   and the NVIDIA DRA driver installed with dra-driver-values.yaml.
#   Or an EKS Auto Mode cluster.
# - Self-managed Karpenter only: CLUSTER_NAME and KARPENTER_NODE_IAM_ROLE_NAME set
#
# Usage: ./test.sh [scenario1|scenario2|scenario3|all]
#   Set PLATFORM=karpenter or PLATFORM=automode to skip platform detection.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR" || exit 1

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log_info() { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }
log_test() { echo -e "${GREEN}[TEST]${NC} $1"; }

TIMEOUT_POD_READY=600
TIMEOUT_NODES_GONE=900

DRA_CHART=oci://registry.k8s.io/dra-driver-nvidia/charts/dra-driver-nvidia-gpu
DRA_CHART_VERSION=0.5.1
DRA_RELEASE=dra-driver-nvidia-gpu
DRA_NAMESPACE=dra-driver-nvidia-gpu

RENDERED_NODECLASS=/tmp/gpu-dra-nodeclass-test.yaml
SHARES_ENABLED=false

# ============================================================================
# Helpers
# ============================================================================

k8s_minor() {
    kubectl get --raw /version 2>/dev/null | tr -d ' \n' | sed -E 's/.*"minor":"([0-9]+).*/\1/'
}

detect_platform() {
    if [ -n "$PLATFORM" ]; then
        return
    fi
    if kubectl get crd nodeclasses.eks.amazonaws.com &> /dev/null; then
        PLATFORM=automode
    else
        PLATFORM=karpenter
    fi
}

# wait_pods_running <label selector> <count> [timeout]
wait_pods_running() {
    local selector=$1 expected=$2 timeout=${3:-$TIMEOUT_POD_READY} elapsed=0 running=0
    log_info "Waiting for $expected pod(s) with '$selector' to be Running..."
    while [ $elapsed -lt "$timeout" ]; do
        running=$(kubectl get pods -l "$selector" --no-headers 2>/dev/null | grep -c " Running " || true)
        if [ "$running" -ge "$expected" ]; then
            log_info "$running pod(s) Running"
            return 0
        fi
        sleep 10
        elapsed=$((elapsed + 10))
    done
    log_error "Timeout: $running of $expected pod(s) Running"
    kubectl get pods -l "$selector" 2>/dev/null || true
    return 1
}

# pod_log_line <pod>: first line of the pod's log, retrying until it's there
pod_log_line() {
    local line="" i
    for i in $(seq 1 12); do
        line=$(kubectl logs "$1" 2>/dev/null | head -1)
        [ -n "$line" ] && break
        sleep 5
    done
    echo "$line"
}

# gpu_uuids <label selector>: the GPU UUID each matching pod reports, one per line
gpu_uuids() {
    local pod
    for pod in $(kubectl get pods -l "$1" -o jsonpath='{.items[*].metadata.name}'); do
        pod_log_line "$pod" | grep -oE 'GPU-[0-9a-f-]+'
    done
}

# claim_shares <claim name prefix>: the shares each matching claim consumed, one per line
claim_shares() {
    kubectl get resourceclaims -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.allocation.devices.results[0].consumedCapacity.shares}{"\n"}{end}' 2>/dev/null \
        | awk -v p="$1" 'index($1, p) == 1 {print $2}'
}

wait_nodeclaims_gone() {
    local elapsed=0 count
    log_info "Waiting for the gpu-dra NodeClaims to be removed..."
    while [ $elapsed -lt $TIMEOUT_NODES_GONE ]; do
        count=$(kubectl get nodeclaims -l karpenter.sh/nodepool=gpu-dra --no-headers 2>/dev/null | wc -l | tr -d ' ')
        if [ "$count" = "0" ]; then
            return 0
        fi
        sleep 15
        elapsed=$((elapsed + 15))
    done
    log_warn "$count gpu-dra NodeClaim(s) still present"
}

# ============================================================================
# Prerequisites and setup
# ============================================================================

check_prerequisites() {
    log_info "Checking prerequisites..."
    if ! command -v kubectl &> /dev/null; then
        log_error "kubectl not found"
        exit 1
    fi
    if ! kubectl get nodes &> /dev/null; then
        log_error "Cannot connect to Kubernetes cluster"
        exit 1
    fi

    detect_platform
    K8S_MINOR=$(k8s_minor)
    log_info "Platform: $PLATFORM, Kubernetes 1.$K8S_MINOR"

    if [ "$K8S_MINOR" -lt 34 ]; then
        log_error "Dynamic Resource Allocation needs Kubernetes 1.34 or later"
        exit 1
    fi

    if [ "$PLATFORM" = "automode" ]; then
        if [ "$K8S_MINOR" -lt 36 ]; then
            log_error "On EKS Auto Mode this blueprint needs Kubernetes 1.36 or later"
            exit 1
        fi
        log_info "Prerequisites check passed"
        return
    fi

    local gates
    gates=$(kubectl -n karpenter get deployment karpenter -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="AWS_FEATURE_GATES")].value}' 2>/dev/null || echo "")
    if [[ ! "$gates" == *"DRANVIDIAGPU=true"* ]]; then
        log_error "Karpenter's NVIDIA DRA support is off"
        log_info "Turn it on with: --set settings.awsFeatureGates.draNVIDIAGPU=true (Karpenter v1.15+)"
        exit 1
    fi
    if ! command -v helm &> /dev/null || ! helm status "$DRA_RELEASE" -n "$DRA_NAMESPACE" &> /dev/null; then
        log_error "NVIDIA DRA driver release '$DRA_RELEASE' not found in namespace '$DRA_NAMESPACE'. See the README."
        exit 1
    fi
    if ! kubectl get deviceclass gpu.nvidia.com &> /dev/null; then
        log_error "DeviceClass gpu.nvidia.com not found. The NVIDIA DRA driver chart creates it."
        exit 1
    fi
    if [ -z "$CLUSTER_NAME" ]; then
        export CLUSTER_NAME="karpenter-blueprints"
        log_warn "CLUSTER_NAME not set, using default: $CLUSTER_NAME"
    fi
    if [ -z "$KARPENTER_NODE_IAM_ROLE_NAME" ]; then
        export KARPENTER_NODE_IAM_ROLE_NAME="karpenter-blueprints"
        log_warn "KARPENTER_NODE_IAM_ROLE_NAME not set, using default: $KARPENTER_NODE_IAM_ROLE_NAME"
    fi
    log_info "Prerequisites check passed"
}

deploy_nodepool() {
    if [ "$PLATFORM" = "automode" ]; then
        log_info "Deploying the Auto Mode NodePool and the gpu.nvidia.com DeviceClass..."
        kubectl apply -f gpu-dra-nodepool-automode.yaml -f deviceclass.yaml
        return
    fi
    log_info "Deploying the EC2NodeClass and NodePool..."
    sed -e "s|<<CLUSTER_NAME>>|$CLUSTER_NAME|g" \
        -e "s|<<KARPENTER_NODE_IAM_ROLE_NAME>>|$KARPENTER_NODE_IAM_ROLE_NAME|g" \
        gpu-dra-nodeclass.yaml > "$RENDERED_NODECLASS"
    kubectl apply -f "$RENDERED_NODECLASS" -f gpu-dra-nodepool.yaml
}

cleanup() {
    log_info "Cleaning up..."
    kubectl delete -f whole-gpu.yaml -f consumable-shares.yaml -f shared-claim.yaml \
        -f workload.yaml -f claim-gpu-requirements.yaml --ignore-not-found=true --wait=true &> /dev/null || true
    if [ "$PLATFORM" = "automode" ]; then
        kubectl delete -f gpu-dra-nodepool-automode.yaml --ignore-not-found=true --wait=false &> /dev/null || true
    else
        kubectl delete -f gpu-dra-nodepool.yaml --ignore-not-found=true --wait=false &> /dev/null || true
        kubectl delete ec2nodeclass gpu-dra --ignore-not-found=true --wait=false &> /dev/null || true
    fi
    wait_nodeclaims_gone
    if [ "$PLATFORM" = "automode" ]; then
        kubectl delete -f deviceclass.yaml --ignore-not-found=true &> /dev/null || true
    fi
    if [ "$SHARES_ENABLED" = "true" ]; then
        log_info "Restoring the NVIDIA DRA driver without consumable shares..."
        helm upgrade "$DRA_RELEASE" "$DRA_CHART" --version "$DRA_CHART_VERSION" -n "$DRA_NAMESPACE" \
            -f dra-driver-values.yaml --wait --timeout 300s &> /dev/null || log_warn "Couldn't restore the driver values"
        SHARES_ENABLED=false
    fi
    rm -f "$RENDERED_NODECLASS"
}

# ============================================================================
# SCENARIO 1: Describe the GPU you need
# ============================================================================

test_scenario1() {
    log_test "=== SCENARIO 1: Describe the GPU you need ==="
    kubectl apply -f claim-gpu-requirements.yaml -f workload.yaml

    if ! wait_pods_running "app=gpu-dra-demo" 1; then
        log_error "❌ FAILED: gpu-dra-demo did not reach Running"
        return 1
    fi

    local node nodeclaim options instance_type line memory_mib compute_cap rc=0
    node=$(kubectl get pod gpu-dra-demo -o jsonpath='{.spec.nodeName}')
    instance_type=$(kubectl get node "$node" -o jsonpath='{.metadata.labels.node\.kubernetes\.io/instance-type}')
    nodeclaim=$(kubectl get nodeclaims -l karpenter.sh/nodepool=gpu-dra -o jsonpath="{range .items[?(@.status.nodeName==\"$node\")]}{.metadata.name}{end}")
    options=$(kubectl get nodeclaim "$nodeclaim" -o jsonpath='{.spec.requirements[?(@.key=="node.kubernetes.io/instance-type")].values}' 2>/dev/null)
    log_info "Karpenter launched $instance_type. Instance types it could launch for the claim: $options"

    line=$(pod_log_line gpu-dra-demo)
    log_info "nvidia-smi: $line"
    memory_mib=$(echo "$line" | awk -F', ' '{print $2}' | grep -oE '^[0-9]+')
    compute_cap=$(echo "$line" | awk -F', ' '{print $3}')

    if [ -n "$compute_cap" ] && awk -v c="$compute_cap" 'BEGIN { exit !(c + 0 >= 8.6) }'; then
        log_test "✅ PASSED: CUDA compute capability $compute_cap meets the claim (8.6 or later)"
    else
        log_error "❌ FAILED: expected compute capability 8.6 or later, got '$compute_cap'"
        rc=1
    fi
    if [ -n "$memory_mib" ] && [ "$memory_mib" -ge 20480 ]; then
        log_test "✅ PASSED: GPU memory ${memory_mib} MiB meets the claim (20Gi or more)"
    else
        log_error "❌ FAILED: expected at least 20480 MiB of GPU memory, got '$memory_mib'"
        rc=1
    fi

    if [ "$PLATFORM" = "karpenter" ]; then
        local plugins
        plugins=$(kubectl get pods -A --field-selector spec.nodeName="$node" --no-headers 2>/dev/null | awk '{print $2}' | grep -E 'device-plugin' || true)
        if [ -z "$plugins" ]; then
            log_test "✅ PASSED: no device plugin runs on the DRA node"
        else
            log_error "❌ FAILED: device plugin pod(s) on the DRA node: $plugins"
            rc=1
        fi
    fi

    kubectl delete -f workload.yaml -f claim-gpu-requirements.yaml --wait=true &> /dev/null || true
    return $rc
}

# ============================================================================
# SCENARIO 2: Share one GPU with a shared ResourceClaim
# ============================================================================

test_scenario2() {
    log_test "=== SCENARIO 2: Share one GPU with a shared ResourceClaim ==="
    kubectl apply -f shared-claim.yaml
    if ! wait_pods_running "app=shared-gpu-inference" 4; then
        log_error "❌ FAILED: the 4 replicas did not reach Running"
        return 1
    fi

    log_info "Scaling shared-gpu-inference to 8 replicas..."
    kubectl scale deployment shared-gpu-inference --replicas=8
    if ! wait_pods_running "app=shared-gpu-inference" 8 300; then
        log_error "❌ FAILED: the 8 replicas did not reach Running"
        return 1
    fi

    local uuids reserved rc=0
    uuids=$(gpu_uuids "app=shared-gpu-inference" | sort -u)
    reserved=$(kubectl get resourceclaim shared-gpu -o jsonpath='{.status.reservedFor[*].name}' | wc -w | tr -d ' ')
    log_info "GPU UUIDs reported by the 8 pods: $(echo "$uuids" | tr '\n' ' ')"
    if [ "$(echo "$uuids" | grep -c GPU-)" = "1" ] && [ "$reserved" = "8" ]; then
        log_test "✅ PASSED: all 8 pods share one GPU through one claim"
    else
        log_error "❌ FAILED: expected 1 GPU and 8 reservations, got $(echo "$uuids" | grep -c GPU-) GPU(s) and $reserved reservation(s)"
        rc=1
    fi

    kubectl delete -f shared-claim.yaml --wait=true &> /dev/null || true
    return $rc
}

# ============================================================================
# SCENARIO 3: Scale GPU sharing with consumable shares (self-managed Karpenter)
# ============================================================================

test_scenario3() {
    log_test "=== SCENARIO 3: Scale GPU sharing with consumable shares ==="
    if [ "$PLATFORM" != "karpenter" ]; then
        log_info "Scenario 3 applies to Karpenter (self-managed) only. Skipping."
        return 0
    fi
    if [ "$K8S_MINOR" -lt 36 ]; then
        log_info "Scenario 3 needs Kubernetes 1.36 or later. Skipping."
        return 0
    fi

    # Start from empty nodes, so every GPU publishes shares.
    kubectl delete nodeclaims -l karpenter.sh/nodepool=gpu-dra --wait=false &> /dev/null || true
    wait_nodeclaims_gone

    log_info "Turning on consumable shares in the NVIDIA DRA driver and on the EC2NodeClass..."
    if ! helm upgrade "$DRA_RELEASE" "$DRA_CHART" --version "$DRA_CHART_VERSION" -n "$DRA_NAMESPACE" \
        -f dra-driver-values.yaml -f dra-driver-values-shares.yaml --wait --timeout 300s &> /dev/null; then
        log_error "❌ FAILED: couldn't upgrade the NVIDIA DRA driver"
        return 1
    fi
    SHARES_ENABLED=true
    kubectl annotate ec2nodeclass gpu-dra karpenter.k8s.aws/nvidia-consumable-capacity=4 --overwrite

    kubectl apply -f consumable-shares.yaml
    if ! wait_pods_running "app=shares-inference" 8; then
        log_error "❌ FAILED: the 8 replicas did not reach Running"
        return 1
    fi

    local shared_uuids gpus shares nodes rc=0
    shared_uuids=$(gpu_uuids "app=shares-inference" | sort -u)
    gpus=$(echo "$shared_uuids" | grep -c GPU-)
    shares=$(claim_shares "shares-inference-" | sort -u | tr '\n' ' ')
    nodes=$(kubectl get nodeclaims -l karpenter.sh/nodepool=gpu-dra --no-headers | wc -l | tr -d ' ')
    log_info "8 pods on $gpus GPU(s) across $nodes node(s), shares per claim: $shares"
    if [ "$gpus" = "2" ] && [ "$(echo $shares)" = "1" ]; then
        log_test "✅ PASSED: 8 pods share 2 GPUs, one share each"
    else
        log_error "❌ FAILED: expected 2 GPUs and 1 share per claim"
        rc=1
    fi

    log_info "Requesting a whole GPU (all 4 shares) while sharing is on..."
    kubectl apply -f whole-gpu.yaml
    if ! wait_pods_running "app=whole-gpu" 1; then
        log_error "❌ FAILED: whole-gpu did not reach Running"
        return 1
    fi
    local whole_uuid whole_shares
    whole_uuid=$(pod_log_line whole-gpu | grep -oE 'GPU-[0-9a-f-]+')
    whole_shares=$(claim_shares "whole-gpu-")
    if [ "$whole_shares" = "4" ] && [ -n "$whole_uuid" ] && ! echo "$shared_uuids" | grep -q "$whole_uuid"; then
        log_test "✅ PASSED: the whole-GPU claim took all 4 shares of a GPU no other pod uses"
    else
        log_error "❌ FAILED: expected 4 shares on an unshared GPU, got shares=$whole_shares on $whole_uuid"
        rc=1
    fi

    kubectl delete -f whole-gpu.yaml -f consumable-shares.yaml --wait=true &> /dev/null || true
    kubectl annotate ec2nodeclass gpu-dra karpenter.k8s.aws/nvidia-consumable-capacity- &> /dev/null || true
    return $rc
}

# ============================================================================
# MAIN
# ============================================================================

main() {
    local target="${1:-all}" exit_code=0
    case "$target" in
        scenario1|scenario2|scenario3|all) ;;
        *)
            echo "Usage: $0 [scenario1|scenario2|scenario3|all]"
            exit 1
            ;;
    esac

    check_prerequisites
    trap cleanup EXIT
    deploy_nodepool

    case "$target" in
        scenario1) test_scenario1 || exit_code=1 ;;
        scenario2) test_scenario2 || exit_code=1 ;;
        scenario3) test_scenario3 || exit_code=1 ;;
        all)
            test_scenario1 || exit_code=1
            test_scenario2 || exit_code=1
            test_scenario3 || exit_code=1
            ;;
    esac

    if [ $exit_code -eq 0 ]; then
        log_test "=== ALL TESTS PASSED ==="
    else
        log_error "=== SOME TESTS FAILED ==="
    fi
    exit $exit_code
}

main "$@"
