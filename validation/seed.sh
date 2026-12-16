#!/usr/bin/env bash
set -eo pipefail
umask 077
trap 'code=$?; printf "EVIDENCE Seeder stopped at seed.sh:%s (exit %s).\n" "$LINENO" "$code"' ERR
export PATH="/opt/stack/data/venv/bin:$PATH"
cd /opt/stack/devstack
source ./openrc admin admin
set -u
[[ $OS_AUTH_URL == http://127.0.0.1/identity* && $OS_REGION_NAME == RegionOne ]]
cd "$LAB_ROOT/private"
osc() { timeout 30s openstack "$@"; }
wait_available() {
    local label=$1 deadline=$((SECONDS+90)) status
    shift
    while (( SECONDS < deadline )); do
        status=$(timeout 5s openstack "$@" -f value -c status) || return 1
        case $status in
            available) return 0 ;;
            error*) printf 'EVIDENCE Cinder %s entered an error state.\n' "$label"; return 1 ;;
        esac
        sleep 3
    done
    printf 'EVIDENCE Cinder %s did not become available within 90 seconds.\n' "$label"
    return 1
}
osc token issue -f value -c expires >/dev/null
osc service list -f json > services.json
python3 - <<'PY'
import json
from pathlib import Path

services = {row['Type'] for row in json.loads(Path('services.json').read_text())}
assert {'identity', 'image'} <= services
print('EVIDENCE Service catalog types: ' + ', '.join(sorted(services)))
PY
project=ai7557-validation
user=ai7557-observer
secret=$(openssl rand -hex 20)
project_id=$(osc project create --domain Default "$project" -f value -c id)
user_id=$(osc user create --domain Default --password "$secret" "$user" -f value -c id)
domain_id=$(osc domain show Default -f value -c id)
osc role add --project "$project_id" --user "$user_id" admin
if (unset OS_PROJECT_ID OS_PROJECT_NAME OS_PROJECT_DOMAIN_ID OS_PROJECT_DOMAIN_NAME OS_TENANT_NAME OS_TENANT_ID; export OS_SYSTEM_SCOPE=all; osc role add --system all --user "$user_id" reader) >/dev/null 2>&1; then
    printf '%s\n' 'EVIDENCE Stock policy allowed assigning system reader to the synthetic account.'
else
    printf '%s\n' 'EVIDENCE System reader assignment unavailable; verify project-scoped coverage separately.'
fi

export OS_AUTH_URL=http://127.0.0.1/identity OS_USERNAME="$user" OS_PASSWORD="$secret" OS_USER_DOMAIN_NAME=Default
export OS_PROJECT_NAME="$project" OS_PROJECT_DOMAIN_NAME=Default
unset OS_PROJECT_ID OS_USER_ID OS_SYSTEM_SCOPE OS_TENANT_ID OS_TENANT_NAME
osc token issue -f value -c expires >/dev/null
curl -fSsL --connect-timeout 10 --max-time 65 -o cirros.img \
    https://github.com/cirros-dev/cirros/releases/download/0.6.3/cirros-0.6.3-x86_64-disk.img
printf '%s\n' '7d6355852aeb6dbcd191bcda7cd74f1536cfe5cbf8a10495a7283a8396e4b75b  cirros.img' | sha256sum -c
image1=$(osc image create --private --disk-format qcow2 --container-format bare --file cirros.img ai7557-image-a -f value -c id)
image2=$(osc image create --private --disk-format qcow2 --container-format bare --file cirros.img ai7557-image-b -f value -c id)
[[ $(osc image show "$image1" -f value -c status) == active ]]
[[ $(osc image show "$image2" -f value -c status) == active ]]
printf '%s\n' 'EVIDENCE Keystone project token and two active Glance images verified.'

network= subnet= volume= snapshot= server=
if network_id=$(osc network create ai7557-private -f value -c id) && \
   subnet_id=$(osc subnet create --network "$network_id" --subnet-range 192.168.143.0/24 ai7557-subnet -f value -c id); then
    network=$network_id subnet=$subnet_id
    printf '%s\n' 'EVIDENCE Neutron network/subnet created.'
else
    printf '%s\n' 'EVIDENCE Neutron network/subnet seed incomplete.'
fi
if volume_id=$(osc volume create --size 1 ai7557-volume -f value -c id) && \
   wait_available volume volume show "$volume_id"; then
    volume=$volume_id
    if snapshot_id=$(osc volume snapshot create --volume "$volume" ai7557-snapshot -f value -c id) && \
       wait_available snapshot volume snapshot show "$snapshot_id"; then
        snapshot=$snapshot_id
    fi
fi
printf 'EVIDENCE Cinder available seed volume=%s snapshot=%s\n' "${volume:+yes}" "${snapshot:+yes}"

if [[ $network ]] && \
   server_id=$(timeout 170s openstack server create --flavor m1.tiny --image "$image1" --network "$network" --wait ai7557-server -f value -c id) && \
   [[ $(osc server show "$server_id" -f value -c status) == ACTIVE ]]; then
    server=$server_id
    printf '%s\n' 'EVIDENCE One Nova CirrOS instance reached ACTIVE.'
else
    printf '%s\n' 'EVIDENCE No verified ACTIVE Nova instance; compute seed coverage is incomplete.'
fi

export AI7557_PROJECT_ID="$project_id" AI7557_DOMAIN_ID="$domain_id" AI7557_IMAGE1="$image1" AI7557_IMAGE2="$image2"
export AI7557_NETWORK="$network" AI7557_SUBNET="$subnet" AI7557_VOLUME="$volume" AI7557_SNAPSHOT="$snapshot" AI7557_SERVER="$server"
python3 - <<'PY'
import json
import os
from pathlib import Path

fields = ('PROJECT_ID', 'DOMAIN_ID', 'IMAGE1', 'IMAGE2', 'NETWORK', 'SUBNET', 'VOLUME', 'SNAPSHOT', 'SERVER')
config = {k.lower(): os.environ['AI7557_'+k] for k in fields}
config.update({k.lower(): os.environ['OS_'+k] for k in ('USERNAME', 'PASSWORD', 'PROJECT_NAME', 'AUTH_URL')})
Path('lab.json').write_text(json.dumps(config) + '\n')
PY
