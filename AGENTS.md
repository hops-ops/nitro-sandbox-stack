# AGENTS

- Avoid Upbound-hosted configuration packages (paid-account restrictions). Favor crossplane-contrib packages.
- Target Crossplane 2+: do not set deletionPolicy on managed resources; use managementPolicies and defaults.
- Nitro Sandboxes require Kubernetes 1.36 or later, Amazon Linux 2023 kernel 6.18.51 or newer, and Nitro Enclaves enabled on the parent instance.
- Use Karpenter `EC2NodeClass.spec.enclaveOptions.enabled`. Do not enable nested virtualization on sandbox nodes; Nitro Sandboxes and nested virtualization cannot share an instance.
- `taints` and `startupTaints` must not reuse the same key and effect. Karpenter 1.15 rejects that NodePool.
- EKS Auto Mode is out of scope. This stack targets self-managed OSS Karpenter.
