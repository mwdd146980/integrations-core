#!/usr/bin/env bash
set -euo pipefail
umask 077
[[ ${GITHUB_ACTIONS:-} == true && $RUNNER_ENVIRONMENT == github-hosted && $GITHUB_REPOSITORY == mwdd146980/integrations-core ]]
[[ $GITHUB_REF == refs/heads/mwdd146980/openstack-devstack-parity ]]
private="$LAB_ROOT/private"
ipc="$private/ipc"
name="ai7557-offline-agent-$GITHUB_RUN_ID"
sudo -n install -d -m 0700 "$ipc"
cat >"$private/bootstrap.yaml" <<'YAML'
hostname: ai7557-lab
api_key: '00000000000000000000000000000000'
dd_url: http://127.0.0.1:9
remote_configuration:
  enabled: false
telemetry:
  enabled: false
inventories_enabled: false
run_path: /lab-ipc
log_to_console: true
log_file: /lab-ipc/bootstrap.log
auth_token_file_path: /lab-ipc/auth_token
ipc_cert_file_path: /lab-ipc/ipc_cert.pem
YAML
chmod 0444 "$private/bootstrap.yaml"
cleanup() {
    docker logs "$name" >"$private/agent-bootstrap.log" 2>&1 || true
    docker stop -t 4 "$name" >/dev/null 2>&1 || true
    docker rm "$name" >/dev/null 2>&1 || true
}
trap cleanup EXIT
docker run -d --name "$name" --network none --cap-drop ALL --security-opt no-new-privileges \
    --volume "$ipc:/lab-ipc" --volume "$private/bootstrap.yaml:/lab-bootstrap.yaml:ro" \
    --entrypoint /opt/datadog-agent/bin/agent/agent ai7557-agent:rest -c /lab-bootstrap.yaml run >/dev/null
for ((i=0; i<25; i++)); do
    if sudo -n test -s "$ipc/auth_token" && sudo -n test -s "$ipc/ipc_cert.pem"; then
        sudo -n chown "$(id -u):$(id -g)" "$ipc/auth_token" "$ipc/ipc_cert.pem" "$ipc"
        chmod 0600 "$ipc/auth_token" "$ipc/ipc_cert.pem"
        printf '%s\n' 'The pinned Agent generated both local IPC artifacts in a container without network access.'
        exit 0
    fi
    [[ $(docker inspect --format '{{.State.Running}}' "$name") == true ]] || break
    sleep 1
done
printf '%s\n' 'Offline Agent startup did not generate both required IPC artifacts.'
docker logs "$name" >"$private/agent-bootstrap.log" 2>&1 || true
if grep -Eiq 'permission denied|operation not permitted' "$private/agent-bootstrap.log"; then
    printf '%s\n' 'Offline Agent startup reported a permission error.'
fi
exit 1
