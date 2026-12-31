# nitro-sandbox-stack

Installs AWS Nitro Sandbox RuntimeClasses and provisions Karpenter nodes with
Nitro Enclaves enabled on self-managed EKS.

**API group:** `hops.ops.com.ai`

Nitro Sandboxes require Kubernetes **1.36 or later**. `hops-ops/aws-platform`
defaults `spec.cluster.version` to `1.35`, and `hops-ops/aws-eks-cluster`
examples use `1.35`. Production clusters on those defaults need an upgrade
before this stack can run sandboxed pods.

## What it creates

| Resource | Purpose |
|---|---|
| Namespace `nitro-sandbox-system` | Startup-taint remover |
| RuntimeClass `isolated-sandbox` | Auto Mode name; 256Mi memory overhead |
| RuntimeClass `confidential-sandbox` | Created unless `runtimeClasses.confidential` is false; 512Mi overhead |
| Karpenter `EC2NodeClass` | `enclaveOptions.enabled: true` and the node bootstrap script |
| Karpenter `NodePool` | Graviton Nitro families by default |

The stack starts from the EKS-optimized Amazon Linux 2023 AMI alias
`al2023@latest`. AWS does not publish a Karpenter AMI alias for the
pod-isolation image, and the published EKS AMIs leave `enable_pod_isolation`
false. Node userData follows the AWS install steps and the
`amazon-eks-ami` `install-pod-isolation` provisioner:

- require Amazon Linux kernel 6.18.51 or newer
- reserve the sandbox memory pool with `nitro_enclaves.mempool=95%-1G`
- download and signature-verify the AWS Nitro Sandboxes runtime
- download the matched guest EIF and disk image and check the published SHA-256
- install Firecracker and jailer v1.19.0
- write the nodeadm drop-in before `nodeadm-run`, then re-run nodeadm after the runtime install so containerd loads the `isolated-sandbox` handler and kubelet uses the `cri-proxy` socket

## Prerequisites

1. Crossplane with `provider-kubernetes`.
2. A cluster on Kubernetes 1.36 or later.
3. Self-managed OSS Karpenter with `EC2NodeClass.spec.enclaveOptions`.
   `hops-ops/aws-eks-cluster` installs Karpenter 1.15.5. EKS Auto Mode is not
   supported by this stack.
4. [`aws-eks-cluster`](https://github.com/hops-ops/aws-eks-cluster) selects
   subnets by ID and does not apply the `karpenter.sh/discovery` tag. Set
   `spec.karpenter.subnetSelectorTerms` to those subnet IDs. Security groups
   default to `aws:eks:cluster-name=<clusterName>`, which that stack applies
   to the cluster security group. Override
   `spec.karpenter.securityGroupSelectorTerms` when the cluster uses a
   different tag.

## Usage

```yaml
apiVersion: hops.ops.com.ai/v1alpha1
kind: NitroSandboxStack
metadata:
  name: nitro
  namespace: default
spec:
  clusterName: my-cluster
  kubernetesVersion: "1.36"
  karpenter:
    role: my-cluster-node
```

Workloads opt in with `runtimeClassName: isolated-sandbox`. The RuntimeClass
selects nodes labeled `eks.amazonaws.com/nitro-sandbox=true` and tolerates the
permanent taint `nitro.hops.ops.com.ai/enabled=true:NoSchedule`.

The NodePool also sets the startup taint
`nitro.hops.ops.com.ai/enabled-not-ready=true:NoSchedule`. Karpenter rejects a
NodePool that repeats the same taint key and effect in both `taints` and
`startupTaints`. A DaemonSet removes the startup taint after the CRI proxy
socket exists.

Default nodes are Graviton (`arm64`, families `c7g`, `m7g`, `r7g`, `c8g`,
`m8g`, at least 4 vCPU). Set `karpenter.architecture: amd64` to use Intel
families instead. Any supported Nitro family can be selected with
`karpenter.instanceFamilies`.

## Sandbox sizing

A Nitro Sandbox is sized from the pod's resource requests, not its limits.
The vCPU count is the CPU request rounded up to a whole vCPU, and memory is
the memory request plus the RuntimeClass overhead. A pod cannot use more CPU
or memory than it requests. On instance types with two threads per core, the
runtime rounds each sandbox up to whole cores.

A node caps both the number of sandboxes and the total sandbox vCPUs at 5
times the node's vCPU count. Node memory is usually the tighter limit because
the sandbox memory pool reserves `95%-1G` of node memory.

## Spec reference

| Field | Default | Description |
|---|---|---|
| `clusterName` | required | Target cluster; default ProviderConfig name |
| `kubernetesVersion` | `1.36` | Guest image minor version. 1.36 or 1.37 |
| `kubernetesPatch` | `1.36.5` | Guest image patch version |
| `guestReleaseDate` | `2026-11-06` | Published guest image release date |
| `firecrackerVersion` | `v1.19.0` | Firecracker release, minimum v1.18.0 |
| `runtimeClasses.confidential` | `true` | Create `confidential-sandbox` |
| `karpenter.role` | required | EC2NodeClass IAM node role |
| `karpenter.architecture` | `arm64` | Node architecture |
| `karpenter.minCPU` | `4` | Minimum instance vCPU count |

## Status

```yaml
status:
  ready: true
  namespace: nitro-sandbox-system
  nodePoolName: hops-nitro
  nodeClassName: hops-nitro-sandbox
  runtimeClassName: isolated-sandbox
  kubernetesVersion: "1.36"
  kubernetesPatch: "1.36.5"
  architecture: arm64
```

## Development

```bash
make render
make validate
make test
```

## E2E

CI creates a real EKS 1.36 cluster with [`aws-eks-cluster`](https://github.com/hops-ops/aws-eks-cluster)
`v0.10.1` and self-managed OSS Karpenter, applies NitroSandboxStack, and waits
for a verification Job. That Job:

1. Starts a pod with `runtimeClassName: isolated-sandbox` and CPU and memory
   requests. The pending pod is what asks Karpenter to provision a node from
   NodePool `hops-nitro` with Nitro Enclaves enabled.
2. Requires the pod to run on that node.
3. Requires the host kernel to be 6.18.51 or newer.
4. Reads the guest `uname -r` from the running sandbox, using container logs or `kubectl exec`, and compares it to the host node's `status.nodeInfo.kernelVersion`.

The test fails if the pod never schedules, if Karpenter does not create the
node, or if the guest kernel matches the host kernel.

The `hops-github-actions` role session lasts 2 hours, so the e2e test and
ordered cleanup are capped to finish inside that window. A leftover-cleanup
job then re-assumes the role and deletes any remaining `e2e-nitro-<digits>`
clusters and nodes, skipping a cluster whose workflow run is still in progress.

```bash
make e2e
```

## License

Apache-2.0
