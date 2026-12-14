# Karpenter Blueprint: Select and share NVIDIA GPUs with Dynamic Resource Allocation

## Purpose

With the NVIDIA device plugin, a pod asks for GPUs as a count, such as `nvidia.com/gpu: 1`, and gets a whole GPU. [Dynamic Resource Allocation (DRA)](https://kubernetes.io/docs/concepts/scheduling-eviction/dynamic-resource-allocation/) lets a pod describe the GPU it needs in a `ResourceClaim`, and lets several pods share one GPU. Karpenter knows which GPUs each EC2 instance type has, so it evaluates a pending pod's claim and launches an instance that satisfies it, before any GPU node exists.

This blueprint has three scenarios:

| Scenario | What it shows | Runs on |
| --- | --- | --- |
| [1. Describe the GPU you need](#scenario-1-describe-the-gpu-you-need) | A claim states GPU requirements, and Karpenter launches the cheapest instance type that meets them | Karpenter and EKS Auto Mode |
| [2. Share one GPU between pods](#scenario-2-share-one-gpu-between-pods) | Several pods use one GPU through one shared claim | Karpenter and EKS Auto Mode |
| [3. Scale GPU sharing with consumable shares](#scenario-3-scale-gpu-sharing-with-consumable-shares) | Each pod takes a share of a GPU, and Karpenter adds GPUs as replicas grow | Karpenter (self-managed) only |

## Requirements

* An Amazon EKS cluster with Karpenter v1.15.0 or later. You can use the blueprint we've used to test this pattern at the `cluster` folder in the root of this repository.
* Kubernetes 1.34 or later for scenarios 1 and 2, and 1.36 or later for scenario 3. The cluster template in this repository uses 1.36.
* [Helm](https://helm.sh/docs/intro/install/), to install the NVIDIA DRA driver.
* For EKS Auto Mode: a cluster on Kubernetes 1.36 or later, which [DRA on EKS Auto Mode](https://docs.aws.amazon.com/eks/latest/userguide/device-management.html#dra-auto-mode) needs. You can use the template at the `cluster/automode` folder. See [EKS Auto Mode](#eks-auto-mode) for its setup.

**NOTE:** Karpenter's support for the NVIDIA DRA driver is alpha, and the API may change in future versions.

## Set up Karpenter

### Turn on Karpenter's NVIDIA DRA support

Karpenter's NVIDIA DRA support is behind the `draNVIDIAGPU` AWS feature gate:

```sh
helm registry logout public.ecr.aws
helm upgrade karpenter oci://public.ecr.aws/karpenter/karpenter \
  --namespace karpenter \
  --reuse-values \
  --set "settings.awsFeatureGates.draNVIDIAGPU=true"
```

This gate only covers the NVIDIA GPU driver. `settings.enableDRA=true` would also turn on support for the EFA DRA driver, which this blueprint doesn't install, and Karpenter would then launch nodes for EFA claims that no driver can serve.

Verify the gate is on:

```sh
kubectl -n karpenter get deployment karpenter -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="AWS_FEATURE_GATES")].value}'
```

You should see `DRANVIDIAGPU=true` in the output.

### Install the NVIDIA DRA driver

The [NVIDIA DRA driver](https://github.com/kubernetes-sigs/dra-driver-nvidia-gpu) runs on each GPU node and publishes the node's GPUs and their attributes as `ResourceSlice` objects. The scheduler allocates claims from those slices. Install it with the values in `dra-driver-values.yaml`:

```sh
helm install dra-driver-nvidia-gpu oci://registry.k8s.io/dra-driver-nvidia/charts/dra-driver-nvidia-gpu \
  --version 0.5.1 \
  --namespace dra-driver-nvidia-gpu \
  --create-namespace \
  -f dra-driver-values.yaml
```

| Value | Why |
| --- | --- |
| `gpuResourcesEnabledOverride: true` | Required for GPU allocation through the `gpu.nvidia.com` DeviceClass |
| `resources.computeDomains.enabled: false` | Karpenter doesn't provision for ComputeDomains |
| `kubeletPlugin.nodeSelector` and `tolerations` | Run the driver only on the NodePool's nodes, as explained below |

The chart creates the `gpu.nvidia.com` DeviceClass that the claims in this blueprint reference:

```sh
kubectl get deviceclass
```

```
NAME                  AGE
gpu.nvidia.com        1s
mig.nvidia.com        1s
vfio.gpu.nvidia.com   1s
```

> **NOTE**: A DRA driver and a device plugin must never manage the same GPU, because each hands out the GPU without knowing about the other. If you've run the [nvidia-gpu-workload](../nvidia-gpu-workload/) blueprint, its device plugin is still installed. The NodePool below labels its nodes `device-manager: dra` and adds a `device-manager=dra:NoSchedule` taint. The driver only runs on nodes with that label, and device plugins, which don't tolerate the taint, stay off them.

### Create the EC2NodeClass and NodePool

If you're using the Terraform template provided in this repo, set your cluster-specific values with:

```sh
export CLUSTER_NAME=$(terraform -chdir="../../cluster/terraform" output -raw cluster_name)
export KARPENTER_NODE_IAM_ROLE_NAME=$(terraform -chdir="../../cluster/terraform" output -raw node_instance_role_name)
```

> ***NOTE***: If you're not using Terraform, you need to get those values manually. `CLUSTER_NAME` is the name of your EKS cluster (not the ARN). Karpenter auto-generates the [instance profile](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_use_switch-role-ec2_instance-profiles) in your `EC2NodeClass` given the role that you specify in [spec.role](https://karpenter.sh/docs/concepts/nodeclasses/) with the placeholder `KARPENTER_NODE_IAM_ROLE_NAME`.

Apply the `EC2NodeClass` and the `NodePool`:

```sh
sed -e "s|<<CLUSTER_NAME>>|$CLUSTER_NAME|g" \
    -e "s|<<KARPENTER_NODE_IAM_ROLE_NAME>>|$KARPENTER_NODE_IAM_ROLE_NAME|g" \
    gpu-dra-nodeclass.yaml | kubectl apply -f -
kubectl apply -f gpu-dra-nodepool.yaml
```

The `EC2NodeClass` uses the `al2023@latest` alias, which resolves to the NVIDIA AMI for GPU instance types. That AMI sets the `nvidia.com/gpu.present` label the driver needs. The `NodePool` doesn't name any instance type. It allows on-demand and Spot NVIDIA instances in the `g` category with one GPU each, and the claims decide which GPU a pod gets:

```yaml
      requirements:
        - key: karpenter.sh/capacity-type
          operator: In
          values: ["on-demand", "spot"]
        - key: karpenter.k8s.aws/instance-category
          operator: In
          values: ["g"]
        - key: karpenter.k8s.aws/instance-gpu-manufacturer
          operator: In
          values: ["nvidia"]
        - key: karpenter.k8s.aws/instance-gpu-count
          operator: In
          values: ["1"]
```

Single-GPU instances keep scenario 3 simple: Karpenter adds GPUs one at a time. With multi-GPU types allowed, Karpenter can pick a 4-GPU instance as the cheapest way to get 2 GPUs, and leave the other 2 idle.

### EKS Auto Mode

EKS Auto Mode includes the NVIDIA DRA driver, so skip the steps above. Create the GPU `NodePool` and the `gpu.nvidia.com` DeviceClass that the claims reference:

```sh
kubectl apply -f gpu-dra-nodepool-automode.yaml
kubectl apply -f deviceclass.yaml
```

A DeviceClass names a category of devices and the expression that selects them. The `deviceclass.yaml` in this blueprint matches the one the NVIDIA DRA driver chart creates, so the claims work the same way on both platforms. Scenarios 1 and 2 run as written on EKS Auto Mode.

## Scenario 1: Describe the GPU you need

Let's suppose you run an inference service whose model needs a GPU with at least 20 GiB of memory and CUDA compute capability 8.6 or later. Any GPU that meets those two requirements works, and you'd like the cheapest one that's available. With the device plugin, you'd pick a GPU model yourself, for example with a `karpenter.k8s.aws/instance-gpu-name: a10g` node selector, and update it when a newer or cheaper GPU fits better.

With DRA, the claim states the requirements instead of the model:

```yaml
apiVersion: resource.k8s.io/v1
kind: ResourceClaimTemplate
metadata:
  name: gpu-requirements
spec:
  spec:
    devices:
      requests:
      - name: gpu
        exactly:
          deviceClassName: gpu.nvidia.com
          count: 1
          selectors:
          - cel:
              expression: |-
                device.attributes["gpu.nvidia.com"].cudaComputeCapability.compareTo(semver("8.6.0")) >= 0 &&
                device.capacity["gpu.nvidia.com"].memory.compareTo(quantity("20Gi")) >= 0
```

The pod in `workload.yaml` references the template in `spec.resourceClaims`, and its container lists the claim in `resources.claims`:

```yaml
  resourceClaims:
  - name: gpu
    resourceClaimTemplateName: gpu-requirements
  containers:
  - name: gpu-demo
    ...
    resources:
      claims:
      - name: gpu
```

Deploy both:

```sh
kubectl apply -f claim-gpu-requirements.yaml
kubectl apply -f workload.yaml
```

### Results

Karpenter evaluates the claim against the GPUs of every instance type the `NodePool` allows. The NodeClaim lists the instance types that meet the claim, and Karpenter launches the cheapest of them:

```sh
kubectl get nodeclaims -l karpenter.sh/nodepool=gpu-dra -o jsonpath='{range .items[*]}{.metadata.labels.node\.kubernetes\.io/instance-type}{"\n"}{.spec.requirements[?(@.key=="node.kubernetes.io/instance-type")].values}{"\n"}{end}'
```

```
g5.2xlarge
["g5.2xlarge","g5.4xlarge","g5.xlarge"]
```

The first line is the instance type Karpenter launched, and the second is the list it chose from. The result depends on the GPUs offered in your region and on available capacity:

* In eu-west-1, only `g5` instances (NVIDIA A10G) meet the claim. In the run above, EC2 had no `g5.xlarge` capacity, so Karpenter launched the next option, a `g5.2xlarge`.
* In us-east-1, where `g6` instances (NVIDIA L4) are offered too, the same claim got a `g6.xlarge`.

The claim stays the same in both cases.

Check which GPU the pod got:

```sh
kubectl logs gpu-dra-demo
```

```
NVIDIA A10G, 23028 MiB, 8.6
```

The NVIDIA DRA driver publishes each GPU's attributes in a `ResourceSlice`, and a claim's selectors match against them. To see what you can select on, describe the slice on a GPU node:

```sh
kubectl describe resourceslice
```

```
Spec:
  Devices:
    Attributes:
      Architecture:
        String:  Ampere
      Cuda Compute Capability:
        Version:  8.6.0
      Product Name:
        String:  NVIDIA A10G
      ...
    Capacity:
      Memory:
        Value:  23028Mi
```

The driver reports an NVIDIA A10G with 23028 MiB of memory, slightly less than its nominal 24 GiB. A `24Gi` memory requirement would rule it out, so check the reported capacity before you set a threshold. Karpenter can only evaluate attributes it knows before a node launches; see the [Karpenter DRA documentation](https://karpenter.sh/docs/tasks/dra/#supported-attributes-by-driver) for the list.

If you need one exact GPU model, select on the product name instead:

```yaml
          selectors:
          - cel:
              expression: device.attributes["gpu.nvidia.com"].productName == "NVIDIA A10G"
```

Remove the scenario's pod and claim template:

```sh
kubectl delete -f workload.yaml -f claim-gpu-requirements.yaml
```

## Scenario 2: Share one GPU between pods

Let's suppose you run several small inference models, or notebooks, that each use a fraction of a GPU. With the device plugin, each pod takes a whole GPU. With DRA, several pods can reference one `ResourceClaim`, and all of them get the GPU allocated to that claim.

`shared-claim.yaml` creates one `ResourceClaim` and a Deployment whose pods reference it by name with `resourceClaimName`, instead of a template:

```yaml
apiVersion: resource.k8s.io/v1
kind: ResourceClaim
metadata:
  name: shared-gpu
spec:
  devices:
    requests:
    - name: gpu
      exactly:
        deviceClassName: gpu.nvidia.com
        count: 1
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: shared-gpu-inference
spec:
  replicas: 4
  template:
    spec:
      resourceClaims:
      - name: gpu
        resourceClaimName: shared-gpu
      ...
```

```sh
kubectl apply -f shared-claim.yaml
```

### Results

Karpenter launches one GPU node for the claim. Each pod prints the UUID of the GPU it sees:

```sh
kubectl logs -l app=shared-gpu-inference --prefix
```

All 4 pods report the same GPU. Scale the Deployment to 8 replicas:

```sh
kubectl scale deployment shared-gpu-inference --replicas=8
kubectl logs -l app=shared-gpu-inference --prefix
```

The new pods start on the same node, and all 8 report the same GPU UUID. The claim lists every pod that uses it:

```sh
kubectl get resourceclaim shared-gpu -o jsonpath='{.status.reservedFor[*].name}'
```

Keep these behaviors in mind:

* One claim is one GPU on one node. Scaling the Deployment adds pods to that GPU and never adds another GPU. To use more GPUs, create more claims and split the pods between them.
* The pods aren't isolated from each other. They share the GPU's memory and compute, so size the group for what your models need together.

Remove the scenario's objects:

```sh
kubectl delete -f shared-claim.yaml
```

## Scenario 3: Scale GPU sharing with consumable shares

> **NOTE**: This scenario applies to Karpenter (self-managed) only, and needs Kubernetes 1.36 or later.

Scenario 2 shares one GPU between a fixed group of pods. With consumable shares, the NVIDIA DRA driver splits each GPU into a number of shares, each pod gets its own claim, and each claim takes one share. Karpenter counts the shares when it provisions, so it launches only as many GPUs as the pods' shares need, and adds a GPU when the shares run out.

Remove the node from the previous scenarios first, so every GPU node that Karpenter launches from here publishes shares:

```sh
kubectl delete nodeclaims -l karpenter.sh/nodepool=gpu-dra
```

Turn on consumable shares in the driver. `dra-driver-values-shares.yaml` splits each GPU into 4 shares:

```yaml
consumableShares: "4"
featureGates:
  ConsumableShares: true
```

```sh
helm upgrade dra-driver-nvidia-gpu oci://registry.k8s.io/dra-driver-nvidia/charts/dra-driver-nvidia-gpu \
  --version 0.5.1 \
  --namespace dra-driver-nvidia-gpu \
  -f dra-driver-values.yaml \
  -f dra-driver-values-shares.yaml
```

Karpenter can't read the driver's configuration, so set the same number of shares on the `EC2NodeClass`:

```sh
kubectl annotate ec2nodeclass gpu-dra karpenter.k8s.aws/nvidia-consumable-capacity=4
```

`consumable-shares.yaml` creates a `ResourceClaimTemplate` with a plain GPU request, and a Deployment with 8 replicas. Each pod gets its own claim from the template, and a claim that doesn't request any capacity takes one share:

```yaml
apiVersion: resource.k8s.io/v1
kind: ResourceClaimTemplate
metadata:
  name: gpu-share
spec:
  spec:
    devices:
      requests:
      - name: gpu
        exactly:
          deviceClassName: gpu.nvidia.com
```

```sh
kubectl apply -f consumable-shares.yaml
```

### Results

With 4 shares per GPU, the 8 pods need 2 GPUs, and Karpenter launches 2 single-GPU nodes:

```sh
kubectl get nodeclaims -l karpenter.sh/nodepool=gpu-dra
```

Each claim consumed one share, and 4 pods report each of the 2 GPU UUIDs:

```sh
kubectl get resourceclaims -o custom-columns='CLAIM:.metadata.name,DEVICE:.status.allocation.devices.results[0].device,SHARES:.status.allocation.devices.results[0].consumedCapacity.shares'
kubectl logs -l app=shares-inference --prefix
```

Without sharing, the same 8 replicas would need 8 GPUs.

Once sharing is on, every claim on these nodes that doesn't request capacity takes one share, including the claim from scenario 1. To give a workload a whole GPU, request all 4 shares, as `whole-gpu.yaml` does:

```yaml
        exactly:
          deviceClassName: gpu.nvidia.com
          capacity:
            requests:
              shares: "4"
```

```sh
kubectl apply -f whole-gpu.yaml
```

Both shared GPUs are full, so Karpenter launches a third node for the pod. Its claim consumes all 4 shares, so no shared pod lands on that GPU.

Shares only affect scheduling. They don't limit how much GPU memory or compute a pod uses.

Remove the scenario's objects:

```sh
kubectl delete -f whole-gpu.yaml -f consumable-shares.yaml
```

## Run the tests

`test.sh` runs the three scenarios and checks their results:

* Scenario 1: the pod's GPU has CUDA compute capability 8.6 or later and at least 20 GiB of memory. On Karpenter, it also checks that no device plugin runs on the DRA node.
* Scenario 2: 8 pods report the same GPU through one claim.
* Scenario 3: 8 pods share 2 GPUs with one share each, and the whole-GPU claim gets all 4 shares of a GPU no other pod uses.

On Karpenter, it needs the feature gate and the driver from [Set up Karpenter](#set-up-karpenter). Scenario 3 turns on consumable shares in the driver and turns them off again when it finishes. On EKS Auto Mode, it creates the `NodePool` and the DeviceClass itself, and skips scenario 3.

```sh
./test.sh             # all scenarios
./test.sh scenario2   # one scenario
```

## Clean-up

```sh
kubectl delete -f whole-gpu.yaml -f consumable-shares.yaml -f shared-claim.yaml -f workload.yaml -f claim-gpu-requirements.yaml --ignore-not-found
kubectl delete -f gpu-dra-nodepool.yaml
kubectl delete ec2nodeclass gpu-dra
helm uninstall dra-driver-nvidia-gpu --namespace dra-driver-nvidia-gpu
kubectl delete crd computedomaincliques.resource.nvidia.com computedomains.resource.nvidia.com
kubectl delete namespace dra-driver-nvidia-gpu
```

To turn off Karpenter's NVIDIA DRA support again, run the `helm upgrade` from [Turn on Karpenter's NVIDIA DRA support](#turn-on-karpenters-nvidia-dra-support) with `settings.awsFeatureGates.draNVIDIAGPU=false`.

On EKS Auto Mode:

```sh
kubectl delete -f shared-claim.yaml -f workload.yaml -f claim-gpu-requirements.yaml --ignore-not-found
kubectl delete -f gpu-dra-nodepool-automode.yaml
kubectl delete -f deviceclass.yaml
```

## References

* Karpenter docs: [Dynamic Resource Allocation](https://karpenter.sh/docs/tasks/dra/)
* EKS user guide: [Manage hardware devices on Amazon EKS](https://docs.aws.amazon.com/eks/latest/userguide/device-management.html)
* NVIDIA DRA driver: [Consumable capacity](https://dra-driver-nvidia-gpu.sigs.k8s.io/docs/guides/gpu-allocation/consumable-capacity/)
* Kubernetes docs: [Dynamic Resource Allocation](https://kubernetes.io/docs/concepts/scheduling-eviction/dynamic-resource-allocation/)
