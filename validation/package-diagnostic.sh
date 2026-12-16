#!/usr/bin/env bash
set -euo pipefail
umask 077
export LC_ALL=C
[[ ${GITHUB_ACTIONS:-} == true && $RUNNER_ENVIRONMENT == github-hosted && $GITHUB_REPOSITORY == mwdd146980/integrations-core ]]
[[ $(uname -m) == x86_64 ]]
case "$GITHUB_REF:${1:-}" in
    refs/heads/mwdd146980/openstack-package-diagnostic:) resolve_only=false ;;
    refs/heads/mwdd146980/openstack-devstack-diagnostics:--resolve-only) resolve_only=true ;;
    *) exit 1 ;;
esac
source /etc/os-release
[[ $VERSION_CODENAME == noble ]]
sudo -n true

scratch=$(mktemp -d "$RUNNER_TEMP/package-probe.XXXXXXXX")
scripts=$PWD/validation
pin=da2f4d73f5ad74fc8ecfbe15bd7e20f6b0982dbb
summary() { printf '%s\n' "$*" | tee -a "$GITHUB_STEP_SUMMARY"; }
probe() {
    local label=$1 duration=$2 code=0
    shift 2
    timeout --kill-after=10s "$duration" "$@" >"$scratch/$label.log" 2>&1 || code=$?
    summary "$label: exit $code"
    python3 "$scripts/apt-evidence.py" "$scratch/$label.log" | tee -a "$GITHUB_STEP_SUMMARY"
    return "$code"
}

# Match the network restrictions and service selection of the one live attempt.
read -r uplink host_ip < <(ip -j -4 route get 192.0.2.1 | python3 -c 'import json,sys; [r]=json.load(sys.stdin); print(r["dev"], r["prefsrc"])')
[[ $uplink && $uplink != lo && $host_ip ]]
for fw in iptables ip6tables; do
    sudo -n "$fw" -C INPUT -i "$uplink" -m conntrack --ctstate NEW -j DROP 2>/dev/null || \
        sudo -n "$fw" -I INPUT 1 -i "$uplink" -m conntrack --ctstate NEW -j DROP
done
timeout 75s git clone --quiet --depth 1 --branch stable/2026.1 https://opendev.org/openstack/devstack "$scratch/devstack"
[[ $(git -C "$scratch/devstack" rev-parse HEAD) == "$pin" ]]
summary "Ubuntu $VERSION_ID ($(uname -r)); DevStack prereq definition $pin."
{
    printf 'HOST_IP=%s\nSERVICE_HOST=127.0.0.1\n' "$host_ip"
    printf '%s\n' 'LIBVIRT_TYPE=qemu' 'DOWNLOAD_DEFAULT_IMAGES=False' 'disable_service horizon tempest dstat'
} >"$scratch/devstack/localrc"
(
    # stackrc and its helpers expect optional configuration variables to be unset.
    set +u
    export TOP_DIR="$scratch/devstack"
    source "$TOP_DIR/stackrc"
    GetDistro
    FILES="$TOP_DIR/files"
    packages=$(get_packages "general,$ENABLED_SERVICES")
    packages+=" $(get_plugin_packages)"
    if is_ubuntu && [[ " $packages " == *' dkms '* ]]; then
        packages+=" linux-headers-$(uname -r)"
    fi
    printf '%s\n' $packages | sort -u >"$scratch/packages"
) >"$scratch/prereq-selection.log" 2>&1
mapfile -t packages <"$scratch/packages"
(( ${#packages[@]} > 10 ))
for package in "${packages[@]}"; do
    [[ $package =~ ^[a-z0-9][a-z0-9.+:-]*$ ]]
done
summary "DevStack selected ${#packages[@]} Apt prerequisites. This diagnostic does not install or start services."
ret=0
update_options=(-o Acquire::Retries=0)
resolve_options=()
if $resolve_only; then
    [[ ${#packages[@]} -eq 69 ]]
    update_options+=(-o APT::Update::Error-Mode=any)
    resolve_options+=(--no-remove)
fi
probe update 165s sudo -n apt-get "${update_options[@]}" update || ret=$?
if $resolve_only; then
    (( ret == 0 )) || exit "$ret"
    summary 'PostgreSQL APT candidates after restoring the signed source:'
    apt-cache policy postgresql-common postgresql-server-dev-all libpq-dev | \
        awk '/^[[:alnum:]][^ ]*:$|^  (Installed|Candidate):/' | tee -a "$GITHUB_STEP_SUMMARY"
    expected_origin=$(apt-cache policy postgresql-common postgresql-server-dev-all | awk '/^  Candidate: .*pgdg/ {count++} END {print count+0}')
    if [[ $expected_origin != 2 ]]; then
        summary 'Expected PostgreSQL candidates from noble-pgdg did not both appear. DevStack will not start.'
        exit 1
    fi
fi
if ! probe resolve 90s sudo -n apt-get -s "${resolve_options[@]}" -o Dpkg::Options::=--force-confold --assume-yes install "${packages[@]}"; then
    summary 'Stopped at dependency resolution; no package installation attempted.'
    exit 1
fi
if $resolve_only; then
    summary 'Package gate passed: all 69 pinned DevStack prerequisites resolve without removals; the live job can start.'
    exit 0
fi
if ! probe download 240s sudo -n apt-get --download-only -o Acquire::Retries=0 -o Dpkg::Options::=--force-confold --assume-yes install "${packages[@]}"; then
    summary 'Stopped at package download; no package installation attempted.'
    exit 1
fi
if (( ret != 0 )); then
    summary 'Dependency resolution and downloads passed with the available package indexes, but index refresh failed.'
    exit "$ret"
fi
summary 'Index refresh, dependency resolution, and downloads passed. No package installation, maintainer scripts, or OpenStack startup were attempted.'
