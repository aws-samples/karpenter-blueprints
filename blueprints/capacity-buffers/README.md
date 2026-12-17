# Karpenter Blueprint: CapacityBuffers

## Purpose

Karpenter provisions nodes just-in-time based on unscheduled pods. This is efficient, but it means pods wait for a node to launch and become `Ready` before they can start. [CapacityBuffers](https://karpenter.sh/docs/concepts/capacitybuffers/) let you pre-provision spare node capacity ahead of demand, so latency-sensitive workloads schedule instantly onto nodes that already exist.

A `CapacityBuffer` defines virtual placeholder pods that exist only in Karpenter's scheduling simulation. They are never created as real Kubernetes pods. There's no pod object to preempt, no scheduler overhead from evicting it, and no risk of it showing up in `kubectl get pods` and creating confusion. Karpenter provisions real, fully `Ready` nodes to fit these virtual pods. It re-verifies the buffer on every scheduling cycle and refills it automatically as real workloads consume the pre-provisioned capacity.

These are ordinary nodes from the Kubernetes scheduler's point of view once they exist. CapacityBuffers don't grant any scheduling exclusivity on their own. Any pod whose constraints are satisfied by that node can land on it. The section below on how CapacityBuffers connect to a NodePool explains what this means in practice and how to plan for it.

Before CapacityBuffers, pre-provisioning spare capacity in Karpenter meant approximating the same goal with a workaround. Teams ran a low-priority "dummy" Deployment sized to force the right instance shape, and relied on preemption to evict it when real pods landed. CapacityBuffers replace this natively. There's no preemption overhead and no manual instance-shape guesswork, since Karpenter runs the same scheduling simulation it already uses for real pods.

### How this compares to other capacity patterns in this repository

| | [`capacity-buffers`](.) (this blueprint) | [`node-reserved-headroom`](../node-reserved-headroom/) | [`static-nodepool`](../static-nodepool/) |
| --- | --- | --- | --- |
| **What's reserved** | Whole pre-warmed nodes, ahead of demand | A slice of capacity inside nodes already running real workloads | A fixed count of nodes |
| **Abstraction** | Pod-level. You describe pod requirements, Karpenter picks the node shape | Pod-level, via `PriorityClass` and resource requests | Node-level. You pick instance types and zones directly |
| **Cost optimization** | Stays in Karpenter's normal loop. Drift, expiry, and underutilized consolidation all still apply | Not applicable. Reserved capacity lives on nodes managed by their own NodePool | Excluded from consolidation entirely. Frozen until you scale it down |
| **Reversible** | Yes. Delete the `CapacityBuffer` object at any time | Yes. Scale the DaemonSet or remove the `PriorityClass` | No. Once `replicas` is set on a NodePool, it can't be unset |
| **Best for** | Reducing scheduling latency for bursty or predictable demand on new capacity | Instant burst access to capacity co-located with steady-state workloads | Guaranteed node count for budgeting, ODCRs, Capacity Blocks, or infrastructure boundaries |

If you're unsure which pattern to use, reach for `capacity-buffers` by default for anything latency-sensitive and workload-shaped. Reach for `node-reserved-headroom` if you already have steady-state workloads and want instant same-node burst access. Reach for `static-nodepool` only when you need a truly fixed node count that Karpenter will never touch for cost reasons, for example when you've purchased ODCRs or Capacity Blocks.

## Requirements

* A Kubernetes cluster with Karpenter v1.14.0+ installed. You can use the blueprint we've used to test this pattern at the `cluster` folder in the root of this repository.
* The `karpenter-crd` chart must be at v1.14.0+. The `CapacityBuffer` CRD ships there, not in the main `karpenter` chart.
* A `default` Karpenter `EC2NodeClass` and `NodePool`, plus the additional `NodePool`/`EC2NodeClass` manifests included in this blueprint.

* Scenario 5 only: Karpenter v1.15.0+, and [Kueue](https://kueue.sigs.k8s.io/) v0.21.0+ installed with its alpha APIs and the `CapacityBufferACC` feature gate enabled. The scenario's steps include the Kueue install command.

**NOTE:** CapacityBuffers are currently in alpha (`autoscaling.x-k8s.io/v1beta1`) and the API may change in future versions.

## Enable CapacityBuffer Feature Gate

CapacityBuffers require enabling the `CapacityBuffer` feature gate in Karpenter. Update your Karpenter deployment to include the feature gate:

```sh
helm registry logout public.ecr.aws
helm upgrade karpenter oci://public.ecr.aws/karpenter/karpenter \
  --namespace karpenter \
  --set "settings.featureGates.capacityBuffer=true" \
  --reuse-values
```

Alternatively, if you're using the Terraform template from this repository, you can add the feature gate to the Karpenter Helm values.

Verify the feature gate is enabled by checking the Karpenter deployment configuration:

```sh
kubectl -n karpenter get deployment karpenter -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="FEATURE_GATES")].value}'
```

You should see `CapacityBuffer=true` in the output.

## Deploy

Deploy the shared `NodePool` used across Scenarios 1, 2, and 4:

```sh
kubectl apply -f nodepool.yaml
```

This creates a `NodePool` named `capacity-buffer`, tainted so only pods that tolerate `intent=capacity-buffer` land there. It reuses the cluster's `default` `EC2NodeClass` (one of this blueprint's requirements), since nothing about these scenarios needs a different AMI or networking setup:

```yaml
apiVersion: karpenter.sh/v1
kind: NodePool
metadata:
  name: capacity-buffer
spec:
  template:
    spec:
      nodeClassRef:
        group: karpenter.k8s.aws
        name: default
        kind: EC2NodeClass
      taints:
        - key: intent
          value: capacity-buffer
          effect: NoSchedule
      requirements:
        - key: karpenter.sh/capacity-type
          operator: In
          values: ["on-demand"]
        - key: karpenter.k8s.aws/instance-category
          operator: In
          values: ["c", "m", "r"]
```

Scenarios 3 and 5 (GPU) are the exception. They use a dedicated `NodePool`/`EC2NodeClass` (`gpu-nodepool.yaml`) because they need a different AMI, and it's deployed separately within those scenarios' steps below.

## How CapacityBuffers Connect to a NodePool

Each scenario below applies two new objects on top of the `NodePool` you already deployed. Before going further, it helps to know what each one does and how they relate to each other.

[`PodTemplate`](https://kubernetes.io/docs/reference/kubernetes-api/workload-resources/pod-template-v1/) is a standard Kubernetes object, not something new introduced by Karpenter. It stores a pod spec as a reusable stencil, and it's easy to misread it as a way to provision real pods. It isn't. Applying a `PodTemplate` does not create any real pods. It only exists to be referenced. Karpenter's buffer controller reads it to construct virtual pods for its scheduling simulation, the same virtual pods described in the Purpose section above. Think of it as telling Karpenter "here's the shape of node I want warm," not "here's a workload to run."

`CapacityBuffer` is the new CRD this blueprint depends on (`autoscaling.x-k8s.io/v1beta1`). It references a `PodTemplate` through `podTemplateRef`, or an existing Deployment, StatefulSet, or ReplicaSet through `scalableRef`, and says how many virtual chunks of that shape to keep as spare capacity, using `replicas`, `percentage`, or `limits`.

Neither object references a `NodePool` directly. There's no field on a `CapacityBuffer` that names one. The connection works exactly like scheduling a real pod. Karpenter compares the `PodTemplate`'s `nodeSelector`, tolerations, affinity, and resource requests against your `NodePool`'s requirements during its normal scheduling simulation. Whichever `NodePool` would host a real pod with that same spec is the `NodePool` that ends up hosting the buffer's nodes. If you have multiple `NodePool`s, buffer chunks flow through the same selection logic as any other pod, including `NodePool` weight.

This has a direct design consequence. Because matching is pod-level, nothing stops other real pods from landing on a pre-warmed node if they also satisfy that `NodePool`'s requirements and there's room left. That's how the buffer's capacity is meant to get consumed. But it also means an unrelated pod can consume it first if your constraints are too loose. The tighter and more specific your `NodePool` requirements and taints, and your `PodTemplate`'s matching tolerations, the more reliably the buffer serves the workload you actually intend it for. Planning your requirements and constraints carefully matters more here than with a typical NodePool, since the whole point of a buffer is for something to eventually land on it, you just want to control what that something is. This blueprint's manifests apply a dedicated taint and toleration for exactly this reason, see `nodepool.yaml` and `podtemplate.yaml`.

---

## Scenario 1: Fixed-size buffer

Let's suppose you have this now: a small app called `web-app`, already running with 2 replicas on the `NodePool` you just deployed. It sees bursty traffic, and when a burst hits, you want new replicas to come up as fast as possible instead of waiting on a fresh node to launch.

Deploy `web-app` so you have that starting point:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web-app
spec:
  replicas: 2
  ...
```

```sh
kubectl apply -f workload.yaml
kubectl get pods -l app=web-app
```

Nothing about `web-app` needs to change for the rest of this scenario. A `CapacityBuffer` gets added alongside it, not instead of it.

Now add the buffer. A `PodTemplate` describes the shape of one buffer "chunk", matching `web-app`'s own resource requests so the pre-warmed capacity is actually useful to it:

```yaml
apiVersion: v1
kind: PodTemplate
metadata:
  name: web-buffer-template
template:
  spec:
    containers:
      - name: placeholder
        resources:
          requests:
            cpu: "1"
            memory: "1Gi"
    nodeSelector:
      intent: capacity-buffer
    tolerations:
      - key: intent
        value: capacity-buffer
        effect: NoSchedule
```

A `CapacityBuffer` then requests 3 chunks of that shape:

```yaml
apiVersion: autoscaling.x-k8s.io/v1beta1
kind: CapacityBuffer
metadata:
  name: web-app-buffer
spec:
  provisioningStrategy: "buffer.x-k8s.io/active-capacity"
  podTemplateRef:
    name: web-buffer-template
  replicas: 3
```

```sh
kubectl apply -f podtemplate.yaml
kubectl apply -f capacity-buffer-fixed.yaml
```

That's the entire difference in the architecture. `web-app` is untouched, and two new objects sit next to it.

### Results

Wait about a minute, then check the buffer status:

```sh
kubectl get capacitybuffer web-app-buffer -o wide
```

You should see `Provisioning: True` once virtual pods fit on existing capacity. Depending on whether `web-app`'s current nodes already have room, Karpenter either reuses that slack or provisions new nodes to satisfy the 3 requested chunks:

```sh
kubectl get nodeclaims -l intent=capacity-buffer
```

The `PodTemplate` in this example requests 1 CPU and 1Gi per chunk. That's small enough that multiple chunks can bin-pack onto a single node, the same way Karpenter would bin-pack real pods with identical requests. Buffer chunks aren't guaranteed one node per chunk. If you need spare capacity spread across multiple nodes, size the `PodTemplate` requests closer to a full node, or add a `podAntiAffinity` rule to the template the same way you would for real pods, so Karpenter provisions separate nodes per chunk.

Check the pod count for `web-app` again:

```sh
kubectl get pods -l app=web-app
```

Still 2 pods. Adding the buffer never changed `web-app`'s pod count, because buffer chunks are virtual. They never become real `web-app` pods on their own. Karpenter provisions real, `Ready` capacity to fit them, but nothing runs there until a real pod, whether from `web-app` or something else, actually schedules onto it.

Despite that spare capacity having no real pods, the node hosting it survives empty consolidation. Confirm this by checking events:

```sh
kubectl get events --field-selector reason=Unconsolidatable
```

You should see a message like `Node has buffer pods`. Karpenter's Balanced and `WhenEmptyOrUnderutilized` consolidation policies both explicitly skip empty-consolidation for buffer-backed nodes. See the [disruption integration in the Karpenter docs](https://karpenter.sh/docs/concepts/capacitybuffers/#integration-with-disruption) for details.

Now simulate that burst of traffic by scaling `web-app` up:

```sh
kubectl scale deployment web-app --replicas=5
```

```sh
kubectl get pods -l app=web-app -w
```

The new pods should reach `Running` within seconds, since they land on capacity that was already `Ready` before you scaled the Deployment.

Drift and expiry still apply to buffer-backed nodes. If you replace the `EC2NodeClass` AMI or the node expires, Karpenter disrupts the node as normal. The buffer self-heals by re-provisioning a replacement node to keep the virtual pods satisfied.

### Cleanup Scenario 1

```sh
kubectl delete -f capacity-buffer-fixed.yaml
kubectl delete -f podtemplate.yaml
kubectl delete -f workload.yaml
```

---

## Scenario 2: Buffer that tracks a Deployment's size

Let's suppose your team runs `api-service`, a workload that scales up and down a lot depending on load, and a flat buffer size doesn't make sense for it. When it has 5 replicas, keeping 3 pre-warmed chunks around is wasteful. When it scales to 50, 3 chunks aren't enough. You want the buffer to scale with the workload itself.

Deploy `api-service` and a `CapacityBuffer` using `scalableRef` and `percentage` to maintain 20% of its current replica count as spare capacity:

```yaml
apiVersion: autoscaling.x-k8s.io/v1beta1
kind: CapacityBuffer
metadata:
  name: api-service-buffer
spec:
  provisioningStrategy: "buffer.x-k8s.io/active-capacity"
  scalableRef:
    apiGroup: apps
    kind: Deployment
    name: api-service
  percentage: 20
```

```sh
kubectl apply -f workload-scalable.yaml
kubectl apply -f capacity-buffer-scalable.yaml
```

### Results

`api-service` starts with 5 replicas, so the buffer maintains `roundup(5 * 0.20) = 1` chunk:

```sh
kubectl get capacitybuffer api-service-buffer -o jsonpath='{.status.replicas}'
```

Scale the Deployment up:

```sh
kubectl scale deployment api-service --replicas=20
```

Within about 30 seconds, the buffer controller's polling interval per the [Karpenter docs](https://karpenter.sh/docs/concepts/capacitybuffers/#limitations-and-considerations), the buffer recalculates to `roundup(20 * 0.20) = 4` chunks:

```sh
kubectl get capacitybuffer api-service-buffer -w
```

Karpenter provisions additional nodes to match. Neither `static-nodepool` nor `node-reserved-headroom` has an equivalent. Both require you to manually resize capacity as workload demand changes.

### Cleanup Scenario 2

```sh
kubectl delete -f capacity-buffer-scalable.yaml
kubectl delete -f workload-scalable.yaml
```

---

## Scenario 3: Pre-warming GPU capacity

Let's suppose you run a GPU inference service, and it needs to scale out as soon as demand shows up. The problem is that GPU nodes report `Ready` well before they're actually usable. The NVIDIA driver has to install, and the device plugin has to start and register `nvidia.com/gpu` as an allocatable resource. That process commonly takes several minutes on top of instance launch. For a service that scales out on demand, that latency lands directly in the critical path.

A GPU `CapacityBuffer` front-loads all of it. The node launches, drivers install, and the device plugin finishes registering the GPU before any real pod needs it.

This blueprint uses [Bottlerocket](https://karpenter.sh/docs/concepts/nodeclasses/#specamifamily), which ships the NVIDIA driver and device plugin pre-installed on its accelerated AMI variant. Karpenter's `bottlerocket` alias automatically resolves to the correct GPU-enabled variant for GPU instance types, so the `EC2NodeClass` needs no extra configuration beyond the alias itself.

The goal of this scenario isn't to demonstrate a specific instance type. It's to show that once a GPU node is `Ready`, scale-out is near-instant regardless of which instance you land on. So the `NodePool` allows both spot and on-demand, and stays open across the entire `g` and `p` instance categories rather than pinning specific instance types, to maximize the odds of getting capacity quickly rather than waiting on one specific type:

```yaml
apiVersion: karpenter.sh/v1
kind: NodePool
metadata:
  name: gpu-capacity-buffer
spec:
  template:
    spec:
      requirements:
        - key: karpenter.sh/capacity-type
          operator: In
          values: ["on-demand", "spot"]
        - key: karpenter.k8s.aws/instance-category
          operator: In
          values: ["g", "p"]
        - key: karpenter.k8s.aws/instance-gpu-manufacturer
          operator: In
          values: ["nvidia"]
      taints:
        - key: nvidia.com/gpu
          effect: NoSchedule
```

This scenario also demonstrates capping the buffer with `spec.limits`, so a GPU buffer doesn't hold unbounded warm capacity you're paying for:

```yaml
apiVersion: autoscaling.x-k8s.io/v1beta1
kind: CapacityBuffer
metadata:
  name: gpu-inference-buffer
spec:
  provisioningStrategy: "buffer.x-k8s.io/active-capacity"
  podTemplateRef:
    name: gpu-buffer-template
  limits:
    nvidia.com/gpu: "2"
```

Unlike the shared `NodePool`, `gpu-nodepool.yaml` ships its own `EC2NodeClass`, so it needs your cluster-specific values. If you're using the Terraform template provided in this repo, run the following commands:

```sh
export CLUSTER_NAME=$(terraform -chdir="../../cluster/terraform" output -raw cluster_name)
export KARPENTER_NODE_IAM_ROLE_NAME=$(terraform -chdir="../../cluster/terraform" output -raw node_instance_role_name)
```

> ***NOTE***: If you're not using Terraform, you need to get those values manually. `CLUSTER_NAME` is the name of your EKS cluster (not the ARN). Karpenter auto-generates the [instance profile](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_use_switch-role-ec2_instance-profiles) in your `EC2NodeClass` given the role that you specify in [spec.role](https://karpenter.sh/docs/concepts/nodeclasses/) with the placeholder `KARPENTER_NODE_IAM_ROLE_NAME`, which is a way to pass a single IAM role to the EC2 instance launched by the Karpenter `NodePool`. Typically, the instance profile name is the same as the IAM role (not the ARN).

Deploy the GPU `NodePool`, `PodTemplate`, and buffer:

```sh
sed -i '' "s/<<CLUSTER_NAME>>/$CLUSTER_NAME/g" gpu-nodepool.yaml
sed -i '' "s/<<KARPENTER_NODE_IAM_ROLE_NAME>>/$KARPENTER_NODE_IAM_ROLE_NAME/g" gpu-nodepool.yaml
kubectl apply -f gpu-nodepool.yaml
kubectl apply -f gpu-podtemplate.yaml
kubectl apply -f capacity-buffer-gpu.yaml
```

The buffer requests as many chunks as fit within `limits: {nvidia.com/gpu: "2"}`, capping the buffer at 2 warm GPUs regardless of how large you configure the `NodePool` to scale.

<details>
<summary>Why <code>gpu-podtemplate.yaml</code> sets <code>requests.nvidia.com/gpu</code> explicitly</summary>

Real pods get `requests.nvidia.com/gpu` auto-defaulted from `limits` by API server admission. Buffer virtual pods never go through admission, so that defaulting never happens. Without an explicit `requests.nvidia.com/gpu`, the buffer sees zero GPU demand and `spec.limits` can't calculate a chunk count. Always set it explicitly on a `PodTemplate` you write for a buffer. In Scenario 5, Kueue builds the `PodTemplate` and fills in missing requests from limits for you.
</details>

<details>
<summary>What pre-warming doesn't cover, and how to close the gap</summary>

Buffer virtual pods never reach kubelet, so a buffer only pre-warms node-level things (OS, drivers, device plugins). It doesn't pull your container image or download model weights, which are often the bigger share of GPU cold-start latency, and closing that gap on the same `EC2NodeClass` depends on your workload (image size, model size, how often either changes). See the [AI on EKS container startup guide](https://awslabs.github.io/ai-on-eks/docs/guidance/container-startup-time) for the available strategies and their trade-offs.
</details>

### Results

Wait for the GPU node (this can take a few minutes):

```sh
kubectl get nodeclaims -l intent=gpu-capacity-buffer -w
```

Once the node is `Ready`, confirm the device plugin has finished registering the GPU, not just that the node exists:

```sh
kubectl get nodes -l intent=gpu-capacity-buffer -o jsonpath='{.items[0].status.allocatable.nvidia\.com/gpu}'
```

You should see `1` (or more), proving the full driver and device-plugin cycle already completed on an idle node.

Deploy the real GPU workload:

```sh
kubectl apply -f workload-gpu.yaml
```

```sh
kubectl logs pod/gpu-inference
```

The pod should reach `Running` and print GPU details within seconds. It landed on a node whose GPU stack was already warm, instead of waiting through the full driver and device-plugin cycle a cold GPU node would require. Note which instance type and capacity type Karpenter actually chose, since with both spot and on-demand in play across the whole `g` and `p` categories, it may not be the same one twice:

```sh
kubectl get nodeclaims -l intent=gpu-capacity-buffer -o custom-columns="NODE:.status.nodeName,TYPE:.status.capacity.nvidia\.com/gpu,CAPACITY:.spec.requirements"
```

### Cleanup Scenario 3

```sh
kubectl delete -f workload-gpu.yaml
kubectl delete -f capacity-buffer-gpu.yaml
kubectl delete -f gpu-podtemplate.yaml
kubectl delete -f gpu-nodepool.yaml
```

---

## Scenario 4: Forecast-driven buffers (building block for predictive scalers)

Let's suppose an external predictive scaler forecasts that a workload will need N additional replicas in the next few minutes. Instead of waiting for that demand to actually arrive and then scaling, it wants to pre-provision capacity for the forecast ahead of time.

This isn't a specific integration with any autoscaler. It demonstrates the primitive a predictive scaler would need to drive this pattern. A controller that knows a future replica count patches a `CapacityBuffer`'s `spec.replicas` ahead of time, and Karpenter pre-provisions the nodes. When the forecast materializes and the real workload is scaled, pods land on capacity that's already warm.

The `scalableRef` and `percentage` mechanism from Scenario 2 doesn't fit this use case. It only tracks a workload's current replica count on a 30-second poll and has no forecast input. A forecast-driven buffer must be driven directly through `podTemplateRef` and `replicas`, set by whatever component owns the forecast:

```yaml
apiVersion: autoscaling.x-k8s.io/v1beta1
kind: CapacityBuffer
metadata:
  name: forecast-driven-buffer
spec:
  provisioningStrategy: "buffer.x-k8s.io/active-capacity"
  podTemplateRef:
    name: web-buffer-template
  replicas: 0
```

Deploy the buffer, starting at 0 replicas:

```sh
kubectl apply -f capacity-buffer-forecast.yaml
```

`forecast-predictor.sh` stands in for the predictive scaler. Internally, it runs a `kubectl patch` against the buffer's `spec.replicas` to the forecast value, then waits to simulate the forecast lead time. The arguments below tell it to patch the `forecast-driven-buffer` `CapacityBuffer` to 5 replicas, then wait 90 seconds before returning, simulating a forecast made 90 seconds ahead of the real demand:

```sh
./forecast-predictor.sh forecast-driven-buffer 5 90
```

### Results

While the script waits, check that Karpenter is already provisioning nodes for the forecast, before any real pod exists:

```sh
kubectl get capacitybuffer forecast-driven-buffer -w
kubectl get nodeclaims -l intent=capacity-buffer
```

As in Scenario 1, small chunk requests bin-pack onto as few nodes as needed, so a forecast of 5 replicas may show up as 1-2 nodes rather than 5. What matters for this scenario is that nodes appear before the real Deployment is scaled, not the exact count.

Once the script's simulated lead time elapses, scale the real workload to the forecasted count, as a real predictive scaler would once the actual event arrives:

```sh
kubectl apply -f workload-forecast.yaml
kubectl scale deployment web-app-forecast --replicas=5
```

```sh
kubectl get pods -l app=web-app-forecast -w
```

Pods reach `Running` immediately, since the nodes were provisioned during the simulated forecast window rather than after the scale-out request.

### Cleanup Scenario 4

```sh
kubectl delete -f workload-forecast.yaml
kubectl delete -f capacity-buffer-forecast.yaml
```

---

## Scenario 5: Start distributed GPU training only when every worker has a node

Let's suppose your teams run distributed GPU training jobs and submit them through [Kueue](https://kueue.sigs.k8s.io/). Kueue decides when each job starts based on the quota of its `ClusterQueue`. Quota is a budget, not nodes: a queue can have quota for 16 GPUs while the cluster has no GPU nodes, because Karpenter launches them only when pods need them.

**By default**, Kueue admits a job as soon as its quota is free. The Job creates all its pods, they go `Pending`, and Karpenter launches nodes for those `Pending` pods. When Karpenter gets every node, the workers start as their nodes become `Ready`. When Karpenter gets only some of them, because a `NodePool` limit is reached, EC2 has no capacity for the instance types, or a capacity reservation is full, some workers run and the rest stay `Pending`. A distributed training job makes no progress until all its workers are running, so the running workers keep their GPUs and do nothing. Kueue's `waitForPodsReady` evicts the job after 30 minutes by default and requeues it, and the next attempt can end the same way.

Kueue can also wait for more than quota. A `ClusterQueue` can list [admission checks](https://kueue.sigs.k8s.io/docs/concepts/admission_check/): conditions that a controller marks `Ready` or not for each job. Kueue admits a job only when its quota is free and every admission check of its `ClusterQueue` is `Ready`. Kueue v0.21 adds a CapacityBuffer admission check, alpha, described in [Kueue Now Works with Karpenter: Capacity-Aware Admission with CapacityBuffers](https://kubernetes.io/blog/2026/12/08/kueue-karpenter-capacitybuffers/). Its controller creates a `CapacityBuffer` for the job and marks the check `Ready` once Karpenter has a node for every worker.

**With the CapacityBuffer admission check**, the job's pods don't exist until Karpenter has a node for every worker. Kueue admits the whole job or none of it, which is called gang admission. Karpenter doesn't react to `Pending` pods, because there are none. It reacts to the job's `CapacityBuffer`. It works like this:

1. Kueue reserves quota for the job in its `ClusterQueue` and keeps the Job suspended, so none of its pods exist.
2. Kueue creates a `PodTemplate` and a `CapacityBuffer`, both named `<workload>-<admission check>-<podset>`. The `PodTemplate` is the job's pod template plus the node labels and tolerations of the `ResourceFlavor` the job was assigned to, and the buffer's `replicas` is the job's pod count. In the earlier scenarios you wrote the buffer yourself. Here Kueue writes one for each job.
3. Karpenter launches nodes for the buffer's virtual pods. When every virtual pod fits on a node Karpenter has launched, Karpenter sets the buffer's `Provisioning` condition to `True` with reason `FitsExistingCapacity`. Kueue marks the admission check `Ready` and admits the job.
4. The job's pods start with a `kueue.x-k8s.io/capacity-buffer` scheduling gate. Once all pods of the job exist, Kueue deletes the buffer and removes the gate, and the pods land on the nodes Karpenter launched for the buffer.

If the buffer doesn't reach `FitsExistingCapacity` within `timeoutSeconds`, Kueue releases the quota, deletes the buffer, and requeues the job with backoff. No worker starts before Karpenter has a node for every worker.

When Karpenter gets every node, a job with the check behaves much like a job without it: the nodes launch together and the workers start as the nodes become `Ready`. The check matters when Karpenter can't get every node. [When Karpenter can't get every node](#when-karpenter-cant-get-every-node) shows a job with and without the check on the same capped `NodePool`.

This scenario needs Karpenter v1.15.0 or later and Kueue v0.21.0 or later.

### Install Kueue with the CapacityBuffer admission check

The `CapacityBufferConfig` API is alpha, so Kueue doesn't install its CRD unless you set `enableAlphaAPIs`. The admission check controller is behind the `CapacityBufferACC` feature gate, which is disabled by default:

```sh
helm install kueue oci://registry.k8s.io/kueue/charts/kueue \
  --version 0.21.1 \
  --namespace kueue-system \
  --create-namespace \
  --set enableAlphaAPIs=true \
  --set 'controllerManager.featureGates[0].name=CapacityBufferACC' \
  --set 'controllerManager.featureGates[0].enabled=true' \
  --wait
```

Kueue starts the controller only if the cluster serves the `CapacityBuffer` API, so Karpenter's `CapacityBuffer` feature gate must already be on. Confirm the controller started:

```sh
kubectl -n kueue-system logs deploy/kueue-controller-manager | grep capacitybuffer-workload-reconciler
```

### Deploy

This scenario uses the GPU `NodePool` from Scenario 3. If you cleaned it up, set `CLUSTER_NAME` and `KARPENTER_NODE_IAM_ROLE_NAME` as shown in Scenario 3 and apply it again:

```sh
kubectl apply -f gpu-nodepool.yaml
```

`kueue-setup.yaml` creates the Kueue objects. The `ResourceFlavor` carries the GPU `NodePool`'s label and toleration, so jobs don't need their own `nodeSelector` or tolerations. Kueue adds them to the job's pods and to the `PodTemplate` behind the buffer, and that's how Karpenter knows which `NodePool` should launch nodes for the buffer:

```yaml
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata:
  name: gpu-capacity-buffer
spec:
  nodeLabels:
    intent: gpu-capacity-buffer
  tolerations:
    - key: nvidia.com/gpu
      operator: Exists
      effect: NoSchedule
```

The `ClusterQueue` gives 4 GPUs of quota and lists the admission check. The `AdmissionCheck` uses the `kueue.x-k8s.io/capacity-buffer` controller and points to a `CapacityBufferConfig`:

```yaml
apiVersion: kueue.x-k8s.io/v1beta2
kind: AdmissionCheck
metadata:
  name: gpu-capacity-check
spec:
  controllerName: kueue.x-k8s.io/capacity-buffer
  parameters:
    apiGroup: kueue.x-k8s.io
    kind: CapacityBufferConfig
    name: gpu-capacity-config
---
apiVersion: kueue.x-k8s.io/v1alpha1
kind: CapacityBufferConfig
metadata:
  name: gpu-capacity-config
spec:
  managedResources:
    - nvidia.com/gpu
  timeoutSeconds: 600
```

`managedResources` limits the check to jobs that request GPUs. Jobs that request only CPU pass the check right away without a buffer. Set `timeoutSeconds` long enough to cover GPU instance launch plus driver and device plugin startup in your cluster. If you leave it unset, Kueue waits for the capacity without a limit.

```sh
kubectl apply -f kueue-setup.yaml
kubectl get clusterqueue gpu-cluster-queue -o jsonpath='{.status.conditions[?(@.type=="Active")].message}'
```

You should see `Can admit new workloads`. If the `CapacityBufferConfig` is missing or the controller didn't start, the `ClusterQueue` stays inactive.

### Submit a GPU training job

`kueue-job.yaml` is a 2-worker Job that requests 1 GPU per worker. It names its queue with the `kueue.x-k8s.io/queue-name` label and has no `nodeSelector` or tolerations:

```yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: gpu-training
  labels:
    kueue.x-k8s.io/queue-name: gpu-queue
spec:
  parallelism: 2
  completions: 2
  suspend: true
  template:
    spec:
      containers:
        - name: trainer
          resources:
            requests:
              cpu: "3500m"
              memory: "8Gi"
            limits:
              nvidia.com/gpu: 1
      ...
```

The job sets `nvidia.com/gpu` only as a limit, which Kubernetes requires for extended resources. Unlike the `PodTemplate` you write yourself in Scenario 3, you don't need to repeat it in `requests`, because Kueue copies limits into missing requests when it builds the buffer's `PodTemplate`.

```sh
kubectl apply -f kueue-job.yaml
```

### Results

Check the workload Kueue created for the job:

```sh
kubectl get workloads -o custom-columns='NAME:.metadata.name,QUOTA:.status.conditions[?(@.type=="QuotaReserved")].status,ADMITTED:.status.conditions[?(@.type=="Admitted")].status,CHECK:.status.admissionChecks[0].state'
```

Right after you submit, `QUOTA` is `True`, `ADMITTED` is `False`, and the check is `Pending`. The Job has no pods. Kueue keeps it suspended and has created a `CapacityBuffer` for it:

```sh
kubectl get capacitybuffers -l kueue.x-k8s.io/managed=true -o custom-columns='NAME:.metadata.name,REPLICAS:.status.replicas,PROVISIONING:.status.conditions[?(@.type=="Provisioning")].reason'
```

The buffer has 2 replicas and reports `RequiresNewCapacity`, which means Karpenter is launching nodes for its 2 virtual pods:

```sh
kubectl get nodeclaims -l intent=gpu-capacity-buffer
```

Once Karpenter has launched instances with room for both virtual pods, it switches the buffer to `FitsExistingCapacity`, the check becomes `Ready`, and Kueue admits the job. Kueue then deletes the buffer, and the workers schedule onto the nodes Karpenter launched:

```sh
kubectl get pods -l job-name=gpu-training -o wide
kubectl logs -l job-name=gpu-training
```

The pods reach `Running` and print `nvidia-smi` output. Starting with no GPU nodes, Karpenter launched one `g4dn.12xlarge` Spot instance for both workers, and Kueue admitted the job 66 seconds after it reserved quota. The timestamps come from the workload's and the NodeClaim's conditions:

| Time (UTC) | What happened |
|---|---|
| 14:53:37 | Kueue reserves quota and creates the buffer |
| 14:54:11 | Karpenter creates the NodeClaim. The test creates the `NodePool` just before the job, and Karpenter skips a new `NodePool` until it's ready, so the NodeClaim waited for the next provisioning pass |
| 14:54:14 | Karpenter launches the instance |
| 14:54:40 | The node registers |
| 14:54:43 | The check becomes `Ready` and Kueue admits the job |
| 14:54:52 | Karpenter marks the node initialized: `Ready`, with its GPUs allocatable |

`./test.sh scenario5` reproduces the run, prints these timestamps, and prints the Kueue `Admitted` event, which reports the wait as "wait time since reservation".

Kueue deletes the buffer once the job's pods exist, so the buffer doesn't stay around for the job's lifetime:

```sh
kubectl get capacitybuffers -l kueue.x-k8s.io/managed=true
```

### When Karpenter can't get every node

A training job can ask for more GPU nodes than Karpenter can get: a `NodePool` limit is reached, EC2 has no capacity for the instance types, or a reservation is full. To reproduce this, `kueue-partial-capacity.yaml` adds a `NodePool` capped at 1 GPU, and we submitted the same 2-worker job (1 GPU per worker) twice: once to a queue without the CapacityBuffer admission check, and once to a queue with it. Both queues have quota for both workers:

| | Without the check | With the check |
|---|---|---|
| Kueue admits the job | 1 second after submission | Never |
| Job pods | Both, from admission: 1 running, 1 `Pending` | None |
| The one GPU node Karpenter launched | Runs a worker that can't make progress without the other | Stays empty. Karpenter starts removing it when the attempt times out |
| GPU time on a worker that can't make progress | 30 minutes per attempt | None |
| Quota | Held for both workers until `waitForPodsReady` evicts the job, 30 minutes after admission | Held until `timeoutSeconds`, 120 seconds per attempt |
| Next attempt | Admitted again after a 60 second backoff, with the same split | Requeued after a 30 second backoff, and held again |

Without the check, `kubectl get pods` shows one worker `Running` and one `Pending`, and Karpenter logs `all available instance types exceed limits for nodepool` for the second worker. With the check, the job never has pods. Its workload goes from `Pending` to `Retry` when `timeoutSeconds` passes, and Kueue resets it to `Pending` as part of the eviction, so the `Retry` state shows up only in the workload's events. Both jobs keep cycling until you delete them or raise the limit.

To try it, apply the capped `NodePool` and its Kueue objects. The capped `NodePool` uses the `EC2NodeClass` from `gpu-nodepool.yaml`:

```sh
kubectl apply -f gpu-nodepool.yaml
kubectl apply -f kueue-partial-capacity.yaml
kubectl apply -f kueue-job-partial.yaml     # with the check
```

For the run without the check, apply `kueue-no-check.yaml` and `kueue-job-baseline.yaml` instead of `kueue-job-partial.yaml`. `./test.sh scenario5-partial` and `./test.sh scenario5-baseline` reproduce both runs. The baseline takes about 40 minutes on one GPU node because it waits for the `waitForPodsReady` eviction, so `./test.sh all` doesn't run it.

<details>
<summary>Manifests and observed output</summary>

The capped `NodePool` allows 1 GPU in total and only single-GPU `g` instances:

```yaml
apiVersion: karpenter.sh/v1
kind: NodePool
metadata:
  name: gpu-capacity-buffer-capped
spec:
  limits:
    nvidia.com/gpu: 1
  template:
    metadata:
      labels:
        intent: gpu-capacity-buffer-capped
    spec:
      requirements:
        - key: karpenter.k8s.aws/instance-category
          operator: In
          values: ["g"]
        - key: karpenter.k8s.aws/instance-gpu-count
          operator: In
          values: ["1"]
      ...
```

The queue with the check uses a short timeout and backoff, so a full cycle takes a few minutes:

```yaml
apiVersion: kueue.x-k8s.io/v1alpha1
kind: CapacityBufferConfig
metadata:
  name: gpu-capped-capacity-config
spec:
  managedResources:
    - nvidia.com/gpu
  timeoutSeconds: 120
  retryStrategy:
    backoffBaseSeconds: 30
    backoffMaxSeconds: 300
```

`kueue-no-check.yaml` is a `ClusterQueue` on the same capped `ResourceFlavor` with no admission check. In `kueue-job-baseline.yaml`, each worker sleeps for an hour after `nvidia-smi`, the way a training worker waits for its peers instead of exiting.

Without the check, `kubectl get pods -l job-name=gpu-training-baseline -o wide`:

```console
NAME                          READY   STATUS    RESTARTS   AGE   IP            NODE                                       NOMINATED NODE   READINESS GATES
gpu-training-baseline-j5xr6   0/1     Pending   0          56s   <none>        <none>                                     <none>           <none>
gpu-training-baseline-lt9bj   1/1     Running   0          56s   10.0.22.241   ip-10-0-20-80.eu-west-1.compute.internal   <none>           <none>
```

With the check, the workload's events, from `kubectl get events --field-selector involvedObject.name=<workload name> --sort-by=.metadata.creationTimestamp`:

```console
TIME                   REASON                       MESSAGE
2026-12-11T14:43:28Z   QuotaReserved                Quota reserved in ClusterQueue gpu-capped-cluster-queue, wait time since queued was 0s
2026-12-11T14:43:28Z   CapacityBufferCreated        Created CapacityBuffer: "job-gpu-training-partial-3bce0-gpu-capped-capacity-check-main"
2026-12-11T14:43:28Z   UpdatedAdmissionCheck        Admission check gpu-capped-capacity-check updated state to Pending with message: waiting for CapacityBuffers to fit existing capacity
2026-12-11T14:45:28Z   UpdatedAdmissionCheck        Admission check gpu-capped-capacity-check updated state to Retry with message: CapacityBuffers did not fit existing capacity within 120s
2026-12-11T14:45:28Z   EvictedDueToAdmissionCheck   Evicted due to AdmissionCheck in Retry state: "gpu-capped-capacity-check" (CapacityBuffers did not fit existing capacity within 120s)
2026-12-11T14:45:58Z   QuotaReserved                Quota reserved in ClusterQueue gpu-capped-cluster-queue, wait time since queued was 0s
2026-12-11T14:45:58Z   CapacityBufferCreated        Created CapacityBuffer: "job-gpu-training-partial-3bce0-gpu-capped-capacity-check-main"
2026-12-11T14:45:58Z   UpdatedAdmissionCheck        Admission check gpu-capped-capacity-check updated state to Pending with message: waiting for CapacityBuffers to fit existing capacity
```

</details>

### Running on reserved capacity

Training jobs that span many GPU nodes often run on capacity reserved in advance, an [On-Demand Capacity Reservation (ODCR)](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-capacity-reservations.html) or an [EC2 Capacity Block for ML](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-capacity-blocks.html). The admission check works the same way there. Limit the GPU `NodePool` to reserved capacity and select the reservation in its `EC2NodeClass`:

```yaml
apiVersion: karpenter.sh/v1
kind: NodePool
metadata:
  name: gpu-capacity-buffer
spec:
  template:
    spec:
      requirements:
        - key: karpenter.sh/capacity-type
          operator: In
          values: ["reserved"]
      ...
---
apiVersion: karpenter.k8s.aws/v1
kind: EC2NodeClass
metadata:
  name: gpu-capacity-buffer
spec:
  capacityReservationSelectorTerms:
    - id: cr-0123456789abcdef0
  ...
```

Karpenter then launches nodes into the reservation for each job's buffer, never On-Demand or Spot nodes. A job that needs more nodes than the reservation has free is held, the same way as in [When Karpenter can't get every node](#when-karpenter-cant-get-every-node).

We tested both cases with CPU instances, on a targeted ODCR for 2 `c7i.xlarge` instances. Each worker requested enough CPU to need its own node, the way one GPU per worker needs its own single-GPU node:

* **A 2-worker job fits the reservation.** Karpenter launched 2 nodes into the reservation, and Kueue admitted the job 32 seconds after it reserved quota.
* **A 3-worker job needs one node more than the reservation holds.** Karpenter launched 2 nodes into the reservation and no third node of any capacity type. Kueue never admitted the job or created its pods, and it requeued the job after each timeout. Between attempts, Karpenter removed the 2 empty nodes, and the next attempt launched them again.

To run the tests, buy the ODCR with the helper, export the ID it prints, and cancel the reservation at the end. The reservation bills from the moment it's active until you cancel it:

```sh
./test.sh reserved-odcr-create
export CAPACITY_RESERVATION_ID=<the ID it printed>
./test.sh scenario5-reserved
./test.sh scenario5-reserved-overflow
./test.sh reserved-odcr-cancel
```

<details>
<summary>Test manifests and observed output</summary>

`reserved-nodepool.yaml` is the CPU version of the snippet above: a `NodePool` and `EC2NodeClass` that launch only `c7i.xlarge` nodes into one targeted ODCR, selected by ID. `kueue-reserved-setup.yaml` has the matching Kueue objects with `managedResources: [cpu]`. Each worker in `kueue-job-reserved.yaml` and `kueue-job-reserved-overflow.yaml` requests 2500m CPU, so only one worker fits per node.

The CPU nodes were initialized 20 and 23 seconds after launch, before Karpenter's next buffer pass, so Kueue admitted the job that fits 5 seconds after its nodes were `Ready`. GPU nodes take longer to initialize, and the GPU run in this scenario's Results shows admission 9 seconds before the node was `Ready`.

For the job that doesn't fit, the buffer reported `RequiresNewCapacity` with the message "0/3 virtual pods required new capacity, 1 failed", and Karpenter logged `could not schedule pod` for the third worker on each provisioning pass, starting with:

```console
the only compatible reserved offering is full; falling through to other NodePools
```

</details>

### What to expect from the alpha integration

The [Kueue documentation](https://kueue.sigs.k8s.io/docs/concepts/admission_check/capacity_buffer/#limitations) lists every limitation. These are the ones that matter most with Karpenter:

* **Kueue admits the job when the instances are launched, not when the nodes are `Ready`.** Karpenter counts a launched instance as existing capacity and uses the allocatable resources it predicts for the instance type, which already list `nvidia.com/gpu`. It updates the buffer's condition on its next provisioning pass, and its CapacityBuffer controller starts one for each buffer every 30 seconds. In the GPU run above, Kueue admitted the job 29 seconds after the instance launched and 9 seconds before Karpenter marked the node initialized with its GPUs allocatable. If your GPU nodes take minutes to initialize, for example when the NVIDIA GPU Operator installs the driver after the node joins, Kueue admits the job minutes before the nodes are `Ready`, and the workers start as their nodes become `Ready`.
* **Karpenter can't launch all of a job's nodes or none of them** (see [kubernetes-sigs/karpenter#3138](https://github.com/kubernetes-sigs/karpenter/issues/3138)). When it gets only some of them, those nodes run and bill until `timeoutSeconds`, and Karpenter removes them after the timeout deletes the buffer. Each retry launches them again.
* **Karpenter doesn't report capacity that can't be provisioned at all.** A job that can never fit, for example one larger than the `NodePool` limit or the reservation, waits the full `timeoutSeconds` on every attempt.
* **Kueue checks the buffers only until admission.** If a launched node fails after admission, for example because it never registers or its GPUs never become allocatable, the job's pods stay `Pending`. Kueue's `waitForPodsReady`, enabled by default with a 30 minute timeout in Kueue v0.21, evicts and requeues the job.
* **After Kueue deletes the buffer, nothing protects the nodes until the job's pods are bound to them.** Set the `NodePool`'s `consolidateAfter` to cover that window. `gpu-nodepool.yaml` uses `1m`.
* **The buffer doesn't carry Kueue's topology request.** With [Topology-Aware Scheduling](https://kueue.sigs.k8s.io/docs/concepts/topology_aware_scheduling/), a required topology is met only if Karpenter happens to launch the nodes in one topology domain. Constrain placement in the `NodePool` and `EC2NodeClass` instead, for example to one zone or one reservation.
* Kueue's `ProvisioningRequest` admission check, which does the same job for Cluster Autoscaler, doesn't work with Karpenter. MultiKueue, elastic jobs, DRA, and PVCs aren't supported by the CapacityBuffer check yet.

### Cleanup Scenario 5

```sh
kubectl delete -f kueue-job-baseline.yaml -f kueue-no-check.yaml --ignore-not-found=true
kubectl delete -f kueue-job-partial.yaml
kubectl delete -f kueue-partial-capacity.yaml
kubectl delete -f kueue-job.yaml
kubectl delete -f kueue-setup.yaml
kubectl delete -f gpu-nodepool.yaml
```

To remove Kueue as well:

```sh
helm uninstall kueue --namespace kueue-system
```

---

## Key Takeaways

1. CapacityBuffers pre-provision real, `Ready` nodes ahead of demand, without real placeholder pods. There's no preemption overhead and no dummy Deployment to manage.
2. A buffer-backed node can look empty and still be protected from consolidation. `kubectl get pods` shows nothing, but the virtual buffer pods block empty-consolidation.
3. Nothing stops other pods from landing on a pre-warmed node besides the ones you intended. Plan your `NodePool` requirements, taints, and `PodTemplate` tolerations as carefully as you would for any dedicated workload, since matching is pod-level, not buffer-level.
4. Drift and expiry still apply. Buffers aren't exempt from cost or lifecycle disruption. They self-heal by re-provisioning to keep the buffer satisfied.
5. `scalableRef` and `percentage` track current workload size, not a forecast. For predictive or forecast-driven pre-provisioning, drive `replicas` directly through `podTemplateRef`.
6. Cap GPU (or any expensive) buffers with `spec.limits`. Otherwise a buffer can hold indefinitely warm, indefinitely billed capacity.
7. A buffer only pre-warms what's node-level: the OS, drivers, and device plugins. Image pulls and model weights are workload-level and only happen once a real pod lands. Close that gap on the same `EC2NodeClass`, choosing a strategy for your workload from the [AI on EKS container startup guide](https://awslabs.github.io/ai-on-eks/docs/guidance/container-startup-time).
8. For distributed training through Kueue, the CapacityBuffer admission check keeps a job suspended until Karpenter has launched a node for every worker, so no worker holds a GPU while it waits for the others. When Karpenter can't get every node, Kueue releases the quota and requeues the job after `timeoutSeconds`. When Karpenter gets every node, the job behaves about the same with or without the check. The same holds on reserved capacity, where the reservation limits how many nodes a job can get.
9. This is alpha and not supported on EKS Auto Mode. Treat it as a pattern to evaluate, not yet a default for production, without validating your alpha-API risk tolerance.

## Full Cleanup

```sh
kubectl delete -f . --ignore-not-found=true
```
