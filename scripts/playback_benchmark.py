"""Shared Release test runner for the playback and loop measurement scripts."""
import datetime
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]

def run_benchmark(*, source, label, device, test_class, log_name, result_prefix, derived_data, reports, build_only=False):
    if not label.replace('-', '').isalnum():
        raise ValueError("Use a label made of letters, digits and hyphens")
    subprocess.run(['python3', 'scripts/generate_project.py'], cwd=source, check=True)
    devices = json.loads(subprocess.check_output(
        ['xcrun', 'simctl', 'list', 'devices', 'available', '--json'], text=True))['devices']
    included = {test_class + '.swift', 'BenchmarkFixture.swift'}
    excluded = [p.name for p in (source / 'CoachInsightsTests').rglob('*.swift') if p.name not in included]
    failed = False
    for kind, title in [('iphone', 'iPhone'), ('ipad', 'iPad')]:
        if device not in {'both', kind}:
            continue
        uid = next(d['udid'] for group in devices.values() for d in group if d['name'] == f'CoachInsights 1.0 {title} QA')
        if not build_only:
            # A simulator booted by xcodebuild may shut down before we can read its reports.
            subprocess.run(['xcrun', 'simctl', 'bootstatus', uid, '-b'], check=True)
        out = ROOT / 'artifacts/v1.0.1' / label / kind
        out.mkdir(parents=True, exist_ok=True)
        started = datetime.datetime.now()
        result_path = out / f'{result_prefix}-{started:%H%M%S}.xcresult'
        print(f'{kind}: {out}', flush=True)
        with (out / log_name).open('w') as log:
            result = subprocess.run(['xcodebuild', '-project', 'CoachInsights.xcodeproj', '-scheme', 'CoachInsights',
                '-configuration', 'Release', '-destination', f'platform=iOS Simulator,id={uid}',
                '-derivedDataPath', str(derived_data), '-resultBundlePath', str(result_path),
                '-parallel-testing-enabled', 'NO', 'CODE_SIGNING_ALLOWED=NO', 'ENABLE_TESTABILITY=YES',
                'EXCLUDED_SOURCE_FILE_NAMES=' + ' '.join(excluded), '-only-testing:CoachInsightsTests/' + test_class,
                'build-for-testing' if build_only else 'test'], cwd=source, stdout=log, stderr=subprocess.STDOUT)
        if build_only:
            return result.returncode
        container = subprocess.run(['xcrun', 'simctl', 'get_app_container', uid, 'com.coachinsights.CoachInsights', 'data'],
                                   capture_output=True, text=True)
        passed = result.returncode == 0 and container.returncode == 0
        for source_name, dest_name in reports.items():
            report = Path(container.stdout.strip()) / 'Documents' / source_name
            if container.returncode == 0 and report.exists() and report.stat().st_mtime >= started.timestamp():
                (out / dest_name).write_bytes(report.read_bytes())
            else:
                print(f'{kind}: missing report for this run: {source_name}', flush=True)
                passed = False
        print(f'{kind}: {"PASS" if passed else "FAIL"}', flush=True)
        failed |= not passed
    return int(failed)
