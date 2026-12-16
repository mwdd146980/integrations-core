#!/usr/bin/env bash
set -euo pipefail
umask 077
export LC_ALL=C
[[ ${GITHUB_ACTIONS:-} == true && $RUNNER_ENVIRONMENT == github-hosted && $GITHUB_REPOSITORY == mwdd146980/integrations-core ]]
[[ $GITHUB_REF == refs/heads/mwdd146980/openstack-devstack-diagnostics && $(uname -m) == x86_64 ]]
source /etc/os-release
[[ $VERSION_CODENAME == noble ]]

scratch=$(mktemp -d "$RUNNER_TEMP/pgdg-key.XXXXXXXX")
export GNUPGHOME=$scratch
keyring=/etc/apt/keyrings/ai7557-pgdg.asc
sourcefile=/etc/apt/sources.list.d/ai7557-pgdg.sources
preferences=/etc/apt/preferences.d/ai7557-pgdg
# Don't overwrite an existing source or keyring on an unexpected runner image.
[[ ! -e $keyring && ! -e $sourcefile && ! -e $preferences ]]
if grep -siq 'apt.postgresql.org' /etc/apt/sources.list /etc/apt/sources.list.d/*.sources /etc/apt/sources.list.d/*.list; then
    printf '%s\n' 'The runner already declares a PostgreSQL APT source; stopping rather than adding a conflicting entry.'
    exit 1
fi
printf 'PostgreSQL APT candidates before restoring the source:\n'
apt-cache policy postgresql-common postgresql-server-dev-all libpq-dev | awk '/^[[:alnum:]][^ ]*:$|^  (Installed|Candidate):/'

curl -fsSL --proto '=https' --connect-timeout 10 --max-time 40 \
    https://www.postgresql.org/media/keys/ACCC4CF8.asc -o "$scratch/key.asc"
expected=B97B0AFCAA1A47F044F244A07FCC7D46ACCC4CF8
actual=$(gpg --batch --with-colons --show-keys "$scratch/key.asc" | awk -F: '
    $1 == "pub" { ++keys; primary=1 }
    $1 == "fpr" && primary { fingerprint=$10; primary=0 }
    END { if (keys != 1 || !fingerprint) exit 1; print fingerprint }
')
[[ $actual == "$expected" ]]

sudo -n install -D -m 0644 "$scratch/key.asc" "$keyring"
sudo -n tee "$sourcefile" >/dev/null <<EOF
Types: deb
URIs: https://apt.postgresql.org/pub/repos/apt
Suites: noble-pgdg
Components: main
Architectures: amd64
Signed-By: $keyring
EOF
sudo -n tee "$preferences" >/dev/null <<'EOF'
Package: postgresql* libpq* pgdg-keyring
Pin: origin apt.postgresql.org
Pin-Priority: 500

Package: *
Pin: origin apt.postgresql.org
Pin-Priority: -1
EOF
printf '%s\n' "Restored signed noble-pgdg for PostgreSQL packages only (key $expected)."
