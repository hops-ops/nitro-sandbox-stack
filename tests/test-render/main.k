import models.io.upbound.dev.meta.v1alpha1 as metav1alpha1

# ==============================================================================
# Unit tests for NitroSandboxStack XRD
# ==============================================================================
_items = [
    # ==========================================================================
    # Test 1: minimal claim composes enclave-enabled nodes and isolated-sandbox.
    # ==========================================================================
    metav1alpha1.CompositionTest {
        metadata.name = "minimal-renders-nitro-nodes"
        spec = {
            compositionPath = "apis/nitrosandboxstacks/composition.yaml"
            xrdPath = "apis/nitrosandboxstacks/definition.yaml"
            timeoutSeconds = 60
            validate = False
            xr = {
                apiVersion = "hops.ops.com.ai/v1alpha1"
                kind = "NitroSandboxStack"
                metadata.name = "nitro"
                spec = {
                    clusterName = "my-cluster"
                    karpenter.role = "my-cluster-node"
                }
            }
            assertResources = [
                {
                    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
                    kind = "Object"
                    metadata.name = "nitro-ec2nodeclass"
                    spec.forProvider.manifest = {
                        kind = "EC2NodeClass"
                        metadata.name = "hops-nitro-sandbox"
                        spec = {
                            role = "my-cluster-node"
                            enclaveOptions.enabled = True
                            securityGroupSelectorTerms = [
                                {
                                    tags = {
                                        "aws:eks:cluster-name" = "my-cluster"
                                    }
                                }
                            ]
                            subnetSelectorTerms = [
                                {
                                    tags = {
                                        "karpenter.sh/discovery" = "my-cluster"
                                    }
                                }
                            ]
                        }
                    }
                }
                {
                    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
                    kind = "Object"
                    metadata.name = "nitro-nodepool"
                    spec.forProvider.manifest = {
                        kind = "NodePool"
                        metadata.name = "hops-nitro"
                        spec.template = {
                            metadata.labels = {
                                "nitro.hops.ops.com.ai/enabled" = "true"
                                "eks.amazonaws.com/nitro-sandbox" = "true"
                            }
                            spec.taints = [
                                {
                                    key = "nitro.hops.ops.com.ai/enabled"
                                    value = "true"
                                    effect = "NoSchedule"
                                }
                            ]
                            spec.startupTaints = [
                                {
                                    key = "nitro.hops.ops.com.ai/enabled-not-ready"
                                    value = "true"
                                    effect = "NoSchedule"
                                }
                            ]
                        }
                    }
                }
                {
                    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
                    kind = "Object"
                    metadata.name = "nitro-runtimeclass-isolated-sandbox"
                    spec.forProvider.manifest = {
                        kind = "RuntimeClass"
                        metadata.name = "isolated-sandbox"
                        handler = "isolated-sandbox"
                        overhead.podFixed.memory = "256Mi"
                        scheduling = {
                            nodeSelector = {
                                "eks.amazonaws.com/nitro-sandbox" = "true"
                                "nitro.hops.ops.com.ai/enabled" = "true"
                            }
                            tolerations = [
                                {
                                    key = "nitro.hops.ops.com.ai/enabled"
                                    operator = "Equal"
                                    value = "true"
                                    effect = "NoSchedule"
                                }
                            ]
                        }
                    }
                }
                {
                    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
                    kind = "Object"
                    metadata.name = "nitro-runtimeclass-confidential-sandbox"
                    spec.forProvider.manifest = {
                        metadata.name = "confidential-sandbox"
                        handler = "confidential-sandbox"
                        overhead.podFixed.memory = "512Mi"
                    }
                }
            ]
        }
    }
    # ==========================================================================
    # Test 2: default requirements select Graviton families and at least 4 vCPU.
    # ==========================================================================
    metav1alpha1.CompositionTest {
        metadata.name = "default-graviton-requirements"
        spec = {
            compositionPath = "apis/nitrosandboxstacks/composition.yaml"
            xrdPath = "apis/nitrosandboxstacks/definition.yaml"
            timeoutSeconds = 60
            validate = False
            xrPath = "examples/nitrosandboxstacks/standard.yaml"
            assertResources = [
                {
                    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
                    kind = "Object"
                    metadata.name = "nitro-nodepool"
                    spec.forProvider.manifest.spec.template.spec.requirements = [
                        {key = "kubernetes.io/arch", operator = "In", values = ["arm64"]}
                        {key = "kubernetes.io/os", operator = "In", values = ["linux"]}
                        {key = "karpenter.sh/capacity-type", operator = "In", values = ["on-demand"]}
                        {key = "karpenter.k8s.aws/instance-family", operator = "In", values = ["c7g", "m7g", "r7g", "c8g", "m8g"]}
                        {key = "karpenter.k8s.aws/instance-cpu", operator = "Gte", values = ["4"]}
                        {key = "karpenter.k8s.aws/instance-size", operator = "NotIn", values = ["metal", "metal-24xl", "metal-48xl", "metal-16xl", "metal-32xl"]}
                    ]
                }
            ]
        }
    }
    # ==========================================================================
    # Test 3: amd64 example switches the default families.
    # ==========================================================================
    metav1alpha1.CompositionTest {
        metadata.name = "amd64-families"
        spec = {
            compositionPath = "apis/nitrosandboxstacks/composition.yaml"
            xrdPath = "apis/nitrosandboxstacks/definition.yaml"
            xrPath = "examples/nitrosandboxstacks/amd64.yaml"
            timeoutSeconds = 60
            validate = False
            assertResources = [
                {
                    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
                    kind = "Object"
                    metadata.name = "nitro-nodepool"
                    spec.forProvider.manifest.spec.template.spec.requirements = [
                        {key = "kubernetes.io/arch", operator = "In", values = ["amd64"]}
                        {key = "kubernetes.io/os", operator = "In", values = ["linux"]}
                        {key = "karpenter.sh/capacity-type", operator = "In", values = ["on-demand"]}
                        {key = "karpenter.k8s.aws/instance-family", operator = "In", values = ["c7i", "m7i", "r7i"]}
                        {key = "karpenter.k8s.aws/instance-cpu", operator = "Gte", values = ["4"]}
                        {key = "karpenter.k8s.aws/instance-size", operator = "NotIn", values = ["metal", "metal-24xl", "metal-48xl", "metal-16xl", "metal-32xl"]}
                    ]
                }
            ]
        }
    }
    # ==========================================================================
    # Test 4: confidential RuntimeClass can be omitted.
    # ==========================================================================
    metav1alpha1.CompositionTest {
        metadata.name = "confidential-runtimeclass-optional"
        spec = {
            compositionPath = "apis/nitrosandboxstacks/composition.yaml"
            xrdPath = "apis/nitrosandboxstacks/definition.yaml"
            xrPath = "examples/nitrosandboxstacks/confidential.yaml"
            timeoutSeconds = 60
            validate = False
            assertResources = [
                {
                    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
                    kind = "Object"
                    metadata.name = "nitro-runtimeclass-isolated-sandbox"
                    spec.forProvider.manifest.handler = "isolated-sandbox"
                }
            ]
        }
    }
    # ==========================================================================
    # Test 5: provider config refs default to clusterName.
    # ==========================================================================
    metav1alpha1.CompositionTest {
        metadata.name = "provider-config-refs-default-to-cluster-name"
        spec = {
            compositionPath = "apis/nitrosandboxstacks/composition.yaml"
            xrdPath = "apis/nitrosandboxstacks/definition.yaml"
            timeoutSeconds = 60
            validate = False
            xr = {
                apiVersion = "hops.ops.com.ai/v1alpha1"
                kind = "NitroSandboxStack"
                metadata.name = "nitro"
                spec = {
                    clusterName = "prod-cluster"
                    karpenter.role = "prod-cluster-node"
                }
            }
            assertResources = [
                {
                    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
                    kind = "Object"
                    metadata.name = "nitro-namespace"
                    spec.providerConfigRef = {
                        name = "prod-cluster"
                        kind = "ProviderConfig"
                    }
                }
            ]
        }
    }
]

items = _items
