#!/usr/bin/env bash
set -euo pipefail
umask 077
[[ ${GITHUB_ACTIONS:-} == true && $RUNNER_ENVIRONMENT == github-hosted && $GITHUB_REPOSITORY == mwdd146980/integrations-core ]]
[[ $GITHUB_REF == refs/heads/mwdd146980/openstack-devstack-parity ]]
cd "$LAB_ROOT/private"

# The published runner image installs MySQL with a preset root password.
# Rotate it only after proving we reached that exact local account via TCP.
write_options() {
    printf '[client]\nuser=root\npassword=%s\nhost=127.0.0.1\nprotocol=tcp\n' "$2" >"$1"
}
login() {
    local options=$PWD/$1
    shift
    timeout --kill-after=3s 12s mysql --defaults-file="$options" --batch --skip-column-names "$@"
}
if ! timeout --kill-after=5s 45s sudo -n systemctl start mysql.service > mysql-start.log 2>&1; then
    printf '%s\n' 'MySQL preflight: could not start the runner image MySQL service.'
    exit 1
fi
write_options mysql-initial.cnf root
if [[ $(login mysql-initial.cnf -e 'SELECT CURRENT_USER();' 2> mysql-initial.log) != root@localhost ]]; then
    printf '%s\n' 'MySQL preflight: the published image credential did not authenticate as root@localhost via loopback TCP.'
    exit 1
fi
password=$(openssl rand -hex 20)
write_options mysql-next.cnf "$password"
if login mysql-next.cnf -e 'SELECT CURRENT_USER();' > mysql-before.log 2>&1 || ! grep -q '^ERROR 1045 ' mysql-before.log; then
    printf '%s\n' 'MySQL preflight: did not observe the expected access denial with the new DevStack credential before rotation.'
    exit 1
fi
printf '%s\n' 'MySQL preflight: image credential works; the fresh DevStack credential receives MySQL access denied (1045) before rotation.'
if ! printf "ALTER USER 'root'@'localhost' IDENTIFIED BY '%s';\n" "$password" | login mysql-initial.cnf > mysql-rotate.log 2>&1; then
    printf '%s\n' 'MySQL preflight: password rotation failed.'
    exit 1
fi
if [[ $(login mysql-next.cnf -e 'SELECT CURRENT_USER();' 2> mysql-next.log) != root@localhost ]]; then
    printf '%s\n' 'MySQL preflight: rotated credential did not authenticate; no DevStack startup.'
    exit 1
fi
if login mysql-initial.cnf -e 'SELECT CURRENT_USER();' > mysql-old-rejected.log 2>&1 || ! grep -q '^ERROR 1045 ' mysql-old-rejected.log; then
    printf '%s\n' 'MySQL preflight: could not prove that the image credential stopped working; no DevStack startup.'
    exit 1
fi
printf '%s\n' "$password" > database-password
printf '%s\n' 'MySQL gate passed: rotated credential works over loopback TCP, and the image credential no longer works.'
