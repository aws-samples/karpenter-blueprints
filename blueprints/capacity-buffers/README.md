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

* Scenario 5 only: [Kueue](https://kueue.sigs.k8s.io/) v0.21.0+ installed with its alpha APIs and the `CapacityBufferACC` feature gate enabled. The scenario's steps include the install command.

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

Real pods get `requests.nvidia.com/gpu` auto-defaulted from `limits` by API server admission. Buffer virtual pods never go through admission, so that defaulting never happens. Without an explicit `requests.nvidia.com/gpu`, the buffer sees zero GPU demand and `spec.limits` can't calculate a chunk count. Always set it explicitly on a `PodTemplate` used for buffers.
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

## Scenario 5: Kueue admits GPU jobs only after Karpenter has the capacity

Let's suppose your teams submit GPU batch jobs through [Kueue](https://kueue.sigs.k8s.io/), and Kueue decides when each job can start based on the quota of its `ClusterQueue`. Quota is a budget, not capacity. A queue can have quota for 4 GPUs while the cluster has no GPU nodes at all, because Karpenter only launches them when pods ask for them. Without anything else in place, Kueue admits the job as soon as quota is free. The job's pods then sit `Pending` while Karpenter launches nodes, and during that wait the job holds quota that other queued jobs could have used. For a distributed training job, the workers that land first sit idle on GPUs until the nodes for the remaining workers are ready.

Kueue v0.21 adds a CapacityBuffer admission check (alpha) that closes this gap, as described in the Kubernetes blog post [Kueue Now Works with Karpenter: Capacity-Aware Admission with CapacityBuffers](https://kubernetes.io/blog/2026/12/08/kueue-karpenter-capacitybuffers/). Kueue reserves quota for the job, creates a `CapacityBuffer` for the job's pods, and admits the job only after Karpenter reports that the buffer fits on existing nodes. In the earlier scenarios you wrote the `CapacityBuffer` yourself. Here Kueue writes it for every job, sized to that job, and deletes it once the job's pods exist.

The Kueue side works like this:

1. Kueue reserves quota for the job in its `ClusterQueue`. The job stays suspended.
2. Kueue creates a `PodTemplate` and a `CapacityBuffer`, both named `<workload>-<admission check>-<podset>`. The `PodTemplate` is the job's pod template plus the node labels and tolerations of the `ResourceFlavor` the job was assigned to, and the buffer's `replicas` is the job's pod count.
3. Karpenter launches nodes for the buffer's virtual pods. Once every virtual pod fits on a node that Karpenter has launched, Karpenter sets the buffer's `Provisioning` condition to `True` with reason `FitsExistingCapacity`. Kueue marks the admission check `Ready` and admits the job.
4. The job's pods start with a `kueue.x-k8s.io/capacity-buffer` scheduling gate. Once all pods of the job exist, Kueue deletes the buffer and removes the gate, so the pods land on the nodes the buffer kept.

If the capacity doesn't arrive within the configured `timeoutSeconds`, Kueue releases the quota, deletes the buffer, and requeues the job with exponential backoff. [Strict gang admission](#strict-gang-admission) explains what Kueue waits for, and [When Karpenter can only provide part of the capacity](#when-karpenter-can-only-provide-part-of-the-capacity) shows the timeout on a live cluster. See the [CapacityBuffer admission check documentation](https://kueue.sigs.k8s.io/docs/concepts/admission_check/capacity_buffer/) for the full list of states.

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

Kueue starts the controller only if the cluster serves the `CapacityBuffer` API, which is why Karpenter's `CapacityBuffer` feature gate must already be on. Confirm the controller started:

```sh
kubectl -n kueue-system logs deploy/kueue-controller-manager | grep capacitybuffer-workload-reconciler
```

### Deploy

This scenario reuses the GPU `NodePool` from Scenario 3. If you cleaned it up, set `CLUSTER_NAME` and `KARPENTER_NODE_IAM_ROLE_NAME` as shown in Scenario 3 and apply it again:

```sh
kubectl apply -f gpu-nodepool.yaml
```

`kueue-setup.yaml` creates the Kueue objects. The `ResourceFlavor` carries the GPU `NodePool`'s label and toleration, so jobs don't need their own `nodeSelector` or tolerations. Kueue adds them to the job's pods and to the `PodTemplate` behind the buffer, and that's how Karpenter knows which `NodePool` should host the buffer:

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

### Submit a GPU job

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
              nvidia.com/gpu: 1
            limits:
              nvidia.com/gpu: 1
      ...
```

The job sets `requests.nvidia.com/gpu` explicitly for the same reason the Scenario 3 `PodTemplate` does. Kueue copies the job's pod template into the buffer, and buffer virtual pods never go through the API server defaulting that copies limits into requests.

```sh
kubectl apply -f kueue-job.yaml
```

### Results

Check the workload Kueue created for the job:

```sh
kubectl get workloads -o custom-columns='NAME:.metadata.name,QUOTA:.status.conditions[?(@.type=="QuotaReserved")].status,ADMITTED:.status.conditions[?(@.type=="Admitted")].status,CHECK:.status.admissionChecks[0].state'
```

Right after you submit, quota is reserved but the workload isn't admitted yet, and the check is `Pending`:

```console
NAME                     QUOTA   ADMITTED   CHECK
job-gpu-training-5a744   True    False      Pending
```

The job has no pods at this point. Kueue keeps it suspended and has created a `CapacityBuffer` for it instead:

```sh
kubectl get capacitybuffers -l kueue.x-k8s.io/managed=true -o custom-columns='NAME:.metadata.name,REPLICAS:.status.replicas,PROVISIONING:.status.conditions[?(@.type=="Provisioning")].reason'
```

```console
NAME                                             REPLICAS   PROVISIONING
job-gpu-training-5a744-gpu-capacity-check-main   2          RequiresNewCapacity
```

`RequiresNewCapacity` means Karpenter is launching nodes for the buffer's 2 virtual pods:

```sh
kubectl get nodeclaims -l intent=gpu-capacity-buffer
```

Once Karpenter has launched instances with room for both virtual pods, it switches the buffer to `FitsExistingCapacity`, the check becomes `Ready`, and Kueue admits the job. Karpenter doesn't wait for the nodes to register or become `Ready` before it does this. Kueue then deletes the buffer, and the job's pods schedule onto the node the buffer was holding:

```sh
kubectl get pods -l job-name=gpu-training -o wide
kubectl logs -l job-name=gpu-training
```

The pods reach `Running` and print `nvidia-smi` output. In a run in eu-west-1 with Karpenter v1.14.0, Kueue v0.21.1, and Bottlerocket, starting with no GPU nodes, Kueue admitted the job 36 seconds after it reserved quota. Karpenter launched one `g4dn.12xlarge` Spot instance for both workers. The timestamps come from the workload's and the NodeClaim's conditions:

| Time (UTC) | What happened |
|---|---|
| 22:43:46 | Kueue reserves quota and creates the buffer |
| 22:43:50 | Karpenter creates the NodeClaim |
| 22:43:52 | Karpenter launches the instance |
| 22:44:21 | The node registers |
| 22:44:22 | The check becomes `Ready` and Kueue admits the job |
| 22:44:35 | Karpenter marks the node initialized: `Ready`, with its GPUs allocatable |

Kueue holds the reserved quota during that wait, but the job has no pods, so no worker starts before Karpenter has launched capacity for every worker. `test.sh scenario5` reproduces the run, prints these timestamps, and prints the Kueue `Admitted` event, which reports the wait as "wait time since reservation".

Kueue deletes the buffer once the job's pods exist, so the buffer doesn't stay around for the job's lifetime:

```sh
kubectl get capacitybuffers -l kueue.x-k8s.io/managed=true
```

<details>
<summary>Limitations of the alpha integration</summary>

The [Kueue documentation](https://kueue.sigs.k8s.io/docs/concepts/admission_check/capacity_buffer/#limitations) lists the full set. The ones that matter most with Karpenter are:

* Karpenter reports `FitsExistingCapacity` once it has launched instances with room for every virtual pod, before those nodes register or become `Ready`. The job's pods can still wait for their nodes to finish starting. In the run above, the node was initialized 13 seconds after Kueue admitted the job.
* Karpenter updates a buffer's `Provisioning` condition only during a provisioning pass. Its CapacityBuffer controller starts a pass for each buffer every 30 seconds, and pending pods in the cluster start more, so admission can trail the launch by about 30 seconds. In the run above, the check became `Ready` 30 seconds after the instance launched. That was also 1 second after the node registered, but Karpenter doesn't wait for registration.
* Once the check is `Ready`, Kueue doesn't look at the buffers again. If a launched node fails after admission, Kueue's `waitForPodsReady` timeout (30 minutes by default) is what evicts the job. [Strict gang admission](#strict-gang-admission) covers this case.
* After Kueue deletes the buffer, nothing protects the node until the job's pods are bound to it. Set the `NodePool`'s `consolidateAfter` to cover that window. `gpu-nodepool.yaml` uses `1m`.
* Karpenter doesn't report whether missing capacity is temporarily unavailable or can't be provisioned at all. A job whose capacity never arrives waits the full `timeoutSeconds` on every attempt, and the nodes Karpenter could launch run and bill during that wait. [When Karpenter can only provide part of the capacity](#when-karpenter-can-only-provide-part-of-the-capacity) shows this.
* Kueue's `ProvisioningRequest` admission check, which does the same job for Cluster Autoscaler, doesn't work with Karpenter. Use the CapacityBuffer admission check instead. MultiKueue, elastic jobs, DRA, and PVCs aren't supported yet.

</details>

### Strict gang admission

Kueue admits the job only when Karpenter has capacity for every pod of the job. Two rules give this behavior:

* Karpenter sets a buffer to `FitsExistingCapacity` only when every replica of the buffer fits on nodes it already has. If any replica needs a new NodeClaim, or Karpenter can't schedule it at all, the buffer reports `RequiresNewCapacity`.
* Kueue marks the check `Ready` only when the buffer of every PodSet in the job reports `FitsExistingCapacity`.

The nodes Karpenter "already has" include instances that it launched but that haven't joined the cluster yet. Karpenter adds a NodeClaim to its view of the cluster as soon as the NodeClaim has a provider ID, which happens at launch. Until the node is initialized, Karpenter uses the allocatable resources it predicts for the instance type, and that prediction already lists `nvidia.com/gpu`. So `FitsExistingCapacity` means every virtual pod fits on a launched instance. It doesn't mean the nodes are `Ready` or that the device plugin has registered the GPUs.

Strict gang admission isn't atomic provisioning. Karpenter launches each NodeClaim on its own (see [kubernetes-sigs/karpenter#3138](https://github.com/kubernetes-sigs/karpenter/issues/3138)), so it can't launch all of a job's nodes or none of them. When Karpenter gets only part of the capacity, for example because a `NodePool` limit is reached or EC2 has no capacity for the remaining instance types, the following happens:

* The nodes Karpenter could launch run and bill while the job waits. The job has no pods yet, so nothing uses them.
* Karpenter has no way to tell Kueue that the rest can't be provisioned. Kueue waits the full `timeoutSeconds` on every attempt, even for a job that can never fit.
* After `timeoutSeconds`, the check goes to `Retry`. Kueue evicts the workload, releases the quota, deletes the buffer, and requeues the workload with backoff. The nodes Karpenter launched are now empty, and Karpenter consolidates them after `consolidateAfter`, unless the next attempt's buffer claims them first.

Once the check is `Ready`, Kueue doesn't check the buffers again. If a launched node fails after admission, for example because it never registers or its GPUs never become allocatable, the job is already admitted and its pods stay `Pending`. Kueue's `waitForPodsReady` is the backstop for that case. In Kueue v0.21 it's enabled by default with a 30 minute timeout, and it evicts and requeues a workload whose pods aren't ready within that time.

### When Karpenter can only provide part of the capacity

This part shows a GPU job that Karpenter can provide only part of the capacity for. `kueue-partial-capacity.yaml` adds a second GPU `NodePool`, `gpu-capacity-buffer-capped`, and its own Kueue `ResourceFlavor`, `ClusterQueue`, `LocalQueue`, `AdmissionCheck`, and `CapacityBufferConfig`. The objects from the first part of this scenario don't change. The `NodePool`'s `limits` allow 1 GPU in total, and its requirements allow only single-GPU `g` instances:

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

A `NodePool` limit is the simplest way to make Karpenter provide only part of a job's capacity on demand. It caps the cost of the demonstration at one small GPU instance. The `CapacityBufferConfig` uses a 120 second timeout and a 30 second backoff, so the whole cycle takes a few minutes:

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

`kueue-job-partial.yaml` is a 2-worker Job with 1 GPU per worker, submitted to `gpu-capped-queue`. The `ClusterQueue` has quota for both workers, so only the capacity check holds the job. The capped `NodePool` uses the `EC2NodeClass` from `gpu-nodepool.yaml`, so apply that file first if you cleaned it up:

```sh
kubectl apply -f gpu-nodepool.yaml
kubectl apply -f kueue-partial-capacity.yaml
kubectl apply -f kueue-job-partial.yaml
```

Check the workload, the buffer, and the NodeClaims:

```sh
kubectl get workloads -o custom-columns='NAME:.metadata.name,QUOTA:.status.conditions[?(@.type=="QuotaReserved")].status,ADMITTED:.status.conditions[?(@.type=="Admitted")].status,EVICTED:.status.conditions[?(@.type=="Evicted")].reason,CHECK:.status.admissionChecks[0].state,REQUEUE_AT:.status.requeueState.requeueAt'
kubectl get capacitybuffers -l kueue.x-k8s.io/managed=true -o custom-columns='NAME:.metadata.name,REPLICAS:.status.replicas,PROVISIONING:.status.conditions[?(@.type=="Provisioning")].reason'
kubectl get nodeclaims -l intent=gpu-capacity-buffer-capped
```

A few seconds after Karpenter launches the first node, the output looks like this. Kueue reserved quota and created a buffer with 2 replicas, and Karpenter launched one `g4dn.xlarge`:

```console
NAME                             QUOTA   ADMITTED   EVICTED   CHECK     REQUEUE_AT
job-gpu-training-partial-7d261   True    False      <none>    Pending   <none>
NAME                                                            REPLICAS   PROVISIONING
job-gpu-training-partial-7d261-gpu-capped-capacity-check-main   2          RequiresNewCapacity
NAME                               TYPE          CAPACITY   ZONE         NODE   READY     AGE
gpu-capacity-buffer-capped-9994f   g4dn.xlarge   spot       eu-west-1a          Unknown   8s
```

Karpenter can't launch a node for the second virtual pod. Its logs show the `NodePool` limit as the reason:

```console
all available instance types exceed limits for nodepool (NodePool=gpu-capacity-buffer-capped)
```

The buffer stays at `RequiresNewCapacity`, so the check stays `Pending` and the Job has no pods. When `timeoutSeconds` passes, the check goes to `Retry` and Kueue evicts the workload. The workload has no quota and no buffer, and it waits for its backoff to end. Kueue resets the check to `Pending` as part of the eviction, so the `Retry` state shows up in the workload's events rather than in its status. The node Karpenter launched is still there, now holding nothing:

```console
NAME                             QUOTA   ADMITTED   EVICTED          CHECK     REQUEUE_AT
job-gpu-training-partial-7d261   False   False      AdmissionCheck   Pending   2026-12-10T22:35:57Z
NAME   REPLICAS   PROVISIONING
NAME                               TYPE          CAPACITY   ZONE         NODE                                       READY   AGE
gpu-capacity-buffer-capped-9994f   g4dn.xlarge   spot       eu-west-1a   ip-10-0-15-93.eu-west-1.compute.internal   True    96s
```

The workload's events show the whole cycle:

```sh
kubectl get events --field-selector involvedObject.name=<workload name> --sort-by=.metadata.creationTimestamp -o custom-columns='TIME:.metadata.creationTimestamp,REASON:.reason,MESSAGE:.message'
```

```console
TIME                   REASON                       MESSAGE
2026-12-10T22:33:27Z   QuotaReserved                Quota reserved in ClusterQueue gpu-capped-cluster-queue, wait time since queued was 1s
2026-12-10T22:33:27Z   CapacityBufferCreated        Created CapacityBuffer: "job-gpu-training-partial-7d261-gpu-capped-capacity-check-main"
2026-12-10T22:33:27Z   UpdatedAdmissionCheck        Admission check gpu-capped-capacity-check updated state to Pending with message: waiting for CapacityBuffers to fit existing capacity
2026-12-10T22:35:27Z   UpdatedAdmissionCheck        Admission check gpu-capped-capacity-check updated state to Retry with message: CapacityBuffers did not fit existing capacity within 120s
2026-12-10T22:35:27Z   EvictedDueToAdmissionCheck   Evicted due to AdmissionCheck in Retry state: "gpu-capped-capacity-check" (CapacityBuffers did not fit existing capacity within 120s)
2026-12-10T22:35:57Z   QuotaReserved                Quota reserved in ClusterQueue gpu-capped-cluster-queue, wait time since queued was 0s
2026-12-10T22:35:57Z   CapacityBufferCreated        Created CapacityBuffer: "job-gpu-training-partial-7d261-gpu-capped-capacity-check-main"
2026-12-10T22:35:57Z   UpdatedAdmissionCheck        Admission check gpu-capped-capacity-check updated state to Pending with message: waiting for CapacityBuffers to fit existing capacity
```

In this run (eu-west-1, Karpenter v1.14.0, Kueue v0.21.1, Bottlerocket), Kueue evicted the workload 120 seconds after it reserved quota and reserved quota again 30 seconds later. Karpenter created the NodeClaim 35 seconds after the quota reservation, because the test creates the `NodePool` just before the job and Karpenter skips a new `NodePool` until it's ready. The node was initialized, with its GPU allocatable, 73 seconds after the quota reservation, and it sat idle until the end of the test. On the second attempt, Kueue's new buffer reported `RequiresNewCapacity` again, so the job keeps cycling through timeout and backoff until you delete it or raise the limit. `./test.sh scenario5-partial` reproduces this run, prints this output and these timestamps, and fails if Kueue ever admits the job or creates its pods.

### Cleanup Scenario 5

```sh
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
8. Quota isn't capacity. With Kueue's CapacityBuffer admission check, Kueue creates a buffer for each job and starts the job only after Karpenter reports the buffer fits. Admission is strict gang: no worker starts until Karpenter has launched capacity for every worker. Provisioning isn't atomic, so nodes Karpenter could launch run and bill while a job that can't fully fit waits, and `timeoutSeconds` releases the quota and the buffer when the rest never arrives.
9. This is alpha and not supported on EKS Auto Mode. Treat it as a pattern to evaluate, not yet a default for production, without validating your alpha-API risk tolerance.

## Full Cleanup

```sh
kubectl delete -f . --ignore-not-found=true
```
