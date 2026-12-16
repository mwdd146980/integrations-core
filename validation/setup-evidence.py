import re
import subprocess
import sys
from collections import deque
from collections.abc import Iterable
from pathlib import Path, PurePosixPath


TRACE = re.compile(r'^\s*(\++)\s*([\w./-]+):([a-zA-Z0-9_-]+):(\d+)\s*:?\s*(.*)$')
STAGES = (
    'Installing package prerequisites', 'Installing OpenStack project source',
    'Starting rsyslog', 'Starting Keystone', 'Configuring Horizon', 'Configuring Glance',
    'Configuring Neutron', 'Configuring Swift', 'Configuring Cinder', 'Configuring placement',
    'Configuring Nova', 'Starting Swift', 'Starting Nova API', 'Starting OVN services',
    'Starting Neutron', 'Starting Placement', 'Creating initial neutron network elements',
    'Starting Nova', 'Starting Cinder', 'Starting Glance', 'Uploading images', 'Starting Horizon',
    'Configuring lvm.conf global device filter',
)
FAILURE_CLASSES = {
    'Git network failure': re.compile(r'^fatal: .*?(?:unable to access|could not read from remote repository|early EOF)', re.I),
    'Git ref unavailable': re.compile(r'^fatal: .*?(?:couldn.t find remote ref|remote branch .* not found)', re.I),
    'Python dependency resolution failure': re.compile(r'^(?:ERROR: .*?(?:ResolutionImpossible|No matching distribution found|dependency conflict))', re.I),
    'Python build subprocess failure': re.compile(r'^error: subprocess-exited-with-error\b', re.I),
    'Systemd service failure': re.compile(r'^Job for [\w@.-]+\.service failed\b'),
    'Missing executable': re.compile(r'(^|: )command not found\s*$'),
    'Service port already in use': re.compile(r'\b(?:address already in use|port is already allocated)\b', re.I),
    'Storage capacity error': re.compile(r'\bNo space left on device\b', re.I),
    'Required resource unavailable': re.compile(r'(?:Permission denied|Operation not permitted|No such file or directory)\s*$', re.I),
}
CLEANUP = {'err_trap', 'exit_trap', 'kill_spinner', 'worlddump'}


def collect(lines: Iterable[str], tracked: set[str]) -> list[str]:
    stage = None
    explicit = None
    locations = deque(maxlen=6)
    failure_classes = set()
    for raw in lines:
        text = raw.strip()
        trace = TRACE.match(text)
        if not trace:
            if text in STAGES:
                stage = text
            for category, pattern in FAILURE_CLASSES.items():
                if pattern.search(text):
                    failure_classes.add(category)
            continue
        depth, file, function, line, command = trace.groups()
        file = PurePosixPath(file.removeprefix('/opt/stack/devstack/')).as_posix()
        if file not in tracked:
            continue
        action, _, argument = command.partition(' ')
        if action == 'exit_trap' and file == 'stack.sh' and depth == '+':
            break
        if action == 'echo_summary':
            phase = argument.strip("'\"")
            if phase in STAGES:
                stage = phase
        elif function not in CLEANUP:
            if action in ('err_trap', 'die'):
                explicit = f'{file}:{line} ({function}, {action})'
            location = f'{file}:{line} ({function})'
            if not locations or location != locations[-1]:
                locations.append(location)
    output = [f'Last DevStack stage reached: {stage or "no recognized service/setup milestone"}']
    if explicit:
        output.append(f'DevStack reported a failure at {explicit}.')
    if locations:
        output.append('Last tracked source locations before cleanup:')
        output.extend(f'  {location}' for location in locations)
    else:
        output.append('No tracked DevStack failure location found.')
    output.extend(f'Diagnostic category: {category}' for category in sorted(failure_classes))
    return output


if __name__ == '__main__':
    root = sys.argv[2]
    committed = subprocess.check_output(['git', '-C', root, 'ls-files', '-z'], text=True)
    with Path(sys.argv[1]).open(errors='replace') as stream:
        for item in collect(stream, set(committed.split('\0'))):
            print(item)
