import re
import sys
from pathlib import Path
from urllib.parse import urlsplit


PACKAGE = r'[a-z0-9][a-z0-9.+:-]*'
DEP = re.compile(rf'^\s*({PACKAGE})\s*:\s*(Depends|PreDepends|Conflicts|Breaks)\s*:\s*({PACKAGE})\b')
MISSING = re.compile(rf"^E: (?:Unable to locate package ({PACKAGE})|Package '({PACKAGE})' has no installation candidate)")
URL = re.compile(r'https?://[^\s\'"<>]+')
DEB = re.compile(r'/([a-z0-9][a-z0-9.+%_:-]*\.deb)(?:\s|$)', re.I)


def collect(log: str) -> list[str]:
    evidence = set()
    for line in log.splitlines():
        dependency = DEP.match(line)
        missing = MISSING.match(line)
        if dependency:
            package, relation, other = dependency.groups()
            evidence.add(f'{package} {relation}{" on" if relation.endswith("Depends") else ""} {other}')
        elif missing:
            evidence.add(f'{missing[1] or missing[2]}: no installation candidate')
        elif ('unmet dependencies' in line or 'Unable to correct problems' in line):
            evidence.add('APT: unable to resolve packages')
        if not line.startswith(('E:', 'W:', 'Err:')):
            continue
        statuses = {
            '404': 'HTTP 404', '403': 'HTTP 403', 'connection timed out': 'connection timeout',
            'connection failed': 'connection failed', 'temporary failure resolving': 'DNS failure',
            'could not resolve': 'DNS failure', 'hash sum mismatch': 'hash mismatch',
            'not signed': 'repository signature failure', 'no_pubkey': 'repository signing key missing',
            'release file': 'release metadata error', 'could not get lock': 'package-manager lock held',
            'no space left': 'out of disk space', 'dpkg was interrupted': 'interrupted dpkg state',
        }
        lower = line.lower()
        # Do not match an HTTP number inside a repository URL or package version.
        without_url = URL.sub('', lower)
        reasons = [label for text, label in statuses.items()
                   if (re.search(rf'\b{text}\s+[a-z]', without_url) if text.isdigit() else text in without_url)]
        if not reasons and 'failed to fetch' in lower:
            reasons.append('fetch failed')
        for reason in reasons:
            match = URL.search(line)
            host = urlsplit(match[0]).hostname if match else None
            source = f' from {host}' if host and re.fullmatch(r'[a-zA-Z0-9.-]+', host) else ''
            deb = DEB.search(line)
            package_file = f' ({deb[1]})' if deb else ''
            evidence.add(f'APT: {reason}{source}{package_file}')
    return sorted(evidence)


if __name__ == '__main__':
    for item in collect(Path(sys.argv[1]).read_text(errors='replace')):
        print(item)
