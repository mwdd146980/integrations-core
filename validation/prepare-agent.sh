#!/usr/bin/env bash
set -euo pipefail
cd "$LAB_ROOT"
git init -q check-source
docker pull --platform linux/amd64 "$AGENT_IMAGE"
printf 'EVIDENCE Pinned Agent runtime: %s\n' "$AGENT_IMAGE"
python3 -m venv wheel-build
wheel-build/bin/python -m pip --disable-pip-version-check install hatchling==1.27.0
for spec in "sdk:$BASE:e35ffea1a365e36bf714f9b40623ebe3e2803374614d2c1e4bd08563f5c34fcf" \
            "rest:$HEAD:d18afd5dd2e79ca081c134e4944471fb3d859b0f4c7982783ae0daabf8e5be98"; do
    IFS=: read -r kind sha expected <<< "$spec"
    git -C check-source fetch --no-tags --depth 1 https://github.com/DataDog/integrations-core.git "$sha"
    [[ $(git -C check-source rev-parse FETCH_HEAD) == "$sha" ]]
    mkdir -p "$kind/src" "$kind/image"
    git -C check-source archive "$sha" openstack_controller | tar -x -C "$kind/src"
    (
        cd "$kind/src/openstack_controller"
        SOURCE_DATE_EPOCH=$(git -C "$LAB_ROOT/check-source" show -s --format=%ct "$sha") \
            "$LAB_ROOT/wheel-build/bin/python" -m hatchling build -t wheel -d "$LAB_ROOT/$kind/image"
    )
    wheels=("$kind"/image/*.whl)
    [[ ${#wheels[@]} -eq 1 && -f ${wheels[0]} ]]
    python3 - "$kind" "$sha" "$expected" "${wheels[0]}" <<'PY'
import hashlib
import sys
from pathlib import Path
from zipfile import ZipFile

kind, sha, expected, wheel = sys.argv[1:]
contents = hashlib.sha256()
with ZipFile(wheel) as archive:
    for name in sorted(archive.namelist()):
        contents.update(f'{hashlib.sha256(archive.read(name)).hexdigest()}  {name}\n'.encode())
if contents.hexdigest() != expected:
    sys.exit('wheel payload mismatch')
print(f'EVIDENCE {kind}: {sha}; wheel sha256 {hashlib.sha256(Path(wheel).read_bytes()).hexdigest()}; verified payload {expected}')
PY
    docker build --quiet --network none --build-arg "AGENT_IMAGE=$AGENT_IMAGE" -t "ai7557-agent:$kind" "$kind/image" -f - <<'DOCKER'
ARG AGENT_IMAGE
FROM ${AGENT_IMAGE}
USER root
COPY *.whl /tmp/check-wheel/
RUN /opt/datadog-agent/embedded/bin/python3.13 -m pip --disable-pip-version-check install --no-index --no-deps --force-reinstall /tmp/check-wheel/*.whl
DOCKER
    docker run --rm --network none --entrypoint /opt/datadog-agent/embedded/bin/python3.13 -i "ai7557-agent:$kind" - "$kind" <<'PY'
import importlib.metadata as md
import importlib.util
import sys
from pathlib import Path

kind = sys.argv[1]
expected = {'datadog-checks-base': '38.11.1', 'openstacksdk': '4.18.0', 'keystoneauth1': '5.19.0', 'requests': '2.34.2'}
for name, pin in expected.items():
    assert md.version(name) == pin, (name, md.version(name))
path = Path(importlib.util.find_spec('datadog_checks.openstack_controller').origin)
assert path.is_relative_to('/opt/datadog-agent/embedded')
assert (path.parent / 'api' / 'api_sdk.py').exists() == (kind == 'sdk')
print(f'EVIDENCE {kind}: verified wheel import, SDK-path presence/absence and dependency pins on Python {sys.version.split()[0]}')
PY
done
