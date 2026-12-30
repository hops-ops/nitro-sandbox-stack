# Tests

## Unit Tests (test-render)

Validates composition logic without deploying resources.

```bash
make render
make validate
make test
```

## E2E Tests (e2etest-nitro)

Creates an EKS 1.36 cluster with OSS Karpenter, installs NitroSandboxStack, and
proves an `isolated-sandbox` pod boots in its own guest kernel. The verification
Job creates the probe pod first so Karpenter provisions a `hops-nitro` node with
Nitro Enclaves enabled. The Job fails if no `hops-nitro` NodeClaim exists 10
minutes after the probe pod is created, if the host kernel is older than 6.18.51,
or if the guest kernel (`uname -r`) matches the host node kernel. Before it
exits, the Job prints its own pod, the probe, events, NodePool and NodeClaim
status, and Karpenter controller logs, and saves that report in a ConfigMap.

```bash
make e2e
```
