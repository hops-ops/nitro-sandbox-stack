import base64
import file
import datetime
import math
import models.io.upbound.dev.meta.v1alpha1 as metav1alpha1

# ==============================================================================
# E2E Test for NitroSandboxStack
#
# Stands up hops-ops/aws-eks-cluster (OSS Karpenter on Fargate) on Kubernetes
# 1.36, applies NitroSandboxStack, and proves a pod with runtimeClassName
# isolated-sandbox boots inside its own guest kernel on a Nitro Enclaves node.
#
# Run: make e2e
# ==============================================================================
_creds = file.read("secrets/aws-creds")
_base64_creds = base64.encode(_creds)
_aws_access_key_id = [line.split("=", 1)[1].strip() for line in _creds.split("\n") if line.strip().startswith("aws_access_key_id")][0]
_aws_secret_access_key = [line.split("=", 1)[1].strip() for line in _creds.split("\n") if line.strip().startswith("aws_secret_access_key")][0]
_aws_session_token = [line.split("=", 1)[1].strip() for line in _creds.split("\n") if line.strip().startswith("aws_session_token")][0]
_region = file.read("env/AWS_REGION").strip()
_account_id = file.read("env/AWS_ACCOUNT_ID").strip()
_admin_role_arn = file.read("env/ADMIN_ROLE_ARN").strip()
_github_run_id = file.read("env/GITHUB_RUN_ID").strip()
_private_subnet_ids = [
    file.read("env/PRIVATE_SUBNET_ID_A").strip()
    file.read("env/PRIVATE_SUBNET_ID_B").strip()
]

_now = str(int(math.floor(datetime.ticks())))
_test_name = "e2e-nitro-" + _now
_namespace = "default"
_probe_ns = "nitro-e2e"
_runtime_class = "isolated-sandbox"
_node_pool = "hops-nitro"

_verify_script = "KARPENTER_NS=karpenter\n" + """
set -eu

LOG=/tmp/verify.log
: >"$LOG"
# Keep a copy of verifier output for the persisted ConfigMap, and still
# print it to the Job log.
exec 3>&1 4>&2
exec >"$LOG" 2>&1

finish() {
  rc=$?
  trap - EXIT
  cat "$LOG" >&3 || true
  kubectl -n nitro-e2e create configmap nitro-e2e-verify-result --from-file=verify.log="$LOG" --dry-run=client -o yaml | kubectl apply -f - >&3 2>&4 || true
  exit "$rc"
}
trap finish EXIT

dump_diagnostics() {
  {
    echo "=== verify job pod ==="
    kubectl get pod -n nitro-e2e -l batch.kubernetes.io/job-name=nitro-sandbox-verify -o wide || true
    kubectl describe pod -n nitro-e2e -l batch.kubernetes.io/job-name=nitro-sandbox-verify || true
    kubectl logs -n nitro-e2e -l batch.kubernetes.io/job-name=nitro-sandbox-verify --tail=200 || true
    echo "=== probe pod ==="
    kubectl get pod nitro-sandbox-probe -n nitro-e2e -o wide || true
    kubectl describe pod nitro-sandbox-probe -n nitro-e2e || true
    kubectl logs nitro-sandbox-probe -n nitro-e2e || true
    echo "=== events ==="
    kubectl get events -n nitro-e2e --sort-by=.lastTimestamp || true
    echo "=== nodes ==="
    kubectl get nodes -L nitro.hops.ops.com.ai/enabled,eks.amazonaws.com/nitro-sandbox,karpenter.sh/nodepool,kubernetes.io/arch -o wide || true
    echo "=== nodepool ==="
    kubectl get nodepool hops-nitro -o yaml || true
    kubectl describe nodepool hops-nitro || true
    echo "=== nodeclass ==="
    kubectl get ec2nodeclass hops-nitro-sandbox -o yaml || true
    echo "=== nodeclaims ==="
    kubectl get nodeclaim -o wide || true
    kubectl get nodeclaim -l karpenter.sh/nodepool=hops-nitro -o yaml || true
    echo "=== karpenter logs ==="
    kubectl get pods -n "$KARPENTER_NS" -o wide || true
    kubectl logs -n "$KARPENTER_NS" -l app.kubernetes.io/name=karpenter --tail=200 || true
    echo "=== startup daemonset ==="
    kubectl -n nitro-sandbox-system get pods -o wide || true
    kubectl -n nitro-sandbox-system logs -l app=nitro-sandbox-startup --tail=100 || true
  } | tee /tmp/nitro-e2e-diagnostics.txt
  kubectl create configmap nitro-e2e-diagnostics -n nitro-e2e --from-file=report=/tmp/nitro-e2e-diagnostics.txt --dry-run=client -o yaml | kubectl apply -f - || true
}

echo "waiting for RuntimeClass isolated-sandbox"
i=0
while [ "$i" -lt 240 ]; do
  if kubectl get runtimeclass isolated-sandbox >/dev/null 2>&1; then
    break
  fi
  i=$((i + 1))
  sleep 5
done
if ! kubectl get runtimeclass isolated-sandbox; then
  echo "FAIL: RuntimeClass isolated-sandbox was not created"
  dump_diagnostics
  exit 1
fi

echo "creating Nitro node launcher pod"
kubectl delete pod nitro-node-launcher -n nitro-e2e --ignore-not-found --wait=true >/dev/null 2>&1 || true
cat <<'EOF' | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: nitro-node-launcher
  namespace: nitro-e2e
spec:
  restartPolicy: Always
  nodeSelector:
    nitro.hops.ops.com.ai/enabled: "true"
  tolerations:
  - key: nitro.hops.ops.com.ai/enabled
    operator: Equal
    value: "true"
    effect: NoSchedule
  - key: nitro.hops.ops.com.ai/enabled-not-ready
    operator: Equal
    value: "true"
    effect: NoSchedule
  containers:
  - name: pause
    image: public.ecr.aws/amazonlinux/amazonlinux:2023
    command: ["sleep", "3600"]
    resources:
      requests:
        cpu: 10m
        memory: 32Mi
EOF

echo "waiting for a Nitro node to finish bootstrap"
i=0
while [ "$i" -lt 300 ]; do
  if kubectl get nodes -l nitro.hops.ops.com.ai/enabled=true --no-headers 2>/dev/null | grep -q ' Ready ' \
    && ! kubectl get nodes -l nitro.hops.ops.com.ai/enabled=true -o json | grep -q 'enabled-not-ready'; then
    echo "Nitro node bootstrap finished"
    break
  fi
  if [ $((i % 6)) -eq 0 ]; then
    echo "waiting for startup taint removal"
    kubectl get nodes -l nitro.hops.ops.com.ai/enabled=true -o wide || true
    kubectl -n nitro-sandbox-system logs -l app=nitro-sandbox-startup --tail=40 || true
  fi
  i=$((i + 1))
  sleep 5
done
if kubectl get nodes -l nitro.hops.ops.com.ai/enabled=true -o json | grep -q 'enabled-not-ready' \
  || ! kubectl get nodes -l nitro.hops.ops.com.ai/enabled=true --no-headers 2>/dev/null | grep -q Ready; then
  echo "FAIL: Nitro node did not finish bootstrap"
  dump_diagnostics
  exit 1
fi

echo "creating Nitro Sandbox probe pod"
kubectl delete pod nitro-sandbox-probe -n nitro-e2e --ignore-not-found --wait=true >/dev/null 2>&1 || true
if ! cat <<'EOF' | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: nitro-sandbox-probe
  namespace: nitro-e2e
  labels:
    app: nitro-sandbox-probe
spec:
  restartPolicy: Never
  runtimeClassName: isolated-sandbox
  containers:
  - name: probe
    image: public.ecr.aws/amazonlinux/amazonlinux:2023
    imagePullPolicy: IfNotPresent
    command:
    - sh
    - -c
    - |
      set -eu
      echo "GUEST_UNAME=$(uname -a)"
      echo "GUEST_KERNEL=$(uname -r)"
      echo "GUEST_PRODUCT=$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)"
      echo "GUEST_DISKS=$(ls /sys/block | tr '\\n' ' ')"
      # Stay running so the verifier can read the guest kernel while the
      # sandbox is still up. A completed sandbox can refuse container logs.
      sleep 3600
    resources:
      requests:
        cpu: "1"
        memory: 512Mi
      limits:
        cpu: "1"
        memory: 512Mi
EOF
then
  echo "FAIL: could not create Nitro Sandbox probe pod"
  dump_diagnostics
  exit 1
fi

echo "waiting for Nitro Sandbox probe pod to run"
i=0
PHASE=""
while [ "$i" -lt 360 ]; do
  PHASE=$(kubectl get pod nitro-sandbox-probe -n nitro-e2e -o jsonpath='{.status.phase}' 2>/dev/null || true)
  if [ "$PHASE" = "Running" ] || [ "$PHASE" = "Succeeded" ] || [ "$PHASE" = "Failed" ]; then
    break
  fi
  if [ "$i" -eq 120 ]; then
    CLAIMS=$(kubectl get nodeclaim -l karpenter.sh/nodepool=hops-nitro --no-headers 2>/dev/null | wc -l | tr -d ' ')
    if [ "$CLAIMS" = "0" ]; then
      echo "FAIL: no hops-nitro NodeClaim 10 minutes after the probe pod was created"
      dump_diagnostics
      exit 1
    fi
  fi
  if [ $((i % 12)) -eq 0 ]; then
    echo "probe phase=$PHASE"
    kubectl get nodeclaim -l karpenter.sh/nodepool=hops-nitro -o wide || true
    kubectl get events -n nitro-e2e --sort-by=.lastTimestamp | tail -n 20 || true
  fi
  i=$((i + 1))
  sleep 5
done

dump_diagnostics

if [ "$PHASE" != "Running" ] && [ "$PHASE" != "Succeeded" ]; then
  echo "FAIL: Nitro Sandbox probe pod did not start (phase=$PHASE)"
  exit 1
fi

RUNTIME_CLASS=$(kubectl get pod nitro-sandbox-probe -n nitro-e2e -o jsonpath='{.spec.runtimeClassName}')
POD_NODE=$(kubectl get pod nitro-sandbox-probe -n nitro-e2e -o jsonpath='{.spec.nodeName}')
GUEST_KERNEL=""
GUEST_PRODUCT=""
PROBE_LOGS=""
log_attempt=0
while [ "$log_attempt" -lt 12 ]; do
  PROBE_LOGS=$(kubectl logs nitro-sandbox-probe -n nitro-e2e 2>&1 || true)
  GUEST_KERNEL=$(printf '%s\n' "$PROBE_LOGS" | sed -n 's/^GUEST_KERNEL=//p' | tail -n 1)
  GUEST_PRODUCT=$(printf '%s\n' "$PROBE_LOGS" | sed -n 's/^GUEST_PRODUCT=//p' | tail -n 1)
  if [ -n "$GUEST_KERNEL" ]; then
    break
  fi
  log_attempt=$((log_attempt + 1))
  sleep 5
done
if [ -z "$GUEST_KERNEL" ]; then
  echo "container logs did not include the guest kernel:"
  printf '%s\n' "$PROBE_LOGS"
  echo "reading the guest kernel with kubectl exec"
  if ! GUEST_KERNEL=$(kubectl exec nitro-sandbox-probe -n nitro-e2e -- uname -r); then
    echo "FAIL: could not read the guest kernel from the running sandbox"
    exit 1
  fi
  GUEST_PRODUCT=$(kubectl exec nitro-sandbox-probe -n nitro-e2e -- cat /sys/class/dmi/id/product_name 2>/dev/null || true)
fi
HOST_KERNEL=$(kubectl get node "$POD_NODE" -o jsonpath='{.status.nodeInfo.kernelVersion}')
NODE_POOL=$(kubectl get node "$POD_NODE" -o jsonpath='{.metadata.labels.karpenter\\.sh/nodepool}')
INSTANCE_TYPE=$(kubectl get node "$POD_NODE" -o jsonpath='{.metadata.labels.node\\.kubernetes\\.io/instance-type}')
PROVIDER_ID=$(kubectl get node "$POD_NODE" -o jsonpath='{.spec.providerID}')
NODECLASS_ENCLAVES=$(kubectl get ec2nodeclass hops-nitro-sandbox -o jsonpath='{.spec.enclaveOptions.enabled}')

echo "RUNTIME_CLASS=$RUNTIME_CLASS"
echo "POD_NODE=$POD_NODE"
echo "NODE_POOL=$NODE_POOL"
echo "INSTANCE_TYPE=$INSTANCE_TYPE"
echo "PROVIDER_ID=$PROVIDER_ID"
echo "HOST_KERNEL=$HOST_KERNEL"
echo "GUEST_KERNEL=$GUEST_KERNEL"
echo "GUEST_PRODUCT=$GUEST_PRODUCT"
echo "NODECLASS_ENCLAVES=$NODECLASS_ENCLAVES"

if [ "$NODE_POOL" != "hops-nitro" ]; then
  echo "FAIL: probe pod did not land on a hops-nitro node"
  exit 1
fi
if [ "$RUNTIME_CLASS" != "isolated-sandbox" ]; then
  echo "FAIL: probe pod runtimeClassName is not isolated-sandbox"
  exit 1
fi
if [ "$NODECLASS_ENCLAVES" != "true" ]; then
  echo "FAIL: EC2NodeClass hops-nitro-sandbox does not enable Nitro Enclaves"
  exit 1
fi
if [ -z "$GUEST_KERNEL" ] || [ -z "$HOST_KERNEL" ]; then
  echo "FAIL: missing guest or host kernel version"
  exit 1
fi
if [ "$GUEST_KERNEL" = "$HOST_KERNEL" ]; then
  echo "FAIL: guest kernel matches host kernel; pod fell back to runc"
  exit 1
fi
case "$HOST_KERNEL" in
  6.18.*)
    HOST_PATCH=$(echo "$HOST_KERNEL" | awk -F. '{print $3}' | awk -F- '{print $1}')
    if [ "$HOST_PATCH" -lt 51 ]; then
      echo "FAIL: host kernel $HOST_KERNEL is older than 6.18.51"
      exit 1
    fi
    ;;
  *)
    echo "FAIL: host kernel $HOST_KERNEL is not an Amazon Linux 6.18 kernel"
    exit 1
    ;;
esac

echo "PASS: Nitro Sandbox isolation confirmed"
echo "EVIDENCE host=$HOST_KERNEL guest=$GUEST_KERNEL product=$GUEST_PRODUCT runtimeClass=$RUNTIME_CLASS node=$POD_NODE pool=$NODE_POOL instance=$INSTANCE_TYPE enclaves=$NODECLASS_ENCLAVES"
"""

_items = [
    metav1alpha1.E2ETest {
        metadata.name = "nitro-e2e"
        spec = {
            crossplane = {
                autoUpgrade.channel = "Rapid"
            }
            defaultConditions = ["Ready"]
            timeoutSeconds = 5400
            cleanupTimeoutSeconds = 1500
            setupTimeoutSeconds = 900
            skipDelete = False
            initResources = [
                {
                    apiVersion = "v1"
                    kind = "Secret"
                    metadata = {
                        name = "provider-helm-aws"
                        namespace = "crossplane-system"
                    }
                    data = {
                        AWS_ACCESS_KEY_ID = base64.encode(_aws_access_key_id)
                        AWS_SECRET_ACCESS_KEY = base64.encode(_aws_secret_access_key)
                        AWS_SESSION_TOKEN = base64.encode(_aws_session_token)
                    }
                }
                {
                    apiVersion = "pkg.crossplane.io/v1beta1"
                    kind = "DeploymentRuntimeConfig"
                    metadata.name = "provider-helm-public-ecr"
                    spec.deploymentTemplate.spec = {
                        selector.matchLabels = {
                            "pkg.crossplane.io/provider" = "provider-helm-public-ecr"
                        }
                        template.metadata.labels = {
                            "pkg.crossplane.io/provider" = "provider-helm-public-ecr"
                        }
                        template.spec.containers = [
                        {
                            name = "package-runtime"
                            env = [
                                {
                                    name = "AWS_ACCESS_KEY_ID"
                                    valueFrom.secretKeyRef = {name = "provider-helm-aws", key = "AWS_ACCESS_KEY_ID"}
                                }
                                {
                                    name = "AWS_SECRET_ACCESS_KEY"
                                    valueFrom.secretKeyRef = {name = "provider-helm-aws", key = "AWS_SECRET_ACCESS_KEY"}
                                }
                                {
                                    name = "AWS_SESSION_TOKEN"
                                    valueFrom.secretKeyRef = {name = "provider-helm-aws", key = "AWS_SESSION_TOKEN"}
                                }
                                {name = "AWS_REGION", value = "us-east-1"}
                                {name = "AWS_DEFAULT_REGION", value = "us-east-1"}
                                {name = "AWS_EC2_METADATA_DISABLED", value = "true"}
                            ]
                        }
                        ]
                    }
                }
                {
                    apiVersion = "pkg.crossplane.io/v1"
                    kind = "Configuration"
                    metadata.name = "aws-eks-cluster"
                    spec.package = "ghcr.io/hops-ops/aws-eks-cluster:v0.10.1"
                }
            ]
            extraResources = [
                {
                    apiVersion = "v1"
                    kind = "Secret"
                    metadata = {
                        name = "aws-creds"
                        namespace = _namespace
                    }
                    data = {
                        creds = _base64_creds
                    }
                }
                {
                    apiVersion = "aws.m.upbound.io/v1beta1"
                    kind = "ProviderConfig"
                    metadata = {
                        name = "default"
                        namespace = _namespace
                    }
                    spec = {
                        credentials = {
                            source = "Secret"
                            secretRef = {
                                namespace = _namespace
                                name = "aws-creds"
                                key = "creds"
                            }
                        }
                    }
                }
                {
                    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
                    kind = "ProviderConfig"
                    metadata = {
                        name = "default"
                        namespace = "default"
                    }
                    spec = {
                        credentials = {
                            source = "InjectedIdentity"
                        }
                    }
                }
                {
                    apiVersion = "pkg.crossplane.io/v1beta1"
                    kind = "DeploymentRuntimeConfig"
                    metadata.name = "crossplane-contrib-provider-kubernetes"
                    spec.serviceAccountTemplate.metadata.name = "crossplane-contrib-provider-kubernetes"
                }
                {
                    apiVersion = "v1"
                    kind = "ServiceAccount"
                    metadata = {
                        name = "crossplane-contrib-provider-kubernetes"
                        namespace = "crossplane-system"
                    }
                }
                {
                    apiVersion = "rbac.authorization.k8s.io/v1"
                    kind = "ClusterRoleBinding"
                    metadata.name = "crossplane-contrib-provider-kubernetes-admin"
                    roleRef = {
                        apiGroup = "rbac.authorization.k8s.io"
                        kind = "ClusterRole"
                        name = "cluster-admin"
                    }
                    subjects = [
                        {
                            kind = "ServiceAccount"
                            name = "crossplane-contrib-provider-kubernetes"
                            namespace = "crossplane-system"
                        }
                    ]
                }
                {
                    apiVersion = "pkg.crossplane.io/v1"
                    kind = "Provider"
                    metadata.name = "crossplane-contrib-provider-kubernetes"
                    spec = {
                        package = "xpkg.crossplane.io/crossplane-contrib/provider-kubernetes:v1.2.0"
                        runtimeConfigRef.name = "crossplane-contrib-provider-kubernetes"
                    }
                }
                {
                    apiVersion = "pkg.crossplane.io/v1"
                    kind = "Provider"
                    metadata.name = "crossplane-contrib-provider-helm"
                    spec = {
                        package = "xpkg.crossplane.io/crossplane-contrib/provider-helm:v1.6.0"
                        runtimeConfigRef.name = "provider-helm-public-ecr"
                    }
                }
                {
                    apiVersion = "aws.hops.ops.com.ai/v1alpha1"
                    kind = "EKSCluster"
                    metadata = {
                        name = _test_name
                        namespace = _namespace
                    }
                    spec = {
                        adminRoleArn = _admin_role_arn
                        clusterName = _test_name
                        region = _region
                        accountId = _account_id
                        version = "1.36"
                        subnetIds = _private_subnet_ids
                        providerConfigRef = {
                            name = "default"
                            kind = "ProviderConfig"
                        }
                        kubernetesProviderConfigRef = {
                            name = "default"
                            kind = "ProviderConfig"
                        }
                        tags = {
                            e2etest = "true"
                            "test-run" = _now
                            "github-run-id" = _github_run_id
                            repo = "https://github.com/hops-ops/nitro-sandbox-stack"
                        }
                        publicAccess = True
                        oidc.enabled = True
                        fargate = {
                            enabled = True
                            profileName = "a-bootstrap"
                            subnetIds = [_private_subnet_ids[0]]
                        }
                        karpenter = {
                            enabled = True
                            nodePools.default.limits = {
                                cpu = "4"
                                memory = "16Gi"
                            }
                            # The verify Job cannot run on Fargate. Default
                            # capacity is on-demand so the Job is not waiting
                            # on a spot interruption or an empty spot pool.
                            nodePools.default.requirements = [
                                {
                                    key = "karpenter.sh/capacity-type"
                                    operator = "In"
                                    values = ["on-demand"]
                                }
                                {
                                    key = "kubernetes.io/os"
                                    operator = "In"
                                    values = ["linux"]
                                }
                            ]
                        }
                    }
                }
            ]
            manifests = [
                {
                    apiVersion = "hops.ops.com.ai/v1alpha1"
                    kind = "NitroSandboxStack"
                    metadata = {
                        name = "nitro"
                        namespace = _namespace
                    }
                    spec = {
                        clusterName = _test_name
                        kubernetesVersion = "1.36"
                        labels = {
                            "hops.ops.com.ai/e2etest" = "true"
                            "hops.ops.com.ai/test-run" = _now
                        }
                        karpenter = {
                            role = _test_name + "-node"
                            clusterName = _test_name
                            nodePoolName = _node_pool
                            architecture = "arm64"
                            instanceFamilies = ["c7g", "m7g", "r7g", "c8g", "m8g"]
                            includeMetal = False
                            capacityTypes = ["on-demand"]
                            minCPU = 4
                            limits = {
                                cpu = "8"
                                memory = "32Gi"
                            }
                            subnetSelectorTerms = [
                                {id = _private_subnet_ids[0]}
                                {id = _private_subnet_ids[1]}
                            ]
                            securityGroupSelectorTerms = [
                                {
                                    tags = {
                                        "aws:eks:cluster-name" = _test_name
                                    }
                                }
                            ]
                        }
                    }
                }
                {
                    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
                    kind = "Object"
                    metadata = {
                        name = "nitro-e2e-namespace"
                        namespace = _namespace
                    }
                    spec = {
                        providerConfigRef = {
                            name = _test_name
                            kind = "ProviderConfig"
                        }
                        forProvider.manifest = {
                            apiVersion = "v1"
                            kind = "Namespace"
                            metadata.name = _probe_ns
                        }
                    }
                }
                {
                    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
                    kind = "Object"
                    metadata = {
                        name = "nitro-e2e-sa"
                        namespace = _namespace
                    }
                    spec = {
                        providerConfigRef = {
                            name = _test_name
                            kind = "ProviderConfig"
                        }
                        forProvider.manifest = {
                            apiVersion = "v1"
                            kind = "ServiceAccount"
                            metadata = {
                                name = "nitro-e2e"
                                namespace = _probe_ns
                            }
                        }
                    }
                }
                {
                    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
                    kind = "Object"
                    metadata = {
                        name = "nitro-e2e-role"
                        namespace = _namespace
                    }
                    spec = {
                        providerConfigRef = {
                            name = _test_name
                            kind = "ProviderConfig"
                        }
                        forProvider.manifest = {
                            apiVersion = "rbac.authorization.k8s.io/v1"
                            kind = "ClusterRole"
                            metadata.name = "nitro-e2e"
                            rules = [
                                {
                                    apiGroups = [""]
                                    resources = ["pods", "pods/log", "pods/exec", "nodes", "namespaces", "events", "configmaps"]
                                    verbs = ["get", "list", "watch", "create", "delete", "patch", "update"]
                                }
                                {
                                    apiGroups = ["node.k8s.io"]
                                    resources = ["runtimeclasses"]
                                    verbs = ["get", "list"]
                                }
                                {
                                    apiGroups = ["karpenter.sh"]
                                    resources = ["nodepools", "nodeclaims"]
                                    verbs = ["get", "list"]
                                }
                                {
                                    apiGroups = ["karpenter.k8s.aws"]
                                    resources = ["ec2nodeclasses"]
                                    verbs = ["get", "list"]
                                }
                                {
                                    apiGroups = ["apps"]
                                    resources = ["daemonsets"]
                                    verbs = ["get", "list"]
                                }
                            ]
                        }
                    }
                }
                {
                    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
                    kind = "Object"
                    metadata = {
                        name = "nitro-e2e-rolebinding"
                        namespace = _namespace
                    }
                    spec = {
                        providerConfigRef = {
                            name = _test_name
                            kind = "ProviderConfig"
                        }
                        forProvider.manifest = {
                            apiVersion = "rbac.authorization.k8s.io/v1"
                            kind = "ClusterRoleBinding"
                            metadata.name = "nitro-e2e"
                            roleRef = {
                                apiGroup = "rbac.authorization.k8s.io"
                                kind = "ClusterRole"
                                name = "nitro-e2e"
                            }
                            subjects = [
                                {
                                    kind = "ServiceAccount"
                                    name = "nitro-e2e"
                                    namespace = _probe_ns
                                }
                            ]
                        }
                    }
                }
                {
                    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
                    kind = "Object"
                    metadata = {
                        name = "nitro-e2e-verify"
                        namespace = _namespace
                    }
                    spec = {
                        providerConfigRef = {
                            name = _test_name
                            kind = "ProviderConfig"
                        }
                        readiness = {
                            policy = "DeriveFromCelQuery"
                            celQuery = "has(object.status.succeeded) && object.status.succeeded >= 1"
                        }
                        forProvider.manifest = {
                            apiVersion = "batch/v1"
                            kind = "Job"
                            metadata = {
                                name = "nitro-sandbox-verify"
                                namespace = _probe_ns
                            }
                            spec = {
                                backoffLimit = 0
                                activeDeadlineSeconds = 5100
                                template = {
                                    spec = {
                                        serviceAccountName = "nitro-e2e"
                                        restartPolicy = "Never"
                                        # The verify Job stays off the Nitro node
                                        # so a bootstrap reboot cannot kill it.
                                        # A separate launcher pod selects that pool.
                                        affinity = {
                                            nodeAffinity = {
                                                requiredDuringSchedulingIgnoredDuringExecution = {
                                                    nodeSelectorTerms = [
                                                        {
                                                            matchExpressions = [
                                                                {
                                                                    key = "nitro.hops.ops.com.ai/enabled"
                                                                    operator = "DoesNotExist"
                                                                }
                                                            ]
                                                        }
                                                    ]
                                                }
                                            }
                                        }
                                        containers = [
                                            {
                                                name = "verify"
                                                image = "docker.io/alpine/k8s:1.33.4"
                                                imagePullPolicy = "IfNotPresent"
                                                command = ["sh", "-c", _verify_script]
                                                resources = {
                                                    requests = {
                                                        cpu = "100m"
                                                        memory = "128Mi"
                                                    }
                                                    limits = {
                                                        cpu = "500m"
                                                        memory = "256Mi"
                                                    }
                                                }
                                            }
                                        ]
                                    }
                                }
                            }
                        }
                    }
                }
                {
                    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
                    kind = "Object"
                    metadata = {
                        name = "nitro-e2e-diagnostics"
                        namespace = _namespace
                    }
                    spec = {
                        providerConfigRef = {
                            name = _test_name
                            kind = "ProviderConfig"
                        }
                        managementPolicies = ["Observe"]
                        forProvider.manifest = {
                            apiVersion = "v1"
                            kind = "ConfigMap"
                            metadata = {
                                name = "nitro-e2e-diagnostics"
                                namespace = _probe_ns
                            }
                        }
                    }
                }
            ]
        }
    }
]

items = _items
