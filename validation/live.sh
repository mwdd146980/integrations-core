#!/usr/bin/env bash
set -euo pipefail
umask 077
[[ ${GITHUB_ACTIONS:-} == true && $RUNNER_ENVIRONMENT == github-hosted && $GITHUB_REPOSITORY == mwdd146980/integrations-core ]]
[[ $(uname -m) == x86_64 ]]
[[ $GITHUB_REF == refs/heads/mwdd146980/openstack-devstack-validation || $GITHUB_REF == refs/heads/mwdd146980/openstack-devstack-pgdg ]]
source /etc/os-release
[[ $VERSION_CODENAME == noble && $(ps -o comm= -p 1) == systemd && ! -e /opt/stack ]]
(( $(nproc) == 4 ))
(( $(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo) >= 12 * 1024**2 ))
(( $(df -PB1 / | awk 'END {print $4}') >= 65 * 1024**3 ))
sudo -n true

export LAB_ROOT=$(mktemp -d "$RUNNER_TEMP/openstack.XXXXXXXX")
export LAB_SCRIPTS=$PWD/validation
export BASE=cf6b49b72ef3d75b0dfec014d3e6c3aaf495339e
export HEAD=1d07f2d4209586e266bb3bdc77c79b9dd106fd63
export AGENT_IMAGE=docker.io/datadog/agent@sha256:6c0747074a71f5ff960735521ea013fd1393d0994b890f045e2c261dc0ef62c5
mkdir "$LAB_ROOT/private"
summary() { printf '%s\n' "$*" | tee -a "$GITHUB_STEP_SUMMARY"; }
phase=prepare
finish() {
    local result=$?
    if (( result != 0 )); then
        summary "Stopped in $phase (exit $result); no raw logs or credentials published."
    fi
    summary 'GitHub disposes of the dedicated runner and its synthetic data at job exit.'
}
trap finish EXIT
summary 'Runner readiness passed: four CPUs, at least 12 GiB available RAM and 65 GiB free disk on the disposable runner.'

# Install into the runner itself, with no physical bridge or published service ports.
# Only accept new inbound traffic from the runner, not its external interface.
read -r uplink host_ip < <(ip -j -4 route get 192.0.2.1 | python3 -c 'import json,sys; [r]=json.load(sys.stdin); print(r["dev"], r["prefsrc"])')
[[ $uplink && $uplink != lo && $host_ip ]]
for fw in iptables ip6tables; do
    sudo -n "$fw" -C INPUT -i "$uplink" -m conntrack --ctstate NEW -j DROP 2>/dev/null || \
        sudo -n "$fw" -I INPUT 1 -i "$uplink" -m conntrack --ctstate NEW -j DROP
done

phase=runtimes
summary 'Building verified SDK and REST wheels on the same pinned Agent image.'
if timeout --kill-after=20s 10m bash "$LAB_SCRIPTS/prepare-agent.sh" >"$LAB_ROOT/private/runtimes.log" 2>&1; then
    sed -n '/^EVIDENCE /s/^EVIDENCE //p' "$LAB_ROOT/private/runtimes.log" | tee -a "$GITHUB_STEP_SUMMARY"
else
    code=$?
    sed -n '/^EVIDENCE /s/^EVIDENCE //p' "$LAB_ROOT/private/runtimes.log" | tee -a "$GITHUB_STEP_SUMMARY"
    if grep -Fq 'wheel payload mismatch' "$LAB_ROOT/private/runtimes.log"; then
        summary 'The rebuilt wheel payload did not match the previously verified artifact.'
    fi
    exit "$code"
fi

phase=devstack
pin=da2f4d73f5ad74fc8ecfbe15bd7e20f6b0982dbb
summary "Starting DevStack $pin (up to 60 minutes for stack.sh); APIs use loopback."
sudo -n install -d -o "$(id -u)" -g "$(id -g)" -m 0755 /opt/stack
timeout 2m git clone -q --depth 1 --branch stable/2026.1 https://opendev.org/openstack/devstack /opt/stack/devstack
[[ $(git -C /opt/stack/devstack rev-parse HEAD) == "$pin" ]]
virt=qemu
if sudo -n python3 - >"$LAB_ROOT/private/kvm.log" 2>&1 <<'PY'
import fcntl
import os

fd = os.open('/dev/kvm', os.O_RDWR)
try:
    os.close(fcntl.ioctl(fd, 0xAE01, 0))  # KVM_CREATE_VM; no guest runs here.
finally:
    os.close(fd)
PY
then
    summary 'A privileged KVM_CREATE_VM succeeded without booting a guest.'
    if [[ $(stat -c %G /dev/kvm) == kvm && -w /dev/kvm ]]; then
        virt=kvm
    fi
else
    summary 'Privileged KVM_CREATE_VM did not succeed; no acceleration assumed.'
fi
summary "Nova driver: libvirt/$virt. Only one CirrOS instance will be attempted."
{
    printf '[[local|localrc]]\nHOST_IP=%s\nSERVICE_HOST=127.0.0.1\n' "$host_ip"
    for name in ADMIN_PASSWORD DATABASE_PASSWORD RABBIT_PASSWORD SERVICE_PASSWORD; do
        printf '%s=%s\n' "$name" "$(openssl rand -hex 20)"
    done
    printf '%s\n' "LIBVIRT_TYPE=$virt" 'GIT_BASE=https://opendev.org' 'DOWNLOAD_DEFAULT_IMAGES=False' \
        'NEUTRON_CREATE_INITIAL_NETWORKS=False' 'PUBLIC_INTERFACE=' 'Q_ASSIGN_GATEWAY_TO_PUBLIC_BRIDGE=False' \
        'VOLUME_BACKING_FILE_SIZE=8G' 'API_WORKERS=2' 'SERVICE_TIMEOUT=150' \
        'LOG_COLOR=False' 'VERBOSE=True' 'disable_service horizon tempest dstat'
    printf '\n%s\n' '[[post-config|$GLANCE_API_CONF]]' '[DEFAULT]' 'limit_param_default = 1'
} >/opt/stack/devstack/local.conf
if (cd /opt/stack/devstack && timeout --kill-after=30s 60m ./stack.sh) >"$LAB_ROOT/private/stack.log" 2>&1; then
    summary 'DevStack stack.sh completed.'
else
    code=$?
    if (( code == 124 || code == 137 )); then
        summary 'DevStack missed its 60-minute readiness gate.'
    else
        # Report package failure categories and trace locations, never the raw log or command arguments.
        python3 "$LAB_SCRIPTS/apt-evidence.py" "$LAB_ROOT/private/stack.log" | tee -a "$GITHUB_STEP_SUMMARY"
        LAB_LOG="$LAB_ROOT/private/stack.log" python3 - <<'PY' | tee -a "$GITHUB_STEP_SUMMARY"
import os
import re
from pathlib import Path

log = Path(os.environ['LAB_LOG']).read_text(errors='replace')
phases = re.findall(r'\+\s*([A-Za-z0-9./_-]+):(?:([A-Za-z_][A-Za-z0-9_-]*):)?([0-9]+)\s+', log)
for path, function, line in phases[-8:]:
    print(f'DevStack trace location: {Path(path).name}:{line} {function}')
PY
    fi
    exit "$code"
fi
for component in devstack keystone glance nova neutron cinder placement; do
    sha=$(git -C "/opt/stack/$component" rev-parse HEAD)
    summary "$component $sha"
done

phase=seed
if ! timeout --kill-after=20s 11m bash "$LAB_SCRIPTS/seed.sh" >"$LAB_ROOT/private/seed.log" 2>&1; then
    sed -n '/^EVIDENCE /s/^EVIDENCE //p' "$LAB_ROOT/private/seed.log" | tee -a "$GITHUB_STEP_SUMMARY"
    exit 1
fi
sed -n '/^EVIDENCE /s/^EVIDENCE //p' "$LAB_ROOT/private/seed.log" | tee -a "$GITHUB_STEP_SUMMARY"

phase=compare
if timeout --kill-after=20s 14m python3 "$LAB_SCRIPTS/compare.py" 2>"$LAB_ROOT/private/comparison-errors.log" | tee -a "$GITHUB_STEP_SUMMARY"; then
    summary 'Comparison finished; review the reported observations before removing the live validation blocker.'
else
    exit 1
fi
