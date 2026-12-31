#!/bin/bash
# Prepare an EKS AL2023 node for Nitro Sandboxes.
# Follows AWS "Create and update a Nitro Sandbox AMI" and the amazon-eks-ami
# install-pod-isolation provisioner. Runs from Karpenter userData before nodeadm.
set -euxo pipefail

KUBERNETES_PATCH="__KUBERNETES_PATCH__"
GUEST_RELEASE_DATE="__GUEST_RELEASE_DATE__"
FIRECRACKER_VERSION="__FIRECRACKER_VERSION__"
RUNTIME_BASE="https://d1uvmbvklg8rt.cloudfront.net/latest"
GUEST_BASE="https://amazon-eks.s3.us-west-2.amazonaws.com/${KUBERNETES_PATCH}/${GUEST_RELEASE_DATE}/nitro-sandbox-guest/linux"
MIN_KERNEL="6.18.51"
MEMPOOL="95%-1G"
IMAGES_DIR="/var/lib/nitro-sandbox-images"
STATE_DIR="/var/lib/nitro-sandbox"

log() { echo "nitro-sandbox-bootstrap: $*"; }

kernel_ok() {
  local rel major minor patch
  rel=$(uname -r)
  major=${rel%%.*}
  rest=${rel#*.}
  minor=${rest%%.*}
  patch=${rest#*.}
  patch=${patch%%[!0-9]*}
  if [ "$major" -gt 6 ]; then return 0; fi
  if [ "$major" -eq 6 ] && [ "$minor" -gt 18 ]; then return 0; fi
  if [ "$major" -eq 6 ] && [ "$minor" -eq 18 ] && [ "$patch" -ge 51 ]; then return 0; fi
  return 1
}

need_reboot=0
if ! kernel_ok; then
  log "host kernel $(uname -r) is older than ${MIN_KERNEL}; installing kernel6.18"
  dnf install -y "kernel6.18 >= 1:${MIN_KERNEL}"
  need_reboot=1
fi

if ! grep -q "nitro_enclaves.mempool=${MEMPOOL}" /proc/cmdline; then
  log "reserving Nitro Sandbox memory pool ${MEMPOOL}"
  grubby --update-kernel=ALL --args="nitro_enclaves.mempool=${MEMPOOL}"
  need_reboot=1
fi

if [ "$need_reboot" -eq 1 ]; then
  log "rebooting to apply kernel and memory-pool settings"
  reboot
  exit 0
fi

case "$(uname -m)" in
  x86_64) RUNTIME_ARCH="x86_64"; GUEST_ARCH="amd64"; FC_ARCH="x86_64" ;;
  aarch64) RUNTIME_ARCH="aarch64"; GUEST_ARCH="arm64"; FC_ARCH="aarch64" ;;
  *) log "unsupported architecture $(uname -m)"; exit 1 ;;
esac

dnf install -y erofs-utils openssl tar gzip

install -d -m 0755 "$IMAGES_DIR" "$STATE_DIR" /etc/containerd /etc/eks/nodeadm.d \
  /etc/systemd/system/kubelet.service.d /etc/modules-load.d

workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT

# Signed runtime release. Verify the detached P-384 signature over SHA256SUM,
# then the archive and binaries, as documented by AWS.
cat >"${workdir}/nitro-sandboxes-runtime-v1.pub" <<'EOF'
-----BEGIN PUBLIC KEY-----
MHYwEAYHKoZIzj0CAQYFK4EEACIDYgAESqdVXO82n+Zh5+IFLh1xjmxZLkjjZWvf
DCS927SdVYjP0AZ92XCxS+ucrs9cjuNlTaDARTHov2XVfMVgau8TEPFKGDRmVZXJ
c25CVihKHLFK8T8hNMIL+fbGcvE2fwIO
-----END PUBLIC KEY-----
EOF

curl --fail --silent --show-error --location --retry 5 \
  --output "${workdir}/nitro-sandboxes-runtime.tar.gz" \
  "${RUNTIME_BASE}/${RUNTIME_ARCH}/nitro-sandboxes-runtime.tar.gz"
curl --fail --silent --show-error --location --retry 5 \
  --output "${workdir}/SHA256SUM" \
  "${RUNTIME_BASE}/${RUNTIME_ARCH}/SHA256SUM"
curl --fail --silent --show-error --location --retry 5 \
  --output "${workdir}/SHA256SUM.sig" \
  "${RUNTIME_BASE}/${RUNTIME_ARCH}/SHA256SUM.sig"

openssl dgst -sha384 -verify "${workdir}/nitro-sandboxes-runtime-v1.pub" \
  -signature "${workdir}/SHA256SUM.sig" "${workdir}/SHA256SUM"
# The signed manifest covers the archive and each binary, so extract before
# checksumming. The archive also contains a SHA256SUM with different contents;
# restore the downloaded manifest AWS signed before running sha256sum.
cp "${workdir}/SHA256SUM" "${workdir}/SHA256SUM.signed"
tar -xzf "${workdir}/nitro-sandboxes-runtime.tar.gz" -C "$workdir"
cp "${workdir}/SHA256SUM.signed" "${workdir}/SHA256SUM"
(
  cd "$workdir"
  sha256sum -c SHA256SUM
)
install -m 0755 "${workdir}/containerd-shim-nitro-sandbox-v2" /usr/bin/containerd-shim-nitro-sandbox-v2

# Guest image is a matched EIF + disk pair. Verify the published sha256 sidecar.
fetch_guest() {
  local name="$1" dest="$2"
  local url="${GUEST_BASE}/${GUEST_ARCH}/${name}"
  curl --fail --silent --show-error --location --retry 5 --output "$dest" "$url"
  expected=$(curl --fail --silent --show-error --location --retry 5 "${url}.sha256" | awk '{print $1}')
  actual=$(sha256sum "$dest" | awk '{print $1}')
  if [ -z "$expected" ] || [ "$expected" != "$actual" ]; then
    log "checksum mismatch for ${name}: expected ${expected:-<empty>} actual ${actual}"
    exit 1
  fi
}
fetch_guest nitro-sandbox-guest.eif "${IMAGES_DIR}/latest.eif"
fetch_guest nitro-sandbox-guest-disk.img "${IMAGES_DIR}/latest-disk.img"
ln -sfn latest-disk.img "${IMAGES_DIR}/rootfs.ext4"

# Firecracker and jailer, verified against the release sha256.
fc_name="firecracker-${FIRECRACKER_VERSION}-${FC_ARCH}.tgz"
fc_url="https://github.com/firecracker-microvm/firecracker/releases/download/${FIRECRACKER_VERSION}/${fc_name}"
curl --fail --silent --show-error --location --retry 5 --output "${workdir}/${fc_name}" "$fc_url"
fc_expected=$(curl --fail --silent --show-error --location --retry 5 "${fc_url}.sha256.txt" | awk '{print $1}')
fc_actual=$(sha256sum "${workdir}/${fc_name}" | awk '{print $1}')
if [ -z "$fc_expected" ] || [ "$fc_expected" != "$fc_actual" ]; then
  log "checksum mismatch for ${fc_name}"
  exit 1
fi
tar -xzf "${workdir}/${fc_name}" -C "$workdir"
install -m 0755 "${workdir}/release-${FIRECRACKER_VERSION}-${FC_ARCH}/firecracker-${FIRECRACKER_VERSION}-${FC_ARCH}" /usr/bin/firecracker
install -m 0755 "${workdir}/release-${FIRECRACKER_VERSION}-${FC_ARCH}/jailer-${FIRECRACKER_VERSION}-${FC_ARCH}" /usr/bin/jailer

cat >/etc/containerd/nitro-sandbox.toml <<'EOF'
kernel_path = "/var/lib/nitro-sandbox-images/latest.eif"
kubeconfig_path = "/var/lib/kubelet/kubeconfig"
cpu_overcommit = true
pcie_slots = 110
data_base_dir = "/var/lib/nitro-sandbox"
format_overlay = true
EOF

cat >/etc/modules-load.d/nitro-sandbox.conf <<'EOF'
tun
EOF
modprobe tun || true
modprobe nitro_enclaves || true

cat >/etc/systemd/system/cri-proxy.service <<'EOF'
[Unit]
Description=CRI Proxy for nitro-sandbox
After=containerd.service
Requires=containerd.service
Before=kubelet.service

[Service]
ExecStart=/usr/bin/containerd-shim-nitro-sandbox-v2 cri-proxy --listen /run/nitro-sandbox/cri-proxy.sock --containerd /run/containerd/containerd.sock
RuntimeDirectory=nitro-sandbox
RuntimeDirectoryPreserve=yes
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

cat >/etc/systemd/system/kubelet.service.d/restart-with-cri-proxy.conf <<'EOF'
[Unit]
Wants=cri-proxy.service
After=cri-proxy.service
PartOf=cri-proxy.service
EOF

# nodeadm-config caches NodeConfig before cloud-init, and nodeadm-run skips
# the config phase unless that cache is stale. The kernel service writes the
# runtime handlers before nodeadm-run. This file adds the kubelet endpoint
# once the proxy binary is installed. Pointing kubelet at the proxy before
# the binary exists would keep the node from registering.
cat >/etc/eks/nodeadm.d/10-pod-isolation.yaml <<'EOF'
apiVersion: node.eks.aws/v1alpha1
kind: NodeConfig
spec:
  containerd:
    config: |
      [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.isolated-sandbox]
      runtime_type = "io.containerd.nitro-sandbox.v2"
      sandboxer = "shim"
      privileged_without_host_devices = true

      [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.confidential-sandbox]
      runtime_type = "io.containerd.nitro-sandbox.v2"
      sandboxer = "shim"
      privileged_without_host_devices = true

      [plugins.'io.containerd.cri.v1.images']
      discard_unpacked_layers = false
  kubelet:
    config:
      containerRuntimeEndpoint: "unix:///run/nitro-sandbox/cri-proxy.sock"
    flags:
      - "--node-labels=eks.amazonaws.com/nitro-sandbox=true"
EOF

systemctl daemon-reload
systemctl enable cri-proxy.service

# Wait until the first nodeadm run has finished. The oneshot is inactive
# both before it starts and after it exits, so wait for its exit timestamp.
# Re-running nodeadm while that join is still in progress races it.
for _ in $(seq 1 180); do
  nodeadm_state=$(systemctl show -p ActiveState --value nodeadm-run.service || true)
  nodeadm_exit=$(systemctl show -p ExecMainExitTimestamp --value nodeadm-run.service || true)
  if [ -n "$nodeadm_exit" ] && [ "$nodeadm_exit" != "n/a" ] && [ "$nodeadm_state" != "activating" ] && [ "$nodeadm_state" != "active" ]; then
    break
  fi
  sleep 2
done

# Start the proxy before nodeadm restarts kubelet. nodeadm writes the
# user kubelet config to config.json.d/40-nodeadm.conf. The base
# config.json keeps the default containerd endpoint.
systemctl start cri-proxy.service

# Restarting containerd only reloads the config nodeadm already wrote.
# Re-run nodeadm so it regenerates containerd and kubelet config from the
# drop-in, including the isolated-sandbox runtime handler.
/usr/bin/nodeadm init \
  --config-source imds://user-data \
  --config-source file:///etc/eks/nodeadm.d/ \
  --config-cache /run/eks/nodeadm/config.json

if ! grep -q 'runtimes.isolated-sandbox' /etc/containerd/config.toml; then
  log "containerd config is missing the isolated-sandbox runtime"
  exit 1
fi
if ! grep -q 'cri-proxy.sock' /etc/kubernetes/kubelet/config.json.d/40-nodeadm.conf; then
  log "kubelet config is not pointed at the cri-proxy socket"
  exit 1
fi

systemctl restart containerd
systemctl restart cri-proxy.service
for _ in $(seq 1 60); do
  if [ -S /run/nitro-sandbox/cri-proxy.sock ]; then
    break
  fi
  sleep 1
done
if [ ! -S /run/nitro-sandbox/cri-proxy.sock ]; then
  log "cri-proxy socket did not appear"
  exit 1
fi

systemctl restart kubelet

touch /var/lib/nitro-sandbox/bootstrap.done
log "Nitro Sandbox runtime installed"
