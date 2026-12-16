import http.client
import json
import os
import re
import subprocess
import sys
import threading
import time
import traceback
import urllib.parse
import urllib.request
from collections import Counter
from contextlib import closing
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


RESOURCE_SERIES = {
    'images': ('openstack.glance.image.count', 'image_id', ('image1', 'image2')),
    'server': ('openstack.nova.server.count', 'server_id', ('server',)),
    'network': ('openstack.neutron.network.count', 'network_id', ('network',)),
    'volume': ('openstack.cinder.volume.count', 'volume_id', ('volume',)),
    'snapshot': ('openstack.cinder.snapshot.count', 'snapshot_id', ('snapshot',)),
}


def verify_cloud(data: dict) -> dict:
    auth = {'auth': {'identity': {'methods': ['password'], 'password': {'user': {
        'name': data['username'], 'password': data['password'], 'domain': {'name': 'Default'},
    }}}}}
    origin = data['auth_url']
    assert origin == 'http://127.0.0.1/identity'
    url = origin + '/v3/auth/tokens'
    headers = {'Content-Type': 'application/json'}
    request = urllib.request.Request(url, data=json.dumps(auth).encode(), headers=headers)
    with urllib.request.urlopen(request, timeout=20) as response:
        assert response.status == 201
        token = response.headers['X-Subject-Token']
    request = urllib.request.Request(origin + '/v3/auth/projects', headers={'X-Auth-Token': token})
    with urllib.request.urlopen(request, timeout=20) as response:
        assert data['project_id'] in {project['id'] for project in json.load(response)['projects']}
    auth['auth']['scope'] = {'project': {'id': data['project_id']}}
    request = urllib.request.Request(url, data=json.dumps(auth).encode(), headers=headers)
    with urllib.request.urlopen(request, timeout=20) as response:
        assert response.status == 201
        token = response.headers['X-Subject-Token']
        catalog = json.load(response)['token']['catalog']
    nonlocal_services = sorted({service['type'] for service in catalog for endpoint in service['endpoints']
                                if urllib.parse.urlsplit(endpoint['url']).hostname != '127.0.0.1'})
    if nonlocal_services:
        print(json.dumps({'non_loopback_catalog_service_types': nonlocal_services}), flush=True)
        raise SystemExit(1)
    images = next(service for service in catalog if service['type'] == 'image')
    endpoint = next(ep['url'] for ep in images['endpoints'] if ep['interface'] == 'public' and ep['region'] == 'RegionOne')
    endpoint = endpoint.rstrip('/')
    if not endpoint.endswith('/v2'):
        endpoint += '/v2'
    pages = {}
    for name, suffix in [('default', ''), ('limit_1', '?limit=1')]:
        request = urllib.request.Request(endpoint + '/images' + suffix, headers={'X-Auth-Token': token})
        with urllib.request.urlopen(request, timeout=20) as response:
            result = json.load(response)
        pages[name] = len(result['images']) == 1 and bool(result.get('next'))
    print(json.dumps({'keystone_token_and_project_discovery': True, 'local_catalog': sorted(s['type'] for s in catalog),
                      'real_glance_next_link': pages}), flush=True)
    return pages


def evidence(result: dict, data: dict, endpoint: str) -> tuple[dict, dict]:
    aggregator = result['aggregator']
    metrics = [row for row in aggregator.get('metrics', []) if row.get('metric', '').startswith('openstack.')]
    checks = {row.get('check', row.get('name', 'unknown')): row['status'] for row in aggregator.get('service_checks', [])}
    series, tag_keys = {}, {}
    for row in metrics:
        metric = row['metric']
        tags = row.get('tags') or []
        tag_keys.setdefault(metric, set()).update(tag.partition(':')[0] for tag in tags)
        if not metric.endswith(('.response_time', '.uptime')):
            key = metric, tuple(sorted(tag for tag in tags if not tag.startswith('keystone_server:')))
            series[key] = tuple(point[1] for point in row.get('points', []))
    counts = {}
    for kind, (metric, tag, fields) in RESOURCE_SERIES.items():
        observed = {t for row in metrics if row['metric'] == metric for t in (row.get('tags') or [])}
        wanted = {f"{tag}:{data[field]}" for field in fields if data.get(field)}
        counts[kind] = [len(wanted & observed), len(wanted)]
    return {
        'runner_errors': result.get('runner', {}).get('TotalErrors'),
        'target_project_tag_seen': any(f"project_id:{data.get('project_id')}" in (r.get('tags') or []) for r in metrics),
        'auth_url_tag_matches': any(f'keystone_server:{endpoint}' in (r.get('tags') or []) for r in metrics),
        'namespace_counts': dict(Counter(row['metric'].split('.')[1] for row in metrics)),
        'service_checks': checks, 'seeded': counts,
        'tag_keys': {metric: sorted(keys) for metric, keys in sorted(tag_keys.items())},
    }, series


def difference(left: dict, right: dict) -> dict:
    common = left.keys() & right.keys()
    missing = sorted(left.keys() - right.keys())
    zero = {k for k in missing if left[k] and all(value == 0 for value in left[k])}
    return {'common_series': len(common),
            'baseline_only': dict(Counter(k[0] for k in missing)),
            'baseline_only_zero': dict(Counter(k[0] for k in missing if k in zero)),
            'baseline_only_nonzero_or_empty': dict(Counter(k[0] for k in missing if k not in zero)),
            'candidate_only': dict(Counter(k[0] for k in sorted(right.keys() - left.keys()))),
            'changed_values': dict(Counter(k[0] for k in sorted(common) if left[k] != right[k]))}


def agent_result(output: str) -> dict:
    # One-shot INFO logging may share the stream with the JSON payload.
    for candidate in re.finditer(r'(?m)^\[\s*\{', output):
        try:
            value, _ = json.JSONDecoder().raw_decode(output, candidate.start())
            [result] = value
        except (ValueError, TypeError):
            continue
        if isinstance(result, dict) and 'aggregator' in result:
            return result
    raise ValueError('No Agent check JSON payload')


def run_case(root: Path, data: dict, name: str, kind: str, *, direct: bool = False, versioned: bool = False,
             limit: int | None = None, timeout: int = 15, proxy: str | None = None,
             offline: bool = False) -> tuple[dict, dict]:
    folder = root / name
    check_dir = folder / 'conf.d/openstack_controller.d'
    check_dir.mkdir(parents=True, mode=0o700)
    (folder / 'run').mkdir(mode=0o700)
    endpoint = proxy or data['auth_url']
    if versioned:
        endpoint += '/v3/'
    instance = {'use_legacy_check_version': False, 'endpoint_interface': 'public', 'endpoint_region_id': 'RegionOne',
                'timeout': timeout, 'skip_proxy': True, 'use_agent_proxy': False,
                'components': dict.fromkeys(('load-balancer', 'bare-metal', 'heat', 'swift'), False)}
    if limit is not None:
        instance['paginated_limit'] = limit
    ipc = Path(os.environ['LAB_ROOT']) / 'private/ipc'
    mounts = ['--volume', f'{folder}:/lab-case', '--volume', f'{ipc}:/lab-ipc:ro']
    if direct:
        instance.update(keystone_server_url=endpoint, username=data['username'], password=data['password'],
                        domain_id=data['domain_id'])
    else:
        config = {'clouds': {'ai7557': {'auth': {'auth_url': endpoint, 'username': data['username'],
                    'password': data['password'], 'user_domain_name': 'Default', 'project_domain_name': 'Default'}}}}
        cloudfile = folder / 'clouds.yaml' if versioned or proxy else root / 'shared-clouds.yaml'
        if cloudfile.exists():
            assert json.loads(cloudfile.read_text()) == config
        else:
            cloudfile.write_text(json.dumps(config) + '\n')
        mounts.extend(('--volume', f'{cloudfile}:/clouds.yaml:ro'))
        instance.update(openstack_cloud_name='ai7557', openstack_config_file_path='/clouds.yaml')
    if proxy:
        instance['components'].update(dict.fromkeys(('compute', 'block-storage', 'network', 'image'), False))
    conf = {'hostname': 'ai7557-lab', 'confd_path': '/lab-case/conf.d', 'run_path': '/lab-case/run',
            'auth_token_file_path': '/lab-ipc/auth_token', 'ipc_cert_file_path': '/lab-ipc/ipc_cert.pem',
            'dd_url': 'http://127.0.0.1:9', 'remote_configuration': {'enabled': False},
            'inventories_enabled': False, 'telemetry': {'enabled': False}}
    (folder / 'datadog.yaml').write_text(json.dumps(conf) + '\n')
    (check_dir / 'conf.yaml').write_text(json.dumps({'init_config': {}, 'instances': [instance]}) + '\n')
    start = time.monotonic()
    stdout_path, stderr_path = folder / 'stdout.txt', folder / 'stderr.txt'
    with stdout_path.open('w') as stdout, stderr_path.open('w') as stderr:
        proc = subprocess.run(['timeout', '--kill-after=5s', '80s', 'docker', 'run', '--rm',
            '--network', 'none' if offline else 'host', '--env', 'DD_LOG_LEVEL=INFO',
            '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges', '--user', f'{os.getuid()}:{os.getgid()}',
            *mounts, '--entrypoint', '/opt/datadog-agent/bin/agent/agent', f'ai7557-agent:{kind}',
            '-c', '/lab-case/datadog.yaml', 'check', 'openstack_controller', '--json'], stdout=stdout, stderr=stderr)
    details = {'case': name, 'seconds': round(time.monotonic() - start, 2), 'exit': proc.returncode}
    stdout_text = stdout_path.read_text(errors='replace')
    log = stdout_text + '\n' + stderr_path.read_text(errors='replace')
    lower_log = log.lower()
    details.update(agent_authorized='User successfully authorized' in log,
        agent_project_authorized='User successfully authorized (project scope)' in log,
        agent_read_timeout='read timed out' in lower_log)
    try:
        result = agent_result(stdout_text)
        report, series = evidence(result, data, endpoint)
        report['valid_agent_json'] = True
    except (TypeError, ValueError, KeyError):
        categories = {'auth token': 'IPC token initialization', 'ipc cert': 'IPC certificate initialization',
                      'permission denied': 'permission error', 'unable to load the check': 'check loading error',
                      'no valid check': 'no check instance', 'python initialization': 'Python initialization'}
        report = {'valid_agent_json': False, 'diagnostic_categories': sorted({label for text, label in categories.items()
                                                                              if text in lower_log})}
        series = {}
    report.update(details)
    print(json.dumps(report), flush=True)
    return report, series


def delayed_case(root: Path, data: dict, name: str, configured_timeout: int) -> dict:
    delay = 4
    token_request_times = []
    token_response_times = []

    class DelayProxy(BaseHTTPRequestHandler):
        def log_message(self, *_args: object) -> None:
            pass

        def proxy(self) -> None:
            if not self.path.startswith('/identity'):
                self.send_error(404)
                return
            token_request = self.command == 'POST' and self.path == '/identity/v3/auth/tokens'
            if token_request:
                token_request_times.append(time.monotonic())
                time.sleep(delay)
            try:
                with closing(http.client.HTTPConnection('127.0.0.1', 80, timeout=8)) as upstream:
                    body = self.rfile.read(int(self.headers.get('Content-Length', '0')))
                    headers = {k: v for k, v in self.headers.items() if k.lower() not in ('host', 'connection')}
                    upstream.request(self.command, self.path, body or None, headers)
                    response = upstream.getresponse()
                    payload = response.read()
                    self.send_response(response.status)
                    for key, value in response.getheaders():
                        if key.lower() not in ('connection', 'transfer-encoding', 'content-length'):
                            self.send_header(key, value)
                    self.send_header('Content-Length', str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                    if token_request and response.status == 201:
                        token_response_times.append(time.monotonic())
            except (BrokenPipeError, ConnectionResetError, TimeoutError):
                pass

        do_GET = do_POST = proxy

    with ThreadingHTTPServer(('127.0.0.1', 0), DelayProxy) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            proxy = f'http://127.0.0.1:{server.server_port}/identity'
            result, _ = run_case(root, data, name, 'rest', timeout=configured_timeout, proxy=proxy)
            checked_at = time.monotonic()
            first_request = token_request_times[0] if token_request_times else None
            evidence = {'timeout_control': name, 'configured_seconds': configured_timeout, 'delay_seconds': delay,
                        'token_requests': len(token_request_times), 'token_response_delivered': len(token_response_times),
                        'exited_before_delayed_token_release': first_request is not None and checked_at < first_request + delay,
                        'seconds_after_first_token_request': round(checked_at - first_request, 2) if first_request is not None else None,
                        'agent_authorized': result['agent_authorized']}
            print(json.dumps(evidence), flush=True)
            return evidence
        finally:
            server.shutdown()


def timeout_observed(short: dict, long: dict) -> bool:
    return (short['token_requests'] > 0 and short['exited_before_delayed_token_release']
            and short['token_response_delivered'] == 0 and not short['agent_authorized']
            and long['token_response_delivered'] > 0 and long['agent_authorized'])


def main() -> None:
    root = Path(os.environ['LAB_ROOT']) / 'private'
    if sys.argv[1:] == ['--smoke']:
        smoke = root / 'smoke'
        smoke.mkdir(mode=0o700)
        fake = {'auth_url': 'http://127.0.0.1:9/identity', 'username': 'offline', 'password': 'not-a-secret'}
        for kind in ('sdk', 'rest'):
            result, _ = run_case(smoke, fake, f'{kind}_offline', kind, offline=True)
            if not result['valid_agent_json'] or 'controller' not in result['namespace_counts']:
                print(f'Offline Agent check startup failed for {kind}; no DevStack startup.', flush=True)
                raise SystemExit(1)
        print('Both one-shot Agent checks loaded the integration and emitted its controller metric with networking disabled.', flush=True)
        return
    data = json.loads((root / 'lab.json').read_text())
    pages = verify_cloud(data)
    sdk, sdk_series = run_case(root, data, 'sdk_file', 'sdk')
    rest, rest_series = run_case(root, data, 'rest_file', 'rest')
    versioned, versioned_series = run_case(root, data, 'rest_file_v3', 'rest', versioned=True)
    direct, direct_series = run_case(root, data, 'rest_direct', 'rest', direct=True)
    explicit, explicit_series = run_case(root, data, 'rest_file_page1', 'rest', limit=1)
    for name, left, right in [('sdk_to_rest_same_clouds_yaml', sdk_series, rest_series),
                              ('rest_to_v3', rest_series, versioned_series),
                              ('rest_to_direct', rest_series, direct_series),
                              ('rest_to_explicit_page_size', rest_series, explicit_series)]:
        print(json.dumps({'comparison': name, **difference(left, right)}), flush=True)
    short = delayed_case(root, data, 'timeout_short', 1)
    long = delayed_case(root, data, 'timeout_long', 12)
    measured_timeout = timeout_observed(short, long)
    core = (all(report.get('agent_authorized') and report['exit'] == 0 for report in (sdk, rest, versioned, direct))
            and all(sdk.get('seeded', {}).get(service) == rest.get('seeded', {}).get(service)
                    == versioned.get('seeded', {}).get(service) == [count, count]
                    for service, count in [('images', 2), ('network', 1), ('server', 1), ('volume', 1), ('snapshot', 1)]))
    paginated = all(pages.values()) and explicit.get('seeded', {}).get('images') == [2, 2]
    parity = not difference(sdk_series, rest_series)['baseline_only_nonzero_or_empty']
    print(json.dumps({'all_core_seeded_metrics_seen': core, 'real_glance_paging_verified': paginated,
                      'same_sdk_rest_service_checks': sdk.get('service_checks') == rest.get('service_checks'),
                      'no_nonzero_sdk_only_series': parity, 'controlled_timeout_verified': measured_timeout}), flush=True)
    if not (core and paginated and measured_timeout and parity):
        raise SystemExit(1)


if __name__ == '__main__':
    os.umask(0o077)
    try:
        main()
    except Exception as error:
        frames = [frame for frame in traceback.extract_tb(error.__traceback__) if frame.filename == __file__]
        site = f'compare.py:{frames[-1].lineno}' if frames else 'comparison'
        print(f'{site} stopped with {type(error).__name__}; raw error kept on the runner.', flush=True)
        raise
