#!/bin/bash
# Test script for the CapacityBuffers blueprint
# This script validates that the blueprint works as documented in the README
#
# Prerequisites:
# - kubectl configured with access to an EKS cluster
# - Karpenter v1.14.0+ installed with the CapacityBuffer feature gate enabled
# - karpenter-crd chart at v1.14.0+ (ships the CapacityBuffer CRD)
# - Environment variables set: CLUSTER_NAME, KARPENTER_NODE_IAM_ROLE_NAME
# - Scenario 5 only: Kueue v0.21+ with enableAlphaAPIs=true and the
#   CapacityBufferACC feature gate (skipped in 'all' when Kueue is missing),
#   and Karpenter v1.15.0+.
#   The same applies to scenario5-partial, scenario5-baseline,
#   scenario5-reserved, and scenario5-reserved-overflow.
# - scenario5-reserved and scenario5-reserved-overflow only: the aws CLI, and
#   CAPACITY_RESERVATION_ID set to an ODCR made by 'reserved-odcr-create'.
#   'all' doesn't run them, or scenario5-baseline (about 40 minutes of GPU time).
#
# Usage: ./test.sh [scenario1|scenario2|scenario3|scenario4|scenario5|scenario5-partial|all]
#        ./test.sh scenario5-baseline
#        ./test.sh reserved-odcr-create                     # buys the ODCR, prints its ID
#        CAPACITY_RESERVATION_ID=cr-... ./test.sh scenario5-reserved
#        CAPACITY_RESERVATION_ID=cr-... ./test.sh scenario5-reserved-overflow
#        CAPACITY_RESERVATION_ID=cr-... ./test.sh reserved-odcr-cancel  # cancels it

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Test configuration
TIMEOUT_NODE_READY=300  # 5 minutes (GPU nodes can take longer, handled separately)
TIMEOUT_GPU_NODE_READY=420
TIMEOUT_POD_READY=90
TIMEOUT_BUFFER_READY=90

log_info() { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }
log_test() { echo -e "${GREEN}[TEST]${NC} $1"; }

# Check prerequisites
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

    # Check CapacityBuffer feature gate
    FEATURE_GATES=$(kubectl -n karpenter get deployment karpenter -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="FEATURE_GATES")].value}' 2>/dev/null || echo "")
    if [[ ! "$FEATURE_GATES" == *"CapacityBuffer=true"* ]]; then
        log_error "CapacityBuffer feature gate is not enabled in Karpenter"
        log_info "Enable it with: helm upgrade karpenter ... --set 'settings.featureGates.capacityBuffer=true'"
        exit 1
    fi

    # Check the CapacityBuffer CRD exists (ships in karpenter-crd v1.14.0+)
    if ! kubectl get crd capacitybuffers.autoscaling.x-k8s.io &> /dev/null; then
        log_error "CapacityBuffer CRD not found. Upgrade the karpenter-crd chart to v1.14.0+"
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

    log_info "Using cluster: $CLUSTER_NAME, IAM role: $KARPENTER_NODE_IAM_ROLE_NAME"
    log_info "Prerequisites check passed"
}

# Prepare the shared NodePool/EC2NodeClass used by scenarios 1, 2, and 4
deploy_shared_nodepool() {
    log_info "Deploying shared NodePool (reuses the cluster's default EC2NodeClass)..."
    kubectl apply -f nodepool.yaml
    kubectl apply -f podtemplate.yaml

    # The NodePool references the cluster's shared 'default' EC2NodeClass, so
    # there's no per-scenario EC2NodeClass lifecycle to wait on here. Just
    # confirm the referenced NodeClass is Ready.
    log_info "Verifying EC2NodeClass/default is Ready..."
    local ready
    ready=$(kubectl get ec2nodeclass default -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
    if [ "$ready" != "True" ]; then
        log_error "EC2NodeClass/default is not Ready. The blueprint requires the repo's default EC2NodeClass."
        exit 1
    fi
}

cleanup_shared_nodepool() {
    kubectl delete -f nodepool.yaml --ignore-not-found=true 2>/dev/null || true
    kubectl delete -f podtemplate.yaml --ignore-not-found=true 2>/dev/null || true
}

# Wait for a CapacityBuffer to report Provisioning=True
wait_for_buffer_provisioned() {
    local buffer_name=$1
    local timeout=$TIMEOUT_BUFFER_READY
    local elapsed=0

    log_info "Waiting for CapacityBuffer/$buffer_name to report Provisioning=True..."

    while [ $elapsed -lt $timeout ]; do
        status=$(kubectl get capacitybuffer "$buffer_name" -o jsonpath='{.status.conditions[?(@.type=="Provisioning")].status}' 2>/dev/null || echo "")
        if [ "$status" == "True" ]; then
            log_info "CapacityBuffer/$buffer_name is Provisioning=True"
            return 0
        fi
        sleep 10
        elapsed=$((elapsed + 10))
        echo -n "."
    done
    echo ""
    log_error "Timeout waiting for CapacityBuffer/$buffer_name to reach Provisioning=True"
    kubectl get capacitybuffer "$buffer_name" -o yaml 2>/dev/null || true
    return 1
}

# Wait for nodeclaim to be ready
wait_for_nodeclaim() {
    local label_selector=$1
    local expected_count=$2
    local timeout=${3:-$TIMEOUT_NODE_READY}
    local elapsed=0

    log_info "Waiting for $expected_count nodeclaim(s) with selector '$label_selector' to be ready..."

    while [ $elapsed -lt $timeout ]; do
        ready_count=$(kubectl get nodeclaims -l "$label_selector" --no-headers 2>/dev/null | grep -c "True" || true)
        ready_count=${ready_count:-0}
        ready_count=$((ready_count + 0))
        if [ "$ready_count" -ge "$expected_count" ]; then
            log_info "$ready_count nodeclaim(s) ready"
            return 0
        fi
        sleep 10
        elapsed=$((elapsed + 10))
        echo -n "."
    done
    echo ""
    log_error "Timeout waiting for nodeclaims to be ready"
    kubectl get nodeclaims -l "$label_selector" 2>/dev/null || true
    return 1
}

# Wait for pods to be running
wait_for_pods() {
    local label_selector=$1
    local expected_count=$2
    local timeout=${3:-$TIMEOUT_POD_READY}
    local elapsed=0

    log_info "Waiting for $expected_count pod(s) with selector '$label_selector' to be running..."

    while [ $elapsed -lt $timeout ]; do
        running_count=$(kubectl get pods -l "$label_selector" --no-headers 2>/dev/null | grep -c "Running" || true)
        running_count=${running_count:-0}
        running_count=$((running_count + 0))
        if [ "$running_count" -ge "$expected_count" ]; then
            log_info "$running_count pod(s) running"
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    log_error "Timeout waiting for pods to be running"
    kubectl get pods -l "$label_selector" 2>/dev/null || true
    return 1
}

# ============================================================================
# SCENARIO 1: Fixed-size buffer
# ============================================================================
cleanup_scenario1() {
    log_info "Cleaning up Scenario 1..."
    kubectl delete -f capacity-buffer-fixed.yaml --ignore-not-found=true 2>/dev/null || true
    kubectl delete -f podtemplate.yaml --ignore-not-found=true 2>/dev/null || true
    kubectl delete -f workload.yaml --ignore-not-found=true 2>/dev/null || true
    sleep 10
}

test_scenario1() {
    log_test "=== SCENARIO 1: Fixed-size buffer ==="

    cleanup_scenario1
    deploy_shared_nodepool

    # Deploy the existing app first, before the buffer exists, to mirror the
    # real starting point: an app already running on an existing NodePool.
    log_info "Deploying web-app (already running, 2 replicas)..."
    kubectl apply -f workload.yaml
    if ! wait_for_pods "app=web-app" 2 60; then
        log_error "❌ FAILED: baseline web-app did not reach Running"
        cleanup_scenario1
        return 1
    fi

    log_info "Adding a fixed-size CapacityBuffer (3 replicas) alongside web-app..."
    kubectl apply -f podtemplate.yaml
    kubectl apply -f capacity-buffer-fixed.yaml

    if ! wait_for_buffer_provisioned "web-app-buffer"; then
        cleanup_scenario1
        return 1
    fi

    # NOTE: the 3 requested chunks (1 CPU/1Gi each) can bin-pack onto a
    # single node, or reuse slack on web-app's existing node, the same way
    # real pods with identical requests would. This is correct Karpenter
    # behavior, not a bug, so we only assert >=1 node here.
    if ! wait_for_nodeclaim "intent=capacity-buffer" 1; then
        log_error "Expected at least 1 node provisioned for the buffer"
        cleanup_scenario1
        return 1
    fi

    # Core assertion: adding the buffer never changes web-app's own pod count
    log_info "Verifying web-app's pod count is unaffected by the buffer..."
    web_app_pod_count=$(kubectl get pods -l app=web-app --no-headers 2>/dev/null | wc -l | tr -d ' ')
    if [ "$web_app_pod_count" -ne 2 ]; then
        log_error "❌ FAILED: Expected web-app to still have 2 pods, found $web_app_pod_count"
        cleanup_scenario1
        return 1
    fi
    log_test "✅ PASSED: web-app pod count unaffected by adding the buffer"

    # Scale the real workload onto the pre-warmed capacity
    log_info "Scaling web-app to 5 replicas onto pre-warmed nodes..."
    kubectl scale deployment web-app --replicas=5

    if ! wait_for_pods "app=web-app" 5 30; then
        log_error "❌ FAILED: Pods did not become Running quickly on pre-warmed capacity"
        cleanup_scenario1
        return 1
    fi
    log_test "✅ PASSED: Real workload scheduled instantly onto pre-warmed buffer capacity"

    cleanup_scenario1
    return 0
}

# ============================================================================
# SCENARIO 2: Buffer that tracks a Deployment's size
# ============================================================================
cleanup_scenario2() {
    log_info "Cleaning up Scenario 2..."
    kubectl delete -f capacity-buffer-scalable.yaml --ignore-not-found=true 2>/dev/null || true
    kubectl delete -f workload-scalable.yaml --ignore-not-found=true 2>/dev/null || true
    sleep 10
}

test_scenario2() {
    log_test "=== SCENARIO 2: Buffer that tracks a Deployment's size ==="

    cleanup_scenario2
    deploy_shared_nodepool

    log_info "Deploying api-service (5 replicas) and its 20% CapacityBuffer..."
    kubectl apply -f workload-scalable.yaml
    kubectl apply -f capacity-buffer-scalable.yaml

    if ! wait_for_buffer_provisioned "api-service-buffer"; then
        cleanup_scenario2
        return 1
    fi

    replicas=$(kubectl get capacitybuffer api-service-buffer -o jsonpath='{.status.replicas}' 2>/dev/null || echo "0")
    log_info "Buffer replicas at 5-replica Deployment: $replicas (expected 1)"
    if [ "$replicas" != "1" ]; then
        log_error "❌ FAILED: Expected buffer replicas=1, got $replicas"
        cleanup_scenario2
        return 1
    fi

    log_info "Scaling api-service to 20 replicas..."
    kubectl scale deployment api-service --replicas=20

    log_info "Waiting up to 60s for the buffer to recalculate (30s poll interval)..."
    elapsed=0
    while [ $elapsed -lt 60 ]; do
        replicas=$(kubectl get capacitybuffer api-service-buffer -o jsonpath='{.status.replicas}' 2>/dev/null || echo "0")
        if [ "$replicas" == "4" ]; then
            break
        fi
        sleep 10
        elapsed=$((elapsed + 10))
    done

    log_info "Buffer replicas at 20-replica Deployment: $replicas (expected 4)"
    if [ "$replicas" != "4" ]; then
        log_error "❌ FAILED: Expected buffer replicas=4, got $replicas"
        cleanup_scenario2
        return 1
    fi
    log_test "✅ PASSED: Buffer recalculated proportionally as the Deployment scaled"

    cleanup_scenario2
    return 0
}

# ============================================================================
# SCENARIO 3: Pre-warming GPU capacity (with a cost cap)
# ============================================================================
cleanup_scenario3() {
    log_info "Cleaning up Scenario 3..."
    kubectl delete -f workload-gpu.yaml --ignore-not-found=true 2>/dev/null || true
    kubectl delete -f capacity-buffer-gpu.yaml --ignore-not-found=true 2>/dev/null || true
    kubectl delete -f gpu-podtemplate.yaml --ignore-not-found=true 2>/dev/null || true
    kubectl delete -f /tmp/capacity-buffer-gpu-nodepool-test.yaml --ignore-not-found=true 2>/dev/null || true
    sleep 10
}

test_scenario3() {
    log_test "=== SCENARIO 3: Pre-warming GPU capacity ==="

    cleanup_scenario3

    log_info "Deploying GPU NodePool/EC2NodeClass (Bottlerocket, spot+on-demand)..."
    sed "s/<<CLUSTER_NAME>>/$CLUSTER_NAME/g; s/<<KARPENTER_NODE_IAM_ROLE_NAME>>/$KARPENTER_NODE_IAM_ROLE_NAME/g" gpu-nodepool.yaml > /tmp/capacity-buffer-gpu-nodepool-test.yaml
    kubectl apply -f /tmp/capacity-buffer-gpu-nodepool-test.yaml

    # NOTE: Bottlerocket's accelerated AMI variant ships the NVIDIA driver and
    # device plugin pre-installed, no separate device plugin install needed.
    kubectl apply -f gpu-podtemplate.yaml
    kubectl apply -f capacity-buffer-gpu.yaml

    if ! wait_for_nodeclaim "intent=gpu-capacity-buffer" 1 "$TIMEOUT_GPU_NODE_READY"; then
        log_error "❌ FAILED: GPU buffer node was not provisioned"
        cleanup_scenario3
        return 1
    fi

    log_info "Verifying the device plugin registered nvidia.com/gpu as allocatable..."
    elapsed=0
    gpu_alloc=0
    while [ $elapsed -lt 120 ]; do
        gpu_alloc=$(kubectl get nodes -l intent=gpu-capacity-buffer -o jsonpath='{.items[0].status.allocatable.nvidia\.com/gpu}' 2>/dev/null || echo "0")
        if [ -n "$gpu_alloc" ] && [ "$gpu_alloc" != "0" ]; then
            break
        fi
        sleep 10
        elapsed=$((elapsed + 10))
    done

    if [ -z "$gpu_alloc" ] || [ "$gpu_alloc" == "0" ]; then
        log_error "❌ FAILED: nvidia.com/gpu not allocatable on the pre-warmed node"
        cleanup_scenario3
        return 1
    fi
    log_test "✅ PASSED: GPU node pre-warmed with $gpu_alloc allocatable GPU(s) before real demand arrived"

    log_info "Deploying real GPU workload..."
    kubectl apply -f workload-gpu.yaml

    local phase=""
    elapsed=0
    while [ $elapsed -lt 60 ]; do
        phase=$(kubectl get pod gpu-inference -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
        if [ "$phase" == "Running" ] || [ "$phase" == "Succeeded" ]; then
            break
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done

    if [ "$phase" != "Running" ] && [ "$phase" != "Succeeded" ]; then
        log_error "❌ FAILED: gpu-inference pod did not start quickly on the pre-warmed node"
        cleanup_scenario3
        return 1
    fi
    log_test "✅ PASSED: Real GPU workload started immediately on pre-warmed capacity"

    cleanup_scenario3
    return 0
}

# ============================================================================
# SCENARIO 4: Forecast-driven buffers
# ============================================================================
cleanup_scenario4() {
    log_info "Cleaning up Scenario 4..."
    kubectl delete -f workload-forecast.yaml --ignore-not-found=true 2>/dev/null || true
    kubectl delete -f capacity-buffer-forecast.yaml --ignore-not-found=true 2>/dev/null || true
    sleep 10
}

test_scenario4() {
    log_test "=== SCENARIO 4: Forecast-driven buffers ==="

    cleanup_scenario4
    deploy_shared_nodepool

    log_info "Deploying forecast-driven buffer starting at 0 replicas..."
    kubectl apply -f capacity-buffer-forecast.yaml
    sleep 5

    log_info "Running the forecast predictor (forecast=3, lead time=30s)..."
    ./forecast-predictor.sh forecast-driven-buffer 3 30

    # NOTE: like Scenario 1, the 3 requested chunks (1 CPU/1Gi each) bin-pack
    # onto a single node, so we only assert >=1 node here.
    if ! wait_for_nodeclaim "intent=capacity-buffer" 1 120; then
        log_error "❌ FAILED: Forecast-driven buffer did not provision nodes ahead of real demand"
        cleanup_scenario4
        return 1
    fi
    log_test "✅ PASSED: Nodes were pre-provisioned during the simulated forecast window"

    log_info "Scaling the real workload to the forecasted count..."
    kubectl apply -f workload-forecast.yaml
    kubectl scale deployment web-app-forecast --replicas=3

    if ! wait_for_pods "app=web-app-forecast" 3 30; then
        log_error "❌ FAILED: Pods did not land instantly on forecast-provisioned capacity"
        cleanup_scenario4
        return 1
    fi
    log_test "✅ PASSED: Real workload landed instantly on forecast-provisioned capacity"

    cleanup_scenario4
    return 0
}

# ============================================================================
# SCENARIO 5: Kueue admits GPU jobs only after Karpenter has the capacity
# ============================================================================

# Returns 0 if Kueue's CapacityBuffer admission check can run on this cluster
kueue_capacity_buffer_available() {
    kubectl get crd capacitybufferconfigs.kueue.x-k8s.io &> /dev/null || return 1
    local args
    args=$(kubectl -n kueue-system get deployment kueue-controller-manager -o jsonpath='{.spec.template.spec.containers[0].args}' 2>/dev/null || echo "")
    [[ "$args" == *"CapacityBufferACC=true"* ]]
}

cleanup_scenario5() {
    log_info "Cleaning up Scenario 5..."
    kubectl delete -f kueue-job.yaml --ignore-not-found=true 2>/dev/null || true
    kubectl delete -f kueue-setup.yaml --ignore-not-found=true 2>/dev/null || true
    kubectl delete -f /tmp/capacity-buffer-gpu-nodepool-test.yaml --ignore-not-found=true --wait=false 2>/dev/null || true
    sleep 10
}

# Prints the Workload of a Job, or nothing if Kueue hasn't created it yet
workload_for_job() {
    local uid
    uid=$(kubectl get job "$1" -o jsonpath='{.metadata.uid}' 2>/dev/null || echo "")
    [ -z "$uid" ] && return 0
    kubectl get workloads -l kueue.x-k8s.io/job-uid="$uid" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true
}

# Prints when the Workload of a Job reserved quota, passed its check, and was admitted
print_workload_timeline() {
    local wl
    wl=$(workload_for_job "$1")
    [ -z "$wl" ] && return 0
    log_info "Workload/$wl timeline (lastTransitionTime of each condition):"
    kubectl get workload "$wl" -o custom-columns='QUOTA_RESERVED:.status.conditions[?(@.type=="QuotaReserved")].lastTransitionTime,CHECK_STATE:.status.admissionChecks[0].state,CHECK_CHANGED:.status.admissionChecks[0].lastTransitionTime,ADMITTED:.status.conditions[?(@.type=="Admitted")].lastTransitionTime' 2>/dev/null || true
}

# Prints when Karpenter launched, registered, and initialized each NodeClaim
print_nodeclaim_timeline() {
    log_info "NodeClaim timeline for '$1' (lastTransitionTime of each condition):"
    kubectl get nodeclaims -l "$1" -o custom-columns='NAME:.metadata.name,TYPE:.metadata.labels.node\.kubernetes\.io/instance-type,CAPACITY:.metadata.labels.karpenter\.sh/capacity-type,CREATED:.metadata.creationTimestamp,LAUNCHED:.status.conditions[?(@.type=="Launched")].lastTransitionTime,REGISTERED:.status.conditions[?(@.type=="Registered")].lastTransitionTime,INITIALIZED:.status.conditions[?(@.type=="Initialized")].lastTransitionTime' 2>/dev/null || true
}

# Prints the state of the first admission check on the gpu-training Workload
workload_check_state() {
    kubectl get workloads -l kueue.x-k8s.io/job-uid="$(kubectl get job gpu-training -o jsonpath='{.metadata.uid}' 2>/dev/null)" \
        -o jsonpath='{.items[0].status.admissionChecks[0].state}' 2>/dev/null || echo ""
}

test_scenario5() {
    log_test "=== SCENARIO 5: Kueue admits GPU jobs only after Karpenter has the capacity ==="

    if ! kueue_capacity_buffer_available; then
        log_error "Kueue v0.21+ with enableAlphaAPIs=true and the CapacityBufferACC feature gate is required"
        log_info "See the 'Install Kueue with the CapacityBuffer admission check' step in the README"
        return 2
    fi

    cleanup_scenario5

    log_info "Deploying GPU NodePool/EC2NodeClass (shared with Scenario 3)..."
    sed "s/<<CLUSTER_NAME>>/$CLUSTER_NAME/g; s/<<KARPENTER_NODE_IAM_ROLE_NAME>>/$KARPENTER_NODE_IAM_ROLE_NAME/g" gpu-nodepool.yaml > /tmp/capacity-buffer-gpu-nodepool-test.yaml
    kubectl apply -f /tmp/capacity-buffer-gpu-nodepool-test.yaml

    log_info "Deploying Kueue ResourceFlavor, ClusterQueue, LocalQueue, AdmissionCheck, CapacityBufferConfig..."
    kubectl apply -f kueue-setup.yaml

    local elapsed=0 active=""
    while [ $elapsed -lt 60 ]; do
        active=$(kubectl get clusterqueue gpu-cluster-queue -o jsonpath='{.status.conditions[?(@.type=="Active")].status}' 2>/dev/null || echo "")
        [ "$active" == "True" ] && break
        sleep 5
        elapsed=$((elapsed + 5))
    done
    if [ "$active" != "True" ]; then
        log_error "❌ FAILED: ClusterQueue gpu-cluster-queue did not become Active"
        kubectl get clusterqueue gpu-cluster-queue -o yaml 2>/dev/null || true
        cleanup_scenario5
        return 1
    fi
    log_test "✅ PASSED: ClusterQueue is Active with the CapacityBuffer admission check"

    local gpu_nodes_before
    gpu_nodes_before=$(kubectl get nodes -l intent=gpu-capacity-buffer --no-headers 2>/dev/null | wc -l | tr -d ' ')

    log_info "Submitting the 2-worker GPU Job to Kueue..."
    kubectl apply -f kueue-job.yaml

    # Phase 1: quota reserved, check Pending, a Kueue-owned CapacityBuffer exists,
    # and the Job has no pods yet. Only observable when no GPU node exists yet.
    if [ "$gpu_nodes_before" -eq 0 ]; then
        log_info "Waiting for Kueue to create a CapacityBuffer while the check is Pending..."
        local buffer="" state=""
        elapsed=0
        while [ $elapsed -lt 60 ]; do
            buffer=$(kubectl get capacitybuffers -l kueue.x-k8s.io/managed=true -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
            state=$(workload_check_state)
            [ -n "$buffer" ] && [ "$state" == "Pending" ] && break
            sleep 3
            elapsed=$((elapsed + 3))
        done
        if [ -z "$buffer" ] || [ "$state" != "Pending" ]; then
            log_error "❌ FAILED: expected a Kueue-managed CapacityBuffer and a Pending check (buffer='$buffer', state='$state')"
            cleanup_scenario5
            return 1
        fi
        local pods
        pods=$(kubectl get pods -l job-name=gpu-training --no-headers 2>/dev/null | wc -l | tr -d ' ')
        if [ "$pods" -ne 0 ]; then
            log_error "❌ FAILED: Job created $pods pod(s) before the admission check was Ready"
            cleanup_scenario5
            return 1
        fi
        log_test "✅ PASSED: Kueue created CapacityBuffer/$buffer and held the Job (no pods) while capacity was missing"
    else
        log_warn "A GPU node already exists, so the Pending phase may be skipped. Skipping the Pending assertions."
    fi

    # Phase 2: Karpenter reports FitsExistingCapacity and Kueue admits the Job
    log_info "Waiting for the admission check to become Ready (GPU nodes can take a few minutes)..."
    elapsed=0
    while [ $elapsed -lt "$TIMEOUT_GPU_NODE_READY" ]; do
        state=$(workload_check_state)
        [ "$state" == "Ready" ] && break
        sleep 10
        elapsed=$((elapsed + 10))
        echo -n "."
    done
    echo ""
    if [ "$state" != "Ready" ]; then
        log_error "❌ FAILED: admission check did not become Ready (state='$state')"
        kubectl get workloads -o yaml 2>/dev/null | tail -40 || true
        cleanup_scenario5
        return 1
    fi
    log_test "✅ PASSED: Karpenter provisioned the capacity and Kueue admitted the Job"
    print_workload_timeline "gpu-training"

    # Phase 3: the Job runs to completion on the buffered capacity
    log_info "Waiting for the Job to complete..."
    local succeeded=""
    elapsed=0
    while [ $elapsed -lt 240 ]; do
        succeeded=$(kubectl get job gpu-training -o jsonpath='{.status.succeeded}' 2>/dev/null || echo "")
        [ "$succeeded" == "2" ] && break
        sleep 10
        elapsed=$((elapsed + 10))
    done
    if [ "$succeeded" != "2" ]; then
        log_error "❌ FAILED: Job gpu-training did not complete (succeeded='$succeeded')"
        kubectl get pods -l job-name=gpu-training -o wide 2>/dev/null || true
        cleanup_scenario5
        return 1
    fi
    if ! kubectl logs -l job-name=gpu-training --tail=-1 2>/dev/null | grep -q "NVIDIA-SMI"; then
        log_error "❌ FAILED: Job pods did not print nvidia-smi output"
        cleanup_scenario5
        return 1
    fi
    log_test "✅ PASSED: Both GPU workers ran nvidia-smi on the capacity Kueue waited for"
    print_nodeclaim_timeline "intent=gpu-capacity-buffer"

    local leftover
    leftover=$(kubectl get capacitybuffers -l kueue.x-k8s.io/managed=true --no-headers 2>/dev/null | wc -l | tr -d ' ')
    if [ "$leftover" -ne 0 ]; then
        log_error "❌ FAILED: Kueue left $leftover CapacityBuffer(s) behind after the Job's pods were created"
        cleanup_scenario5
        return 1
    fi
    log_test "✅ PASSED: Kueue deleted the CapacityBuffer once the Job's pods existed"

    kubectl get events --field-selector involvedObject.kind=Workload,reason=Admitted -o jsonpath='{.items[-1:].message}{"\n"}' 2>/dev/null || true

    cleanup_scenario5
    return 0
}

# ============================================================================
# SCENARIO 5 (partial capacity): Kueue never admits a GPU job that Karpenter
# can only partly provide
# ============================================================================
PARTIAL_JOB="gpu-training-partial"
PARTIAL_SELECTOR="intent=gpu-capacity-buffer-capped"
PARTIAL_TIMEOUT_SECONDS=120   # timeoutSeconds in kueue-partial-capacity.yaml
TIMEOUT_GPU_NODE_GONE=900

# Converts an RFC 3339 UTC timestamp to epoch seconds (GNU or BSD date)
to_epoch() {
    date -u -d "$1" +%s 2>/dev/null || date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s 2>/dev/null || echo ""
}

# Waits until nothing matches 'kubectl get <args>'
wait_until_gone() {
    local what=$1 timeout=$2
    shift 2
    local elapsed=0
    while [ $elapsed -lt "$timeout" ]; do
        if [ -z "$(kubectl get "$@" --no-headers --ignore-not-found 2>/dev/null)" ]; then
            [ $elapsed -gt 0 ] && log_info "$what gone after ${elapsed}s"
            return 0
        fi
        sleep 10
        elapsed=$((elapsed + 10))
    done
    log_error "$what still present after ${timeout}s"
    kubectl get "$@" 2>/dev/null || true
    return 1
}

cleanup_scenario5_partial() {
    log_info "Cleaning up Scenario 5 (partial capacity)..."
    kubectl delete -f kueue-job-partial.yaml --ignore-not-found=true 2>/dev/null || true
    kubectl delete -f kueue-partial-capacity.yaml --ignore-not-found=true --wait=false 2>/dev/null || true
    kubectl delete -f /tmp/capacity-buffer-gpu-nodepool-test.yaml --ignore-not-found=true --wait=false 2>/dev/null || true
    # A NodeClaim left from this test still counts toward the capped NodePool,
    # and a terminating EC2NodeClass can't launch nodes, so wait for both.
    wait_until_gone "Capped GPU NodeClaims" "$TIMEOUT_GPU_NODE_GONE" nodeclaims -l "$PARTIAL_SELECTOR" || true
    wait_until_gone "EC2NodeClass/gpu-capacity-buffer" "$TIMEOUT_GPU_NODE_GONE" ec2nodeclass gpu-capacity-buffer || true
}

# Fails if Kueue admitted the partial Job or the Job created pods
partial_not_admitted() {
    local wl=$1 admitted pods
    admitted=$(kubectl get workload "$wl" -o jsonpath='{.status.conditions[?(@.type=="Admitted")].status}' 2>/dev/null || echo "")
    pods=$(kubectl get pods -l job-name="$PARTIAL_JOB" --no-headers 2>/dev/null | wc -l | tr -d ' ')
    if [ "$admitted" == "True" ] || [ "$pods" -ne 0 ]; then
        log_error "❌ FAILED: Kueue admitted the partial Job (Admitted='$admitted', pods=$pods)"
        return 1
    fi
    return 0
}

partial_buffers() {
    kubectl get capacitybuffers -l kueue.x-k8s.io/managed=true -o jsonpath='{range .items[?(@.metadata.ownerReferences[0].name=="'"$1"'")]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true
}

print_partial_status() {
    local wl=$1
    kubectl get workload "$wl" -o custom-columns='NAME:.metadata.name,QUOTA:.status.conditions[?(@.type=="QuotaReserved")].status,ADMITTED:.status.conditions[?(@.type=="Admitted")].status,EVICTED:.status.conditions[?(@.type=="Evicted")].reason,CHECK:.status.admissionChecks[0].state,REQUEUE_AT:.status.requeueState.requeueAt' 2>/dev/null || true
    kubectl get capacitybuffers -l kueue.x-k8s.io/managed=true -o custom-columns='NAME:.metadata.name,REPLICAS:.status.replicas,PROVISIONING:.status.conditions[?(@.type=="Provisioning")].reason' 2>/dev/null || true
    kubectl get nodeclaims -l "$PARTIAL_SELECTOR" 2>/dev/null || true
}

test_scenario5_partial() {
    log_test "=== SCENARIO 5 (partial capacity): Kueue doesn't admit a GPU job that Karpenter can only partly provide ==="

    if ! kueue_capacity_buffer_available; then
        log_error "Kueue v0.21+ with enableAlphaAPIs=true and the CapacityBufferACC feature gate is required"
        return 2
    fi

    cleanup_scenario5_partial

    log_info "Deploying the GPU EC2NodeClass (gpu-nodepool.yaml) and the capped NodePool and Kueue objects..."
    sed "s/<<CLUSTER_NAME>>/$CLUSTER_NAME/g; s/<<KARPENTER_NODE_IAM_ROLE_NAME>>/$KARPENTER_NODE_IAM_ROLE_NAME/g" gpu-nodepool.yaml > /tmp/capacity-buffer-gpu-nodepool-test.yaml
    kubectl apply -f /tmp/capacity-buffer-gpu-nodepool-test.yaml
    kubectl apply -f kueue-partial-capacity.yaml

    local elapsed=0 active=""
    while [ $elapsed -lt 60 ]; do
        active=$(kubectl get clusterqueue gpu-capped-cluster-queue -o jsonpath='{.status.conditions[?(@.type=="Active")].status}' 2>/dev/null || echo "")
        [ "$active" == "True" ] && break
        sleep 5
        elapsed=$((elapsed + 5))
    done
    if [ "$active" != "True" ]; then
        log_error "❌ FAILED: ClusterQueue gpu-capped-cluster-queue did not become Active"
        cleanup_scenario5_partial
        return 1
    fi

    log_info "Submitting the 2-worker GPU Job to the capped queue (the NodePool allows 1 GPU)..."
    kubectl apply -f kueue-job-partial.yaml

    local wl=""
    elapsed=0
    while [ $elapsed -lt 30 ]; do
        wl=$(workload_for_job "$PARTIAL_JOB")
        [ -n "$wl" ] && break
        sleep 2
        elapsed=$((elapsed + 2))
    done
    if [ -z "$wl" ]; then
        log_error "❌ FAILED: Kueue did not create a Workload for Job/$PARTIAL_JOB"
        cleanup_scenario5_partial
        return 1
    fi

    # Phase 1: quota reserved, check Pending, buffer created, and Karpenter
    # launches one NodeClaim, the most the NodePool limit allows.
    log_info "Waiting for the buffer and for Karpenter to launch the one NodeClaim the limit allows..."
    local state="" buffer="" nodeclaims=0
    elapsed=0
    while [ $elapsed -lt 90 ]; do
        partial_not_admitted "$wl" || { cleanup_scenario5_partial; return 1; }
        state=$(kubectl get workload "$wl" -o jsonpath='{.status.admissionChecks[0].state}' 2>/dev/null || echo "")
        buffer=$(partial_buffers "$wl")
        nodeclaims=$(kubectl get nodeclaims -l "$PARTIAL_SELECTOR" --no-headers 2>/dev/null | wc -l | tr -d ' ')
        [ "$state" == "Pending" ] && [ -n "$buffer" ] && [ "$nodeclaims" -ge 1 ] && break
        sleep 3
        elapsed=$((elapsed + 3))
    done
    if [ "$state" != "Pending" ] || [ -z "$buffer" ] || [ "$nodeclaims" -lt 1 ]; then
        log_error "❌ FAILED: expected a Pending check, a buffer, and 1 NodeClaim (state='$state', buffer='$buffer', nodeclaims=$nodeclaims)"
        print_partial_status "$wl"
        cleanup_scenario5_partial
        return 1
    fi
    print_partial_status "$wl"
    log_test "✅ PASSED: Karpenter launched $nodeclaims NodeClaim for the 2-replica buffer and Kueue kept the Job suspended"

    local reserved_at
    reserved_at=$(kubectl get workload "$wl" -o jsonpath='{.status.conditions[?(@.type=="QuotaReserved")].lastTransitionTime}' 2>/dev/null)

    # Phase 2: the job stays unadmitted until timeoutSeconds, then Kueue evicts it.
    log_info "Waiting for timeoutSeconds (${PARTIAL_TIMEOUT_SECONDS}s from quota reservation) to pass..."
    local evicted="" max_nodeclaims=$nodeclaims
    elapsed=0
    while [ $elapsed -lt $((PARTIAL_TIMEOUT_SECONDS + 90)) ]; do
        partial_not_admitted "$wl" || { cleanup_scenario5_partial; return 1; }
        nodeclaims=$(kubectl get nodeclaims -l "$PARTIAL_SELECTOR" --no-headers 2>/dev/null | wc -l | tr -d ' ')
        [ "$nodeclaims" -gt "$max_nodeclaims" ] && max_nodeclaims=$nodeclaims
        evicted=$(kubectl get workload "$wl" -o jsonpath='{.status.conditions[?(@.type=="Evicted")].reason}' 2>/dev/null || echo "")
        [ "$evicted" == "AdmissionCheck" ] && break
        sleep 2
        elapsed=$((elapsed + 2))
    done
    if [ "$evicted" != "AdmissionCheck" ]; then
        log_error "❌ FAILED: Kueue did not evict the Workload after timeoutSeconds (Evicted reason='$evicted')"
        print_partial_status "$wl"
        cleanup_scenario5_partial
        return 1
    fi
    if [ "$max_nodeclaims" -gt 1 ]; then
        log_error "❌ FAILED: Karpenter launched $max_nodeclaims NodeClaims, the NodePool limit allows 1"
        cleanup_scenario5_partial
        return 1
    fi
    local evicted_at
    evicted_at=$(kubectl get workload "$wl" -o jsonpath='{.status.conditions[?(@.type=="Evicted")].lastTransitionTime}' 2>/dev/null)
    if ! kubectl get events --field-selector involvedObject.name="$wl",reason=UpdatedAdmissionCheck -o jsonpath='{range .items[*]}{.message}{"\n"}{end}' 2>/dev/null | grep -q "updated state to Retry"; then
        log_error "❌ FAILED: no event shows the admission check reaching Retry"
        cleanup_scenario5_partial
        return 1
    fi
    log_test "✅ PASSED: the admission check reached Retry and Kueue evicted the never-admitted Workload"

    # Phase 3: quota released, buffer deleted, workload waiting for its backoff
    local quota="" requeue_at=""
    elapsed=0
    while [ $elapsed -lt 30 ]; do
        quota=$(kubectl get workload "$wl" -o jsonpath='{.status.conditions[?(@.type=="QuotaReserved")].status}' 2>/dev/null || echo "")
        buffer=$(partial_buffers "$wl")
        requeue_at=$(kubectl get workload "$wl" -o jsonpath='{.status.requeueState.requeueAt}' 2>/dev/null || echo "")
        [ "$quota" == "False" ] && [ -z "$buffer" ] && [ -n "$requeue_at" ] && break
        sleep 2
        elapsed=$((elapsed + 2))
    done
    print_partial_status "$wl"
    if [ "$quota" != "False" ] || [ -n "$buffer" ] || [ -z "$requeue_at" ]; then
        log_error "❌ FAILED: expected released quota, no buffer, and a requeue time (quota='$quota', buffer='$buffer', requeueAt='$requeue_at')"
        cleanup_scenario5_partial
        return 1
    fi
    log_test "✅ PASSED: Kueue released the quota, deleted the buffer, and scheduled a requeue at $requeue_at"

    # Phase 4: after the backoff, Kueue reserves quota again and creates a new buffer
    log_info "Waiting for the backoff to pass and Kueue to retry the Workload..."
    elapsed=0
    while [ $elapsed -lt 120 ]; do
        partial_not_admitted "$wl" || { cleanup_scenario5_partial; return 1; }
        quota=$(kubectl get workload "$wl" -o jsonpath='{.status.conditions[?(@.type=="QuotaReserved")].status}' 2>/dev/null || echo "")
        buffer=$(partial_buffers "$wl")
        [ "$quota" == "True" ] && [ -n "$buffer" ] && break
        sleep 2
        elapsed=$((elapsed + 2))
    done
    if [ "$quota" != "True" ] || [ -z "$buffer" ]; then
        log_error "❌ FAILED: Kueue did not requeue the Workload after the backoff (quota='$quota', buffer='$buffer')"
        print_partial_status "$wl"
        cleanup_scenario5_partial
        return 1
    fi
    partial_not_admitted "$wl" || { cleanup_scenario5_partial; return 1; }
    local requeued_at
    requeued_at=$(kubectl get workload "$wl" -o jsonpath='{.status.conditions[?(@.type=="QuotaReserved")].lastTransitionTime}' 2>/dev/null)
    print_partial_status "$wl"
    log_test "✅ PASSED: Kueue requeued the Workload, reserved quota again, and created a new buffer. The Job was never admitted."

    local t_reserved t_evicted t_requeued
    t_reserved=$(to_epoch "$reserved_at")
    t_evicted=$(to_epoch "$evicted_at")
    t_requeued=$(to_epoch "$requeued_at")
    if [ -n "$t_reserved" ] && [ -n "$t_evicted" ] && [ -n "$t_requeued" ]; then
        log_info "Timing: quota reserved $reserved_at, evicted $((t_evicted - t_reserved))s later (timeoutSeconds=$PARTIAL_TIMEOUT_SECONDS), quota reserved again $((t_requeued - t_evicted))s after eviction"
    fi
    print_nodeclaim_timeline "$PARTIAL_SELECTOR"
    log_info "Workload/$wl events:"
    kubectl get events --field-selector involvedObject.name="$wl" --sort-by=.metadata.creationTimestamp \
        -o custom-columns='TIME:.metadata.creationTimestamp,REASON:.reason,MESSAGE:.message' 2>/dev/null || true

    cleanup_scenario5_partial
    if [ -n "$(kubectl get nodeclaims -l "$PARTIAL_SELECTOR" --no-headers 2>/dev/null)" ]; then
        log_error "❌ FAILED: capped GPU NodeClaims remain after cleanup"
        return 1
    fi
    log_test "✅ PASSED: cleanup removed the capped GPU NodeClaim"
    return 0
}

# ============================================================================
# Shared observation helpers for scenario5-baseline, scenario5-reserved, and
# scenario5-reserved-overflow
# ============================================================================
now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# Prints one line with the state of a Job's Workload, its Kueue buffer, the
# NodeClaims that match a selector, and the Job's pods
state_line() {
    local job=$1 selector=$2 wl wl_state="" buffers="" nodeclaims pods
    wl=$(workload_for_job "$job")
    if [ -n "$wl" ]; then
        wl_state=$(kubectl get workload "$wl" -o jsonpath='quota={.status.conditions[?(@.type=="QuotaReserved")].status} check={.status.admissionChecks[0].state} admitted={.status.conditions[?(@.type=="Admitted")].status} podsReady={.status.conditions[?(@.type=="PodsReady")].status} evicted={.status.conditions[?(@.type=="Evicted")].status}/{.status.conditions[?(@.type=="Evicted")].reason} requeueAt={.status.requeueState.requeueAt}' 2>/dev/null || echo "")
        buffers=$(kubectl get capacitybuffers -l kueue.x-k8s.io/managed=true -o jsonpath='{range .items[?(@.metadata.ownerReferences[0].name=="'"$wl"'")]}{.metadata.name}(replicas={.status.replicas} Provisioning={.status.conditions[?(@.type=="Provisioning")].status}/{.status.conditions[?(@.type=="Provisioning")].reason}: {.status.conditions[?(@.type=="Provisioning")].message}) {end}' 2>/dev/null || echo "")
    fi
    nodeclaims=$(kubectl get nodeclaims -l "$selector" -o jsonpath='{range .items[*]}{.metadata.name}(launched={.status.conditions[?(@.type=="Launched")].status}/{.status.conditions[?(@.type=="Launched")].reason} initialized={.status.conditions[?(@.type=="Initialized")].status} deleting={.metadata.deletionTimestamp}) {end}' 2>/dev/null || echo "")
    pods=$(kubectl get pods -l job-name="$job" -o jsonpath='{range .items[*]}{.metadata.name}={.status.phase} {end}' 2>/dev/null || echo "")
    echo "workload[$wl_state] buffer[$buffers] nodeclaims[$nodeclaims] pods[$pods]"
}

# Prints the state line, with the time, whenever it changes
OBSERVE_LAST=""
observe_state() {
    local line
    line=$(state_line "$1" "$2")
    if [ "$line" != "$OBSERVE_LAST" ]; then
        echo "[$(now_utc)] $line"
        OBSERVE_LAST=$line
    fi
}

# Prints a field of a Workload condition, or nothing
wl_condition() {
    kubectl get workload "$1" -o jsonpath="{.status.conditions[?(@.type==\"$2\")].$3}" 2>/dev/null || echo ""
}

# Prints the Provisioning reason and lastTransitionTime of the Kueue buffer
# that a Workload owns, or nothing
wl_buffer_provisioning() {
    kubectl get capacitybuffers -l kueue.x-k8s.io/managed=true -o jsonpath='{range .items[?(@.metadata.ownerReferences[0].name=="'"$1"'")]}{.status.conditions[?(@.type=="Provisioning")].reason} {.status.conditions[?(@.type=="Provisioning")].lastTransitionTime}{"\n"}{end}' 2>/dev/null | head -1 || true
}

job_pod_count() {
    kubectl get pods -l job-name="$1" ${2:+--field-selector=status.phase=$2} --no-headers 2>/dev/null | wc -l | tr -d ' '
}

# Prints a sorted timeline built from the timestamps on a Job's Workload,
# the NodeClaims and Nodes that match a selector, and the Job's pods
print_object_timeline() {
    local job=$1 selector=$2 wl
    wl=$(workload_for_job "$job")
    log_info "Timeline for Job/$job from object timestamps (UTC). Conditions show their latest transition only:"
    {
        if [ -n "$wl" ]; then
            kubectl get workload "$wl" -o jsonpath='{.metadata.creationTimestamp} Workload created{"\n"}{.status.conditions[?(@.type=="QuotaReserved")].lastTransitionTime} Workload QuotaReserved={.status.conditions[?(@.type=="QuotaReserved")].status}{"\n"}{.status.admissionChecks[0].lastTransitionTime} AdmissionCheck {.status.admissionChecks[0].name}={.status.admissionChecks[0].state}: {.status.admissionChecks[0].message}{"\n"}{.status.conditions[?(@.type=="Admitted")].lastTransitionTime} Workload Admitted={.status.conditions[?(@.type=="Admitted")].status}{"\n"}{.status.conditions[?(@.type=="PodsReady")].lastTransitionTime} Workload PodsReady={.status.conditions[?(@.type=="PodsReady")].status} ({.status.conditions[?(@.type=="PodsReady")].reason}){"\n"}{.status.conditions[?(@.type=="Evicted")].lastTransitionTime} Workload Evicted={.status.conditions[?(@.type=="Evicted")].status} ({.status.conditions[?(@.type=="Evicted")].reason}){"\n"}' 2>/dev/null || true
        fi
        kubectl get nodeclaims -l "$selector" -o jsonpath='{range .items[*]}{.metadata.creationTimestamp} NodeClaim {.metadata.name} created{"\n"}{.status.conditions[?(@.type=="Launched")].lastTransitionTime} NodeClaim {.metadata.name} Launched={.status.conditions[?(@.type=="Launched")].status} ({.metadata.labels.node\.kubernetes\.io/instance-type}, {.metadata.labels.karpenter\.sh/capacity-type}, reservation {.metadata.labels.karpenter\.k8s\.aws/capacity-reservation-id}){"\n"}{.status.conditions[?(@.type=="Registered")].lastTransitionTime} NodeClaim {.metadata.name} Registered={.status.conditions[?(@.type=="Registered")].status}{"\n"}{.status.conditions[?(@.type=="Initialized")].lastTransitionTime} NodeClaim {.metadata.name} Initialized={.status.conditions[?(@.type=="Initialized")].status}{"\n"}{end}' 2>/dev/null || true
        kubectl get nodes -l "$selector" -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].lastTransitionTime} Node {.metadata.name} Ready={.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null || true
        kubectl get pods -l job-name="$job" -o jsonpath='{range .items[*]}{.metadata.creationTimestamp} Pod {.metadata.name} created{"\n"}{.status.conditions[?(@.type=="PodScheduled")].lastTransitionTime} Pod {.metadata.name} PodScheduled={.status.conditions[?(@.type=="PodScheduled")].status} node={.spec.nodeName}{"\n"}{.status.containerStatuses[0].state.running.startedAt} Pod {.metadata.name} container Running{"\n"}{.status.containerStatuses[0].state.terminated.startedAt} Pod {.metadata.name} container started, terminated {.status.containerStatuses[0].state.terminated.finishedAt} ({.status.containerStatuses[0].state.terminated.reason}){"\n"}{end}' 2>/dev/null || true
        if [ -n "${3:-}" ]; then echo "$3"; fi
    } | grep -v '^ ' | grep -v '^$' | sort || true
}

# Prints the events whose object, reason, or message match a pattern
print_matching_events() {
    log_info "Events matching '$1':"
    kubectl get events -A --sort-by=.metadata.creationTimestamp \
        -o custom-columns='CREATED:.metadata.creationTimestamp,LAST:.lastTimestamp,COUNT:.count,KIND:.involvedObject.kind,NAME:.involvedObject.name,REASON:.reason,MESSAGE:.message' 2>/dev/null \
        | grep -E "$1" || true
}

# Prints the log lines since a time that match a pattern, from every running
# Karpenter pod (only the leader provisions, so most lines come from one pod)
print_karpenter_logs() {
    local since=$1 pattern=$2 pod
    log_info "Karpenter log lines since $since matching '$pattern':"
    for pod in $(kubectl -n karpenter get pods -l app.kubernetes.io/name=karpenter --field-selector=status.phase=Running -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true); do
        kubectl -n karpenter logs "$pod" --since-time="$since" 2>/dev/null | grep -E "$pattern" || true
    done
}

# ============================================================================
# SCENARIO 5 (baseline, GPU): the partial-capacity Job on a queue without the
# admission check
# ============================================================================
BASELINE_JOB="gpu-training-baseline"
BASELINE_OBSERVE_SECONDS=2100            # 35 minutes from submission
BASELINE_AFTER_EVICTION_SECONDS=300

cleanup_scenario5_baseline() {
    log_info "Cleaning up Scenario 5 (baseline without the admission check)..."
    kubectl delete -f kueue-job-baseline.yaml --ignore-not-found=true 2>/dev/null || true
    kubectl delete -f kueue-no-check.yaml --ignore-not-found=true --timeout=180s 2>/dev/null || true
    cleanup_scenario5_partial
}

test_scenario5_baseline() {
    log_test "=== SCENARIO 5 (baseline): the 2-worker GPU Job on a queue without the admission check ==="

    if ! kueue_capacity_buffer_available; then
        log_error "Kueue v0.21+ with enableAlphaAPIs=true and the CapacityBufferACC feature gate is required"
        return 2
    fi

    log_info "Kueue waitForPodsReady settings in kueue-manager-config:"
    kubectl -n kueue-system get cm kueue-manager-config -o jsonpath='{.data.controller_manager_config\.yaml}' 2>/dev/null | grep -A8 waitForPodsReady \
        || log_info "waitForPodsReady isn't set in kueue-manager-config, so Kueue's default applies"

    cleanup_scenario5_baseline

    log_info "Deploying the GPU EC2NodeClass, the capped NodePool (1 GPU), and the queue without an admission check..."
    sed "s/<<CLUSTER_NAME>>/$CLUSTER_NAME/g; s/<<KARPENTER_NODE_IAM_ROLE_NAME>>/$KARPENTER_NODE_IAM_ROLE_NAME/g" gpu-nodepool.yaml > /tmp/capacity-buffer-gpu-nodepool-test.yaml
    kubectl apply -f /tmp/capacity-buffer-gpu-nodepool-test.yaml
    kubectl apply -f kueue-partial-capacity.yaml
    kubectl apply -f kueue-no-check.yaml

    local elapsed=0 active="" np_ready=""
    while [ $elapsed -lt 120 ]; do
        active=$(kubectl get clusterqueue gpu-baseline-cluster-queue -o jsonpath='{.status.conditions[?(@.type=="Active")].status}' 2>/dev/null || echo "")
        np_ready=$(kubectl get nodepool gpu-capacity-buffer-capped -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
        [ "$active" == "True" ] && [ "$np_ready" == "True" ] && break
        sleep 5
        elapsed=$((elapsed + 5))
    done
    if [ "$active" != "True" ] || [ "$np_ready" != "True" ]; then
        log_error "❌ FAILED: ClusterQueue gpu-baseline-cluster-queue (Active='$active') or NodePool gpu-capacity-buffer-capped (Ready='$np_ready') isn't ready"
        cleanup_scenario5_baseline
        return 1
    fi

    local started_at started_epoch
    started_at=$(now_utc)
    started_epoch=$(date -u +%s)
    log_info "Submitting the 2-worker GPU Job to gpu-baseline-queue at $started_at..."
    kubectl apply -f kueue-job-baseline.yaml

    local wl=""
    elapsed=0
    while [ $elapsed -lt 30 ]; do
        wl=$(workload_for_job "$BASELINE_JOB")
        [ -n "$wl" ] && break
        sleep 2
        elapsed=$((elapsed + 2))
    done
    if [ -z "$wl" ]; then
        log_error "❌ FAILED: Kueue did not create a Workload for Job/$BASELINE_JOB"
        cleanup_scenario5_baseline
        return 1
    fi

    # Phase 1: observe until waitForPodsReady evicts the Workload or 35 minutes pass
    log_info "Observing Workload/$wl until Kueue evicts it or ${BASELINE_OBSERVE_SECONDS}s pass (state printed on change)..."
    OBSERVE_LAST=""
    local evicted="" admitted_at="" pods=0 running=0 max_pods=0 max_running=0 nodeclaims=0 max_nodeclaims=0 printed_pending=""
    while [ $(( $(date -u +%s) - started_epoch )) -lt $BASELINE_OBSERVE_SECONDS ]; do
        observe_state "$BASELINE_JOB" "$PARTIAL_SELECTOR"
        if [ -z "$admitted_at" ] && [ "$(wl_condition "$wl" Admitted status)" == "True" ]; then
            admitted_at=$(wl_condition "$wl" Admitted lastTransitionTime)
        fi
        pods=$(job_pod_count "$BASELINE_JOB")
        running=$(job_pod_count "$BASELINE_JOB" Running)
        nodeclaims=$(kubectl get nodeclaims -l "$PARTIAL_SELECTOR" --no-headers 2>/dev/null | wc -l | tr -d ' ')
        if [ "$pods" -gt "$max_pods" ]; then max_pods=$pods; fi
        if [ "$running" -gt "$max_running" ]; then max_running=$running; fi
        if [ "$nodeclaims" -gt "$max_nodeclaims" ]; then max_nodeclaims=$nodeclaims; fi
        # Once one worker runs, print why the other is Pending
        if [ -z "$printed_pending" ] && [ "$running" -ge 1 ] && [ "$pods" -gt "$running" ]; then
            printed_pending=yes
            log_info "One worker runs and the other is Pending. Pods, quota, and the Pending pod's scheduling condition:"
            kubectl get pods -l job-name="$BASELINE_JOB" -o wide 2>/dev/null || true
            kubectl get pods -l job-name="$BASELINE_JOB" --field-selector=status.phase=Pending -o jsonpath='{range .items[*]}{.metadata.name}: {.status.conditions[?(@.type=="PodScheduled")].reason}: {.status.conditions[?(@.type=="PodScheduled")].message}{"\n"}{end}' 2>/dev/null || true
            kubectl get clusterqueue gpu-baseline-cluster-queue -o jsonpath='{range .status.flavorsUsage[*].resources[*]}{.name}={.total} {end}{"\n"}' 2>/dev/null || true
        fi
        evicted=$(wl_condition "$wl" Evicted status)
        [ "$evicted" == "True" ] && break
        sleep 10
    done

    if [ -z "$admitted_at" ]; then
        log_error "❌ FAILED: Kueue never admitted Job/$BASELINE_JOB on the queue without an admission check"
        print_object_timeline "$BASELINE_JOB" "$PARTIAL_SELECTOR"
        cleanup_scenario5_baseline
        return 1
    fi
    log_test "✅ PASSED: Kueue admitted the Job without an admission check at $admitted_at (submitted $started_at)"
    log_info "Observed before eviction: up to $max_pods pod(s), up to $max_running Running, up to $max_nodeclaims capped NodeClaim(s)"
    print_object_timeline "$BASELINE_JOB" "$PARTIAL_SELECTOR"

    # Phase 2: after eviction, watch the requeue and readmission
    if [ "$evicted" == "True" ]; then
        local evicted_at
        evicted_at=$(wl_condition "$wl" Evicted lastTransitionTime)
        log_test "✅ OBSERVED: Kueue evicted the Workload at $evicted_at, reason '$(wl_condition "$wl" Evicted reason)': $(wl_condition "$wl" Evicted message)"
        log_info "Observing for ${BASELINE_AFTER_EVICTION_SECONDS}s after the eviction..."
        elapsed=0
        while [ $elapsed -lt $BASELINE_AFTER_EVICTION_SECONDS ]; do
            observe_state "$BASELINE_JOB" "$PARTIAL_SELECTOR"
            sleep 5
            elapsed=$((elapsed + 5))
        done
        kubectl get workload "$wl" -o jsonpath='requeueState={.status.requeueState}{"\n"}' 2>/dev/null || true
        print_object_timeline "$BASELINE_JOB" "$PARTIAL_SELECTOR"
    else
        log_warn "OBSERVED: Kueue did not evict the Workload within ${BASELINE_OBSERVE_SECONDS}s of submission"
    fi

    print_nodeclaim_timeline "$PARTIAL_SELECTOR"
    print_matching_events "$wl|$BASELINE_JOB|gpu-capacity-buffer-capped"
    print_karpenter_logs "$started_at" "$BASELINE_JOB|gpu-capacity-buffer-capped"

    cleanup_scenario5_baseline
    if [ -n "$(kubectl get nodeclaims -l "$PARTIAL_SELECTOR" --no-headers 2>/dev/null)" ]; then
        log_error "❌ FAILED: capped GPU NodeClaims remain after cleanup"
        return 1
    fi
    log_test "✅ PASSED: cleanup removed the capped GPU NodeClaim"
    return 0
}

# ============================================================================
# SCENARIO 5 (reserved capacity, CPU): Kueue and a dynamic NodePool that can
# only launch into one On-Demand Capacity Reservation (ODCR)
#
# These scenarios run against an ODCR that already exists:
#   ./test.sh reserved-odcr-create
#       Buys a targeted ODCR for 2 x c7i.xlarge (Linux/UNIX) in an AZ of the
#       cluster's subnets, ending 8 hours after creation, tagged
#       karpenter-blueprints/test=capacity-buffers-reserved. Prints its ID.
#       It refuses to buy a second one while a tagged ODCR is still active.
#   export CAPACITY_RESERVATION_ID=cr-...
#   ./test.sh scenario5-reserved            (2-worker gang that fits the ODCR)
#   ./test.sh scenario5-reserved-overflow   (3-worker gang, one node too many)
#   ./test.sh reserved-odcr-cancel
#       Deletes the reserved NodePool and EC2NodeClass, waits for their
#       NodeClaims to go, cancels the ODCR, and waits until it is cancelled
#       and no instance of the NodePool is left.
#
# The scenarios never buy or cancel the ODCR, so you can rerun them against the
# same reservation. Their cleanup leaves the ODCR active, and only
# reserved-odcr-cancel cancels it. Every command refuses an ODCR without the
# test's tag, so they can't use or cancel any other reservation.
# ============================================================================
RESERVED_SELECTOR="intent=capacity-buffer-reserved"
RESERVED_NAME="capacity-buffer-reserved"     # NodePool and EC2NodeClass
RESERVED_RENDERED=/tmp/capacity-buffer-reserved-nodepool-test.yaml
RESERVED_TAG_KEY="karpenter-blueprints/test"
RESERVED_TAG_VALUE="capacity-buffers-reserved"
RESERVED_INSTANCE_TYPE="c7i.xlarge"
RESERVED_INSTANCE_COUNT=2
RESERVED_END_HOURS=8
RESERVED_TIMEOUT_SECONDS=180                  # timeoutSeconds in kueue-reserved-setup.yaml
RESERVED_BACKOFF_SECONDS=240                  # backoffBaseSeconds in kueue-reserved-setup.yaml
RESERVED_OBSERVE_AFTER_REQUEUE=120
RESERVED_CONSOLIDATION_WATCH=360              # after the overflow Job is deleted
RESERVED_JOB="reserved-training"
RESERVED_OVERFLOW_JOB="reserved-training-overflow"
TIMEOUT_CPU_NODE_GONE=600

aws_region() {
    echo "${AWS_REGION:-${AWS_DEFAULT_REGION:-$(aws configure get region 2>/dev/null || true)}}"
}

# Prints one field of a capacity reservation, or nothing
odcr_field() {
    aws ec2 describe-capacity-reservations --region "$(aws_region)" --capacity-reservation-ids "$1" \
        --query "CapacityReservations[0].$2" --output text 2>/dev/null || true
}

# Fails unless the ID looks like a capacity reservation ID and the
# reservation carries the test's tag
check_reservation_is_ours() {
    local id=$1 tag
    if [ -z "$id" ]; then
        log_error "Set CAPACITY_RESERVATION_ID to the ODCR that './test.sh reserved-odcr-create' printed"
        return 1
    fi
    if ! [[ "$id" =~ ^cr-[0-9a-f]{8,17}$ ]]; then
        log_error "CAPACITY_RESERVATION_ID='$id' is not a capacity reservation ID"
        return 1
    fi
    if ! command -v aws &> /dev/null; then
        log_error "aws CLI not found"
        return 1
    fi
    tag=$(odcr_field "$id" "Tags[?Key=='$RESERVED_TAG_KEY'].Value | [0]")
    if [ "$tag" != "$RESERVED_TAG_VALUE" ]; then
        log_error "Capacity reservation $id doesn't carry the tag $RESERVED_TAG_KEY=$RESERVED_TAG_VALUE (region $(aws_region)). The test only uses a reservation that reserved-odcr-create made."
        return 1
    fi
    return 0
}

# Fails unless CAPACITY_RESERVATION_ID is an active, targeted ODCR made for this test
validate_reservation() {
    local id="${CAPACITY_RESERVATION_ID:-}" state type criteria
    check_reservation_is_ours "$id" || return 1
    state=$(odcr_field "$id" State)
    type=$(odcr_field "$id" InstanceType)
    criteria=$(odcr_field "$id" InstanceMatchCriteria)
    if [ "$state" != "active" ] || [ "$type" != "$RESERVED_INSTANCE_TYPE" ] || [ "$criteria" != "targeted" ]; then
        log_error "Capacity reservation $id must be an active, targeted $RESERVED_INSTANCE_TYPE reservation (state='$state', type='$type', match='$criteria')"
        return 1
    fi
    log_info "Using capacity reservation $id: $type, $(odcr_field "$id" TotalInstanceCount) instances in $(odcr_field "$id" AvailabilityZone), ends $(odcr_field "$id" EndDate)"
    return 0
}

# Waits until every instance in the reservation is available again, so each
# scenario starts with the whole reservation free
wait_for_reservation_free() {
    local id=$CAPACITY_RESERVATION_ID elapsed=0 total avail=""
    total=$(odcr_field "$id" TotalInstanceCount)
    while [ $elapsed -lt $TIMEOUT_CPU_NODE_GONE ]; do
        avail=$(odcr_field "$id" AvailableInstanceCount)
        if [ -n "$avail" ] && [ "$avail" == "$total" ]; then
            log_info "Capacity reservation $id has $avail of $total instances available"
            return 0
        fi
        sleep 15
        elapsed=$((elapsed + 15))
    done
    log_error "Capacity reservation $id still has $avail of $total instances available after ${TIMEOUT_CPU_NODE_GONE}s"
    return 1
}

remind_reservation() {
    log_warn "Capacity reservation $CAPACITY_RESERVATION_ID is still active and billed until it ends. Cancel it with: CAPACITY_RESERVATION_ID=$CAPACITY_RESERVATION_ID ./test.sh reserved-odcr-cancel"
}

# Buys the ODCR the reserved scenarios use. This is the only command that buys capacity.
reserved_odcr_create() {
    local region existing az="${RESERVATION_AZ:-}" subnet_azs offered candidate end_date tags id="" state="" elapsed=0
    region=$(aws_region)
    if [ -z "$region" ]; then
        log_error "Set AWS_REGION to the cluster's region"
        return 1
    fi
    if ! existing=$(aws ec2 describe-capacity-reservations --region "$region" \
            --filters "Name=tag:$RESERVED_TAG_KEY,Values=$RESERVED_TAG_VALUE" \
            --query "CapacityReservations[?State!='cancelled' && State!='expired' && State!='failed'].[CapacityReservationId,State]" \
            --output text); then
        log_error "Could not list capacity reservations in $region, so the test can't check for an existing one"
        return 1
    fi
    if [ -n "$existing" ]; then
        log_error "A capacity reservation tagged $RESERVED_TAG_KEY=$RESERVED_TAG_VALUE already exists, so no new one was bought:"
        echo "$existing"
        log_info "Reuse it with: export CAPACITY_RESERVATION_ID=<id>"
        return 1
    fi

    if [ -z "$az" ]; then
        subnet_azs=$(aws ec2 describe-subnets --region "$region" --filters "Name=tag:karpenter.sh/discovery,Values=$CLUSTER_NAME" \
            --query 'Subnets[].AvailabilityZone' --output text | tr '\t' '\n' | sort -u)
        offered=$(aws ec2 describe-instance-type-offerings --region "$region" --location-type availability-zone \
            --filters "Name=instance-type,Values=$RESERVED_INSTANCE_TYPE" --query 'InstanceTypeOfferings[].Location' --output text | tr '\t' '\n')
        for candidate in $subnet_azs; do
            if echo "$offered" | grep -qx "$candidate"; then
                az=$candidate
                break
            fi
        done
    fi
    if [ -z "$az" ]; then
        log_error "No AZ of the subnets tagged karpenter.sh/discovery=$CLUSTER_NAME offers $RESERVED_INSTANCE_TYPE. Set RESERVATION_AZ."
        return 1
    fi

    end_date=$(date -u -v+${RESERVED_END_HOURS}H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "+${RESERVED_END_HOURS} hours" +%Y-%m-%dT%H:%M:%SZ)
    tags=$(printf '[{"ResourceType":"capacity-reservation","Tags":[{"Key":"Name","Value":"%s"},{"Key":"%s","Value":"%s"}]}]' \
        "$RESERVED_TAG_VALUE" "$RESERVED_TAG_KEY" "$RESERVED_TAG_VALUE")
    log_info "Buying a targeted ODCR: $RESERVED_INSTANCE_COUNT x $RESERVED_INSTANCE_TYPE, Linux/UNIX, $az, ends $end_date..."
    id=$(aws ec2 create-capacity-reservation --region "$region" \
        --instance-type "$RESERVED_INSTANCE_TYPE" --instance-platform "Linux/UNIX" \
        --availability-zone "$az" --instance-count "$RESERVED_INSTANCE_COUNT" \
        --instance-match-criteria targeted --end-date-type limited --end-date "$end_date" \
        --tag-specifications "$tags" \
        --query 'CapacityReservation.CapacityReservationId' --output text)
    if [ -z "$id" ] || [ "$id" == "None" ]; then
        log_error "create-capacity-reservation returned no ID"
        return 1
    fi
    while [ $elapsed -lt 120 ]; do
        state=$(odcr_field "$id" State)
        [ "$state" == "active" ] && break
        sleep 5
        elapsed=$((elapsed + 5))
    done
    log_info "Capacity reservation $id is '$state'"
    echo "export CAPACITY_RESERVATION_ID=$id"
    [ "$state" == "active" ]
}

# Deletes the reserved NodePool, cancels the ODCR, and confirms its instances are gone
reserved_odcr_cancel() {
    local id="${CAPACITY_RESERVATION_ID:-}" region state="" instances="" elapsed=0 rc=0
    check_reservation_is_ours "$id" || return 1
    region=$(aws_region)

    cleanup_scenario5_reserved

    state=$(odcr_field "$id" State)
    if [ "$state" == "active" ] || [ "$state" == "pending" ] || [ "$state" == "scheduled" ]; then
        log_info "Cancelling capacity reservation $id (state '$state')..."
        aws ec2 cancel-capacity-reservation --region "$region" --capacity-reservation-id "$id" --output text > /dev/null || rc=1
    else
        log_info "Capacity reservation $id is already '$state'"
    fi
    while [ $elapsed -lt 120 ]; do
        state=$(odcr_field "$id" State)
        [ "$state" == "cancelled" ] || [ "$state" == "expired" ] && break
        sleep 5
        elapsed=$((elapsed + 5))
    done
    log_info "Capacity reservation $id state: '$state'"
    if [ "$state" != "cancelled" ] && [ "$state" != "expired" ]; then
        log_error "Capacity reservation $id did not reach 'cancelled'"
        rc=1
    fi

    elapsed=0
    while [ $elapsed -lt $TIMEOUT_CPU_NODE_GONE ]; do
        instances=$(aws ec2 describe-instances --region "$region" \
            --filters "Name=tag:karpenter.sh/nodepool,Values=$RESERVED_NAME" "Name=instance-state-name,Values=pending,running,shutting-down,stopping,stopped" \
            --query 'Reservations[].Instances[].[InstanceId,State.Name]' --output text 2>/dev/null || echo "unknown")
        [ -z "$instances" ] && break
        sleep 15
        elapsed=$((elapsed + 15))
    done
    if [ -n "$instances" ]; then
        log_error "Instances of NodePool $RESERVED_NAME are not terminated yet: $instances"
        rc=1
    else
        log_info "No instance of NodePool $RESERVED_NAME is left (all terminated)"
        aws ec2 describe-instances --region "$region" --filters "Name=tag:karpenter.sh/nodepool,Values=$RESERVED_NAME" \
            --query 'Reservations[].Instances[].[InstanceId,InstanceType,State.Name,CapacityReservationId]' --output text 2>/dev/null || true
    fi
    return $rc
}

# Deletes the reserved Jobs, Kueue objects, NodePool, and EC2NodeClass. Leaves the ODCR.
cleanup_scenario5_reserved() {
    log_info "Cleaning up Scenario 5 (reserved capacity). The ODCR is left as is..."
    kubectl delete -f kueue-job-reserved.yaml --ignore-not-found=true 2>/dev/null || true
    kubectl delete -f kueue-job-reserved-overflow.yaml --ignore-not-found=true 2>/dev/null || true
    kubectl delete -f kueue-reserved-setup.yaml --ignore-not-found=true --timeout=180s 2>/dev/null || true
    kubectl delete nodepool "$RESERVED_NAME" --ignore-not-found=true --wait=false 2>/dev/null || true
    kubectl delete ec2nodeclass "$RESERVED_NAME" --ignore-not-found=true --wait=false 2>/dev/null || true
    wait_until_gone "Reserved NodeClaims" "$TIMEOUT_CPU_NODE_GONE" nodeclaims -l "$RESERVED_SELECTOR" || true
    wait_until_gone "EC2NodeClass/$RESERVED_NAME" "$TIMEOUT_CPU_NODE_GONE" ec2nodeclass "$RESERVED_NAME" || true
}

# Applies the reserved NodePool/EC2NodeClass and the Kueue objects, and waits
# until the EC2NodeClass selects exactly the test's reservation
deploy_reserved() {
    log_info "Deploying NodePool/EC2NodeClass $RESERVED_NAME (reserved only, selects $CAPACITY_RESERVATION_ID) and the Kueue objects..."
    sed "s/<<CAPACITY_RESERVATION_ID>>/$CAPACITY_RESERVATION_ID/g; s/<<CLUSTER_NAME>>/$CLUSTER_NAME/g; s/<<KARPENTER_NODE_IAM_ROLE_NAME>>/$KARPENTER_NODE_IAM_ROLE_NAME/g" reserved-nodepool.yaml > "$RESERVED_RENDERED"
    kubectl apply -f "$RESERVED_RENDERED"
    kubectl apply -f kueue-reserved-setup.yaml

    local elapsed=0 nc_ready="" reservations="" np_ready="" active=""
    while [ $elapsed -lt 120 ]; do
        nc_ready=$(kubectl get ec2nodeclass "$RESERVED_NAME" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
        reservations=$(kubectl get ec2nodeclass "$RESERVED_NAME" -o jsonpath='{.status.capacityReservations[*].id}' 2>/dev/null || echo "")
        np_ready=$(kubectl get nodepool "$RESERVED_NAME" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
        active=$(kubectl get clusterqueue reserved-cluster-queue -o jsonpath='{.status.conditions[?(@.type=="Active")].status}' 2>/dev/null || echo "")
        [ "$nc_ready" == "True" ] && [ "$reservations" == "$CAPACITY_RESERVATION_ID" ] && [ "$np_ready" == "True" ] && [ "$active" == "True" ] && break
        sleep 5
        elapsed=$((elapsed + 5))
    done
    if [ "$nc_ready" != "True" ] || [ "$reservations" != "$CAPACITY_RESERVATION_ID" ] || [ "$np_ready" != "True" ] || [ "$active" != "True" ]; then
        log_error "❌ FAILED: setup not ready (EC2NodeClass Ready='$nc_ready' reservations='$reservations', NodePool Ready='$np_ready', ClusterQueue Active='$active')"
        kubectl get ec2nodeclass "$RESERVED_NAME" -o jsonpath='{.status}{"\n"}' 2>/dev/null || true
        return 1
    fi
    kubectl get ec2nodeclass "$RESERVED_NAME" -o jsonpath='{.status.capacityReservations}{"\n"}' 2>/dev/null || true
    log_test "✅ PASSED: EC2NodeClass/$RESERVED_NAME selects only $CAPACITY_RESERVATION_ID, and the NodePool and ClusterQueue are ready"
    return 0
}

# Fails unless every reserved NodeClaim launched into the test's reservation
check_nodeclaims_in_reservation() {
    local placement bad=0 p
    placement=$(kubectl get nodeclaims -l "$RESERVED_SELECTOR" -o jsonpath='{range .items[*]}{.metadata.labels.karpenter\.sh/capacity-type}/{.metadata.labels.karpenter\.k8s\.aws/capacity-reservation-id} {end}' 2>/dev/null || echo "")
    for p in $placement; do
        if [ "$p" != "reserved/$CAPACITY_RESERVATION_ID" ]; then bad=1; fi
    done
    log_info "NodeClaim capacity-type/reservation: $placement"
    return $bad
}

# Prints how long before or after admission each reserved node became Ready
print_admission_gap() {
    local wl=$1 quota_at admitted_at t e last_launched="" last_ready="" a q
    quota_at=$(wl_condition "$wl" QuotaReserved lastTransitionTime)
    admitted_at=$(wl_condition "$wl" Admitted lastTransitionTime)
    for t in $(kubectl get nodeclaims -l "$RESERVED_SELECTOR" -o jsonpath='{.items[*].status.conditions[?(@.type=="Launched")].lastTransitionTime}' 2>/dev/null || true); do
        if [ -z "$last_launched" ] || [ "$(to_epoch "$t")" -gt "$(to_epoch "$last_launched")" ]; then last_launched=$t; fi
    done
    for t in $(kubectl get nodeclaims -l "$RESERVED_SELECTOR" -o jsonpath='{.items[*].status.conditions[?(@.type=="Initialized")].lastTransitionTime}' 2>/dev/null || true); do
        if [ -z "$last_ready" ] || [ "$(to_epoch "$t")" -gt "$(to_epoch "$last_ready")" ]; then last_ready=$t; fi
    done
    q=$(to_epoch "$quota_at")
    a=$(to_epoch "$admitted_at")
    if [ -z "$q" ] || [ -z "$a" ] || [ -z "$last_ready" ]; then
        log_warn "Could not compute the admission gap (quota='$quota_at', admitted='$admitted_at', last Initialized='$last_ready')"
        return 0
    fi
    e=$(to_epoch "$last_ready")
    log_info "Quota reserved $quota_at, admitted $admitted_at ($((a - q))s later)"
    if [ -n "$last_launched" ]; then
        log_info "Last NodeClaim Launched $last_launched ($(( $(to_epoch "$last_launched") - q ))s after quota, $(( $(to_epoch "$last_launched") - a ))s relative to admission)"
    fi
    log_info "Last NodeClaim Initialized $last_ready ($((e - q))s after quota)"
    if [ "$e" -ge "$a" ]; then
        log_test "OBSERVED: Kueue admitted the Job $((e - a))s before the last reserved node was Ready (NodeClaim Initialized)"
    else
        log_test "OBSERVED: Kueue admitted the Job $((a - e))s after the last reserved node was Ready (NodeClaim Initialized)"
    fi
    return 0
}

# Prints when Karpenter's event says a Workload's buffer reached
# FitsExistingCapacity, or nothing
buffer_fits_event_time() {
    kubectl get events --field-selector involvedObject.kind=CapacityBuffer,reason=Provisioning \
        -o jsonpath='{range .items[*]}{.involvedObject.name} {.metadata.creationTimestamp} {.message}{"\n"}{end}' 2>/dev/null \
        | grep "^$1-" | grep FitsExistingCapacity | head -1 | awk '{print $2}' || true
}

# Shared start of both reserved scenarios
prepare_reserved() {
    if ! kueue_capacity_buffer_available; then
        log_error "Kueue v0.21+ with enableAlphaAPIs=true and the CapacityBufferACC feature gate is required"
        return 2
    fi
    validate_reservation || return 1
    cleanup_scenario5_reserved
    wait_for_reservation_free || return 1
    deploy_reserved || { cleanup_scenario5_reserved; return 1; }
    return 0
}

test_scenario5_reserved() {
    log_test "=== SCENARIO 5 (reserved capacity): a 2-worker gang that fits a 2-instance ODCR ==="

    local rc=0
    prepare_reserved || rc=$?
    if [ $rc -ne 0 ]; then
        return $rc
    fi

    local started_at
    started_at=$(now_utc)
    log_info "Submitting the 2-worker Job to reserved-queue at $started_at..."
    kubectl apply -f kueue-job-reserved.yaml

    local wl="" elapsed=0
    while [ $elapsed -lt 30 ]; do
        wl=$(workload_for_job "$RESERVED_JOB")
        [ -n "$wl" ] && break
        sleep 1
        elapsed=$((elapsed + 1))
    done
    if [ -z "$wl" ]; then
        log_error "❌ FAILED: Kueue did not create a Workload for Job/$RESERVED_JOB"
        cleanup_scenario5_reserved; remind_reservation
        return 1
    fi

    # Observe until both workers run. Record when the buffer reports FitsExistingCapacity,
    # because Kueue deletes the buffer right after admission.
    log_info "Observing Workload/$wl until both workers run (state printed on change)..."
    OBSERVE_LAST=""
    local state="" running=0 prov="" fits_at="" pods_before_admission=0 admitted="" pods=0
    elapsed=0
    local deadline=$(( $(date -u +%s) + RESERVED_TIMEOUT_SECONDS + 180 ))
    while [ "$(date -u +%s)" -lt $deadline ]; do
        observe_state "$RESERVED_JOB" "$RESERVED_SELECTOR"
        prov=$(wl_buffer_provisioning "$wl")
        if [ -z "$fits_at" ] && [ "${prov%% *}" == "FitsExistingCapacity" ]; then
            fits_at=${prov#* }
            log_info "Buffer reports FitsExistingCapacity (condition lastTransitionTime $fits_at)"
        fi
        # Count pods before reading Admitted, so a pod created right after
        # admission is never counted as a pod before admission
        pods=$(job_pod_count "$RESERVED_JOB")
        admitted=$(wl_condition "$wl" Admitted status)
        if [ "$admitted" != "True" ] && [ "$pods" -gt "$pods_before_admission" ]; then pods_before_admission=$pods; fi
        state=$(kubectl get workload "$wl" -o jsonpath='{.status.admissionChecks[0].state}' 2>/dev/null || echo "")
        if [ "$state" == "Retry" ] || [ "$state" == "Rejected" ]; then
            log_error "❌ FAILED: the admission check went '$state' for a gang that fits the reservation"
            print_object_timeline "$RESERVED_JOB" "$RESERVED_SELECTOR"
            print_karpenter_logs "$started_at" "$RESERVED_NAME|$RESERVED_JOB|$wl|$CAPACITY_RESERVATION_ID"
            cleanup_scenario5_reserved; remind_reservation
            return 1
        fi
        running=$(job_pod_count "$RESERVED_JOB" Running)
        [ "$running" -ge 2 ] && break
        sleep 1
    done
    observe_state "$RESERVED_JOB" "$RESERVED_SELECTOR"

    if [ "$admitted" != "True" ] || [ "$running" -lt 2 ]; then
        log_error "❌ FAILED: expected an admitted Workload and 2 Running workers (Admitted='$admitted', running=$running)"
        print_object_timeline "$RESERVED_JOB" "$RESERVED_SELECTOR"
        print_karpenter_logs "$started_at" "$RESERVED_NAME|$RESERVED_JOB|$wl|$CAPACITY_RESERVATION_ID"
        cleanup_scenario5_reserved; remind_reservation
        return 1
    fi
    if [ "$pods_before_admission" -ne 0 ]; then
        log_error "❌ FAILED: the Job had $pods_before_admission pod(s) before Kueue admitted it"
        cleanup_scenario5_reserved; remind_reservation
        return 1
    fi
    log_test "✅ PASSED: Kueue admitted the Job and both workers run. No pod existed before admission."
    if [ -z "$fits_at" ]; then
        # Kueue deletes the buffer right after admission, so the poll can miss
        # the condition. Karpenter records the transition as an event.
        fits_at=$(buffer_fits_event_time "$wl")
        if [ -n "$fits_at" ]; then
            log_info "The poll missed the buffer at FitsExistingCapacity; the CapacityBuffer Provisioning event shows it at $fits_at"
        else
            log_warn "Neither the poll nor the events show the buffer at FitsExistingCapacity; the AdmissionCheck line in the timeline shows when the check went Ready"
        fi
    fi

    local fits_line=""
    if [ -n "$fits_at" ]; then fits_line="$fits_at CapacityBuffer Provisioning=True (FitsExistingCapacity)"; fi
    print_object_timeline "$RESERVED_JOB" "$RESERVED_SELECTOR" "$fits_line"
    print_admission_gap "$wl"
    kubectl get pods -l job-name="$RESERVED_JOB" -o wide 2>/dev/null || true

    local nodeclaim_count
    nodeclaim_count=$(kubectl get nodeclaims -l "$RESERVED_SELECTOR" --no-headers 2>/dev/null | wc -l | tr -d ' ')
    if [ "$nodeclaim_count" -ne 2 ] || ! check_nodeclaims_in_reservation; then
        log_error "❌ FAILED: expected 2 NodeClaims in reservation $CAPACITY_RESERVATION_ID (found $nodeclaim_count)"
        print_nodeclaim_timeline "$RESERVED_SELECTOR"
        cleanup_scenario5_reserved; remind_reservation
        return 1
    fi
    log_test "✅ PASSED: Karpenter launched both nodes into reservation $CAPACITY_RESERVATION_ID"

    log_info "Waiting for the Job to complete..."
    local succeeded=""
    elapsed=0
    while [ $elapsed -lt 180 ]; do
        succeeded=$(kubectl get job "$RESERVED_JOB" -o jsonpath='{.status.succeeded}' 2>/dev/null || echo "")
        [ "$succeeded" == "2" ] && break
        sleep 5
        elapsed=$((elapsed + 5))
    done
    if [ "$succeeded" != "2" ]; then
        log_error "❌ FAILED: Job/$RESERVED_JOB did not complete (succeeded='$succeeded')"
        cleanup_scenario5_reserved; remind_reservation
        return 1
    fi
    log_test "✅ PASSED: both workers completed on the reserved nodes"

    print_matching_events "$wl|$RESERVED_JOB|$RESERVED_NAME"
    print_karpenter_logs "$started_at" "$RESERVED_NAME|$RESERVED_JOB|$wl|$CAPACITY_RESERVATION_ID"

    cleanup_scenario5_reserved
    remind_reservation
    if [ -n "$(kubectl get nodeclaims -l "$RESERVED_SELECTOR" --no-headers 2>/dev/null)" ]; then
        log_error "❌ FAILED: reserved NodeClaims remain after cleanup"
        return 1
    fi
    log_test "✅ PASSED: cleanup removed the reserved NodeClaims"
    return 0
}

# What the overflow test has seen so far
OVERFLOW_SEEN=""            # NodeClaim names
OVERFLOW_GONE=""            # NodeClaims that have disappeared
OVERFLOW_DELETING=""        # NodeClaims seen with a deletionTimestamp
OVERFLOW_BUFFERS=""         # Kueue buffer names
OVERFLOW_BUFFERS_NOW=""     # Kueue buffers that exist at the last poll
OVERFLOW_REASONS=""         # buffer Provisioning reasons, in order of change
OVERFLOW_MAX_NODECLAIMS=0
OVERFLOW_PODS_EVER=0
OVERFLOW_ADMITTED_EVER=""

# Records NodeClaims, buffers, reasons, pods, and admission for the overflow test
track_overflow() {
    local wl=$1 names n count=0 entry deleting pods reason last buffer
    names=$(kubectl get nodeclaims -l "$RESERVED_SELECTOR" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || echo "")
    for n in $names; do
        count=$((count + 1))
        case " $OVERFLOW_SEEN " in
            *" $n "*) ;;
            *) OVERFLOW_SEEN="$OVERFLOW_SEEN $n"; log_info "[$(now_utc)] NodeClaim $n created" ;;
        esac
    done
    if [ $count -gt $OVERFLOW_MAX_NODECLAIMS ]; then OVERFLOW_MAX_NODECLAIMS=$count; fi
    for n in $OVERFLOW_SEEN; do
        case " $names " in
            *" $n "*) ;;
            *)
                case " $OVERFLOW_GONE " in
                    *" $n "*) ;;
                    *) OVERFLOW_GONE="$OVERFLOW_GONE $n"; log_info "[$(now_utc)] NodeClaim $n is gone" ;;
                esac
                ;;
        esac
    done
    deleting=$(kubectl get nodeclaims -l "$RESERVED_SELECTOR" -o jsonpath='{range .items[?(@.metadata.deletionTimestamp)]}{.metadata.name}={.metadata.deletionTimestamp} {end}' 2>/dev/null || echo "")
    for entry in $deleting; do
        n=${entry%%=*}
        case " $OVERFLOW_DELETING " in
            *" $n "*) ;;
            *) OVERFLOW_DELETING="$OVERFLOW_DELETING $n"; log_info "NodeClaim $n deletionTimestamp ${entry#*=}" ;;
        esac
    done
    # Kueue reuses the buffer name on each attempt, so log every appearance
    # and disappearance, not only new names
    local buffers_now
    buffers_now=$(kubectl get capacitybuffers -l kueue.x-k8s.io/managed=true -o jsonpath='{range .items[?(@.metadata.ownerReferences[0].name=="'"$wl"'")]}{.metadata.name} {end}' 2>/dev/null || true)
    for buffer in $buffers_now; do
        case " $OVERFLOW_BUFFERS " in
            *" $buffer "*) ;;
            *) OVERFLOW_BUFFERS="$OVERFLOW_BUFFERS $buffer" ;;
        esac
        case " $OVERFLOW_BUFFERS_NOW " in
            *" $buffer "*) ;;
            *) log_info "[$(now_utc)] CapacityBuffer/$buffer exists (Kueue created it)" ;;
        esac
    done
    for buffer in $OVERFLOW_BUFFERS_NOW; do
        case " $buffers_now " in
            *" $buffer "*) ;;
            *) log_info "[$(now_utc)] CapacityBuffer/$buffer is gone (Kueue deleted it)" ;;
        esac
    done
    OVERFLOW_BUFFERS_NOW=$buffers_now
    reason=$(wl_buffer_provisioning "$wl")
    reason=${reason%% *}
    last=${OVERFLOW_REASONS##* }
    if [ -n "$reason" ] && [ "$reason" != "$last" ]; then OVERFLOW_REASONS="$OVERFLOW_REASONS $reason"; fi
    pods=$(job_pod_count "$RESERVED_OVERFLOW_JOB")
    if [ "$pods" -gt "$OVERFLOW_PODS_EVER" ]; then OVERFLOW_PODS_EVER=$pods; fi
    if [ "$(wl_condition "$wl" Admitted status)" == "True" ]; then OVERFLOW_ADMITTED_EVER=True; fi
    return 0
}

# Observes and tracks the overflow test for a number of seconds, or until
# the Workload condition given as "Type=Status" holds
observe_overflow() {
    local wl=$1 seconds=$2 until_cond=${3:-} deadline
    deadline=$(( $(date -u +%s) + seconds ))
    while [ "$(date -u +%s)" -lt $deadline ]; do
        observe_state "$RESERVED_OVERFLOW_JOB" "$RESERVED_SELECTOR"
        track_overflow "$wl"
        if [ -n "$until_cond" ] && [ "$(wl_condition "$wl" "${until_cond%%=*}" status)" == "${until_cond#*=}" ]; then
            return 0
        fi
        sleep 2
    done
    [ -z "$until_cond" ]
}

overflow_report() {
    local wl=$1
    log_info "NodeClaims seen:${OVERFLOW_SEEN:- none} (at most $OVERFLOW_MAX_NODECLAIMS at once); gone:${OVERFLOW_GONE:- none}"
    log_info "Kueue buffers seen:${OVERFLOW_BUFFERS:- none}"
    log_info "Buffer Provisioning reasons, in order:${OVERFLOW_REASONS:- none}"
    log_info "Job pods ever: $OVERFLOW_PODS_EVER; ever admitted: ${OVERFLOW_ADMITTED_EVER:-no}"
}

test_scenario5_reserved_overflow() {
    log_test "=== SCENARIO 5 (reserved capacity, overflow): a 3-worker gang on a 2-instance ODCR ==="

    local rc=0
    prepare_reserved || rc=$?
    if [ $rc -ne 0 ]; then
        return $rc
    fi

    OVERFLOW_SEEN=""; OVERFLOW_GONE=""; OVERFLOW_DELETING=""; OVERFLOW_BUFFERS=""; OVERFLOW_BUFFERS_NOW=""; OVERFLOW_REASONS=""
    OVERFLOW_MAX_NODECLAIMS=0; OVERFLOW_PODS_EVER=0; OVERFLOW_ADMITTED_EVER=""

    local started_at
    started_at=$(now_utc)
    log_info "Submitting the 3-worker Job to reserved-queue at $started_at (quota covers all 3 workers)..."
    kubectl apply -f kueue-job-reserved-overflow.yaml

    local wl="" elapsed=0
    while [ $elapsed -lt 30 ]; do
        wl=$(workload_for_job "$RESERVED_OVERFLOW_JOB")
        [ -n "$wl" ] && break
        sleep 1
        elapsed=$((elapsed + 1))
    done
    if [ -z "$wl" ]; then
        log_error "❌ FAILED: Kueue did not create a Workload for Job/$RESERVED_OVERFLOW_JOB"
        cleanup_scenario5_reserved; remind_reservation
        return 1
    fi
    local log_pattern="$RESERVED_NAME|$RESERVED_OVERFLOW_JOB|$wl|$CAPACITY_RESERVATION_ID"

    # Phase 1: first attempt, until timeoutSeconds makes Kueue evict the Workload
    log_info "Observing the first attempt until Kueue evicts Workload/$wl (timeoutSeconds=${RESERVED_TIMEOUT_SECONDS})..."
    OBSERVE_LAST=""
    if ! observe_overflow "$wl" $((RESERVED_TIMEOUT_SECONDS + 120)) "Evicted=True"; then
        log_error "❌ FAILED: Kueue did not evict the Workload within $((RESERVED_TIMEOUT_SECONDS + 120))s"
        overflow_report "$wl"
        print_object_timeline "$RESERVED_OVERFLOW_JOB" "$RESERVED_SELECTOR"
        print_karpenter_logs "$started_at" "$log_pattern${OVERFLOW_BUFFERS:+|$(echo $OVERFLOW_BUFFERS | tr ' ' '|')}"
        cleanup_scenario5_reserved; remind_reservation
        return 1
    fi
    local quota_at evicted_at
    quota_at=$(kubectl get events --field-selector involvedObject.name="$wl",reason=QuotaReserved --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[0].metadata.creationTimestamp}' 2>/dev/null || echo "")
    evicted_at=$(wl_condition "$wl" Evicted lastTransitionTime)
    log_test "OBSERVED: Kueue evicted the Workload at $evicted_at, reason '$(wl_condition "$wl" Evicted reason)': $(wl_condition "$wl" Evicted message)"
    overflow_report "$wl"
    print_object_timeline "$RESERVED_OVERFLOW_JOB" "$RESERVED_SELECTOR"
    print_nodeclaim_timeline "$RESERVED_SELECTOR"

    # Phase 2: between attempts. Kueue released the quota and deleted the buffer;
    # watch the reserved nodes until Kueue reserves quota again.
    log_info "Observing the backoff (backoffBaseSeconds=${RESERVED_BACKOFF_SECONDS}) and the reserved nodes until Kueue reserves quota again..."
    local requeued=yes
    observe_overflow "$wl" $((RESERVED_BACKOFF_SECONDS * 2 + 120)) "QuotaReserved=True" || requeued=""
    local requeued_at=""
    if [ -n "$requeued" ]; then
        requeued_at=$(wl_condition "$wl" QuotaReserved lastTransitionTime)
        log_test "OBSERVED: Kueue reserved quota again at $requeued_at"
    else
        log_warn "OBSERVED: Kueue did not reserve quota again within $((RESERVED_BACKOFF_SECONDS * 2 + 120))s"
    fi

    # Phase 3: second attempt. Does Karpenter launch reserved nodes again for the new buffer?
    log_info "Observing the second attempt for ${RESERVED_OBSERVE_AFTER_REQUEUE}s..."
    observe_overflow "$wl" $RESERVED_OBSERVE_AFTER_REQUEUE || true
    overflow_report "$wl"
    print_object_timeline "$RESERVED_OVERFLOW_JOB" "$RESERVED_SELECTOR"
    print_nodeclaim_timeline "$RESERVED_SELECTOR"
    check_nodeclaims_in_reservation || log_warn "OBSERVED: a NodeClaim is not in reservation $CAPACITY_RESERVATION_ID"

    # Phase 4: give up on the gang. Deleting the Job makes Kueue delete the
    # Workload and its buffer, which leaves the reserved nodes empty. Watch
    # whether Karpenter consolidates them (consolidateAfter is 1m).
    local deleted_at deleted_epoch consolidated_at=""
    deleted_at=$(now_utc)
    deleted_epoch=$(date -u +%s)
    log_info "Deleting Job/$RESERVED_OVERFLOW_JOB at $deleted_at and observing the reserved nodes for up to ${RESERVED_CONSOLIDATION_WATCH}s..."
    kubectl delete -f kueue-job-reserved-overflow.yaml --ignore-not-found=true --wait=false
    while [ $(( $(date -u +%s) - deleted_epoch )) -lt $RESERVED_CONSOLIDATION_WATCH ]; do
        observe_state "$RESERVED_OVERFLOW_JOB" "$RESERVED_SELECTOR"
        track_overflow "$wl"
        if [ -z "$(kubectl get nodeclaims -l "$RESERVED_SELECTOR" --no-headers 2>/dev/null)" ]; then
            consolidated_at=$(now_utc)
            break
        fi
        sleep 5
    done
    if [ -n "$consolidated_at" ]; then
        log_test "OBSERVED: Karpenter removed every reserved NodeClaim by $consolidated_at, $(( $(date -u +%s) - deleted_epoch ))s after the Job was deleted"
    elif [ -n "$OVERFLOW_DELETING" ]; then
        log_test "OBSERVED: Karpenter started deleting reserved NodeClaim(s)$OVERFLOW_DELETING within ${RESERVED_CONSOLIDATION_WATCH}s of the Job deletion"
    else
        log_warn "OBSERVED: Karpenter did not consolidate the empty reserved nodes within ${RESERVED_CONSOLIDATION_WATCH}s of the Job deletion"
    fi
    print_nodeclaim_timeline "$RESERVED_SELECTOR"

    log_info "Timing: first quota reservation ${quota_at:-unknown}, eviction $evicted_at, second quota reservation ${requeued_at:-none}, Job deleted $deleted_at, NodeClaims gone ${consolidated_at:-no}"
    print_matching_events "$wl|$RESERVED_OVERFLOW_JOB|$RESERVED_NAME|capacitybuffer|CapacityBuffer"
    print_karpenter_logs "$started_at" "$log_pattern${OVERFLOW_BUFFERS:+|$(echo $OVERFLOW_BUFFERS | tr ' ' '|')}"

    # Compare with the expectations from the Karpenter source
    local result=0
    if [ -n "$OVERFLOW_ADMITTED_EVER" ] || [ "$OVERFLOW_PODS_EVER" -ne 0 ]; then
        log_error "❌ FAILED: Kueue admitted the 3-worker Job or created its pods (admitted='${OVERFLOW_ADMITTED_EVER:-no}', pods=$OVERFLOW_PODS_EVER)"
        result=1
    else
        log_test "✅ PASSED: Kueue never admitted the 3-worker Job and never created its pods"
    fi
    if ! kubectl get events --field-selector involvedObject.name="$wl",reason=UpdatedAdmissionCheck -o jsonpath='{range .items[*]}{.message}{"\n"}{end}' 2>/dev/null | grep -q "updated state to Retry"; then
        log_error "❌ FAILED: no event shows the admission check reaching Retry"
        result=1
    fi
    case " $OVERFLOW_REASONS " in
        *" RequiresNewCapacity "*) log_test "OBSERVED: the buffer reported RequiresNewCapacity, as the Karpenter source predicts" ;;
        *) log_warn "OBSERVED: the buffer never reported RequiresNewCapacity (reasons:${OVERFLOW_REASONS:- none}), unlike the Karpenter source predicts" ;;
    esac
    if [ "$OVERFLOW_MAX_NODECLAIMS" -gt "$RESERVED_INSTANCE_COUNT" ]; then
        log_warn "OBSERVED: Karpenter had $OVERFLOW_MAX_NODECLAIMS NodeClaims at once, more than the $RESERVED_INSTANCE_COUNT the reservation holds"
    else
        log_test "OBSERVED: Karpenter had at most $OVERFLOW_MAX_NODECLAIMS NodeClaim(s) at once (reservation holds $RESERVED_INSTANCE_COUNT)"
    fi

    cleanup_scenario5_reserved
    remind_reservation
    if [ -n "$(kubectl get nodeclaims -l "$RESERVED_SELECTOR" --no-headers 2>/dev/null)" ]; then
        log_error "❌ FAILED: reserved NodeClaims remain after cleanup"
        return 1
    fi
    log_test "✅ PASSED: cleanup removed the reserved NodeClaims"
    return $result
}

# ============================================================================
# MAIN
# ============================================================================
main() {
    local test_target="${1:-all}"
    local exit_code=0

    check_prerequisites

    case "$test_target" in
        scenario1)
            test_scenario1 || exit_code=1
            ;;
        scenario2)
            test_scenario2 || exit_code=1
            ;;
        scenario3)
            test_scenario3 || exit_code=1
            ;;
        scenario4)
            test_scenario4 || exit_code=1
            ;;
        scenario5)
            test_scenario5 || exit_code=1
            ;;
        scenario5-partial)
            test_scenario5_partial || exit_code=1
            ;;
        scenario5-baseline)
            test_scenario5_baseline || exit_code=1
            ;;
        scenario5-reserved)
            test_scenario5_reserved || exit_code=1
            ;;
        scenario5-reserved-overflow)
            test_scenario5_reserved_overflow || exit_code=1
            ;;
        reserved-odcr-create)
            reserved_odcr_create || exit_code=1
            ;;
        reserved-odcr-cancel)
            reserved_odcr_cancel || exit_code=1
            ;;
        all)
            test_scenario1 || exit_code=1
            test_scenario2 || exit_code=1
            test_scenario3 || exit_code=1
            test_scenario4 || exit_code=1
            # Scenario 5 needs Kueue. Skip it, rather than fail, when Kueue isn't installed.
            local rc=0
            test_scenario5 || rc=$?
            if [ $rc -eq 2 ]; then
                log_warn "Skipped Scenario 5: Kueue with the CapacityBuffer admission check is not installed"
            elif [ $rc -ne 0 ]; then
                exit_code=1
            fi
            if [ $rc -ne 2 ]; then
                # Scenario 5 deletes the shared EC2NodeClass without waiting, and
                # the partial test can't launch nodes until it's gone.
                wait_until_gone "EC2NodeClass/gpu-capacity-buffer" "$TIMEOUT_GPU_NODE_GONE" ec2nodeclass gpu-capacity-buffer || true
                test_scenario5_partial || exit_code=1
            fi
            ;;
        *)
            echo "Usage: $0 [scenario1|scenario2|scenario3|scenario4|scenario5|scenario5-partial|scenario5-baseline|scenario5-reserved|scenario5-reserved-overflow|reserved-odcr-create|reserved-odcr-cancel|all]"
            exit 1
            ;;
    esac

    cleanup_shared_nodepool

    if [ $exit_code -eq 0 ]; then
        log_test "=== ALL TESTS PASSED ==="
    else
        log_error "=== SOME TESTS FAILED ==="
    fi

    exit $exit_code
}

main "$@"
