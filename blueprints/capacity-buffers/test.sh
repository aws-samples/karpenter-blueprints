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
#   CapacityBufferACC feature gate (skipped in 'all' when Kueue is missing).
#   The same applies to scenario5-partial.
#
# Usage: ./test.sh [scenario1|scenario2|scenario3|scenario4|scenario5|scenario5-partial|all]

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
    wait_until_gone "EC2NodeClass/gpu-capacity-buffer" 120 ec2nodeclass gpu-capacity-buffer || true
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
            echo "Usage: $0 [scenario1|scenario2|scenario3|scenario4|scenario5|scenario5-partial|all]"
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
