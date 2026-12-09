"""Hosted CI only: install the archived Runner.app on one explicitly named simulator."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import time


RUNTIME = 'com.apple.CoreSimulator.SimRuntime.iOS-26-5'
BUNDLE_ID = 'ru.shifrsvyaz.shifrClient'
SETTINGS = 'com.apple.Preferences'
MODELS = ('iPhone 17', 'iPad (A16)')
UDID = re.compile(r'[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}', re.I)


def choose_device(doc, model):
    devices = [d for d in doc['devices'].get(RUNTIME, [])
               if d['name'] == model and d.get('isAvailable') is True]
    if len(devices) != 1:
        raise ValueError(f'expected exactly one available {model} in {RUNTIME}, found {len(devices)}')
    device = devices[0]
    if not UDID.fullmatch(device['udid']) or device['state'] not in ('Booted', 'Shutdown'):
        raise ValueError(f'unexpected simulator identity or state for {model}')
    return device['udid'], device['state']


def sim(*args, timeout=100):
    cmd = ['xcrun', 'simctl', *map(str, args)]
    print(f'{" ".join(cmd)} (limit {timeout}s)', flush=True)
    start = time.monotonic()
    output = subprocess.check_output(cmd, text=True, timeout=timeout)
    print(f'simctl {args[0]} finished in {time.monotonic() - start:.1f}s', flush=True)
    return output.strip()


def launch_once(udid, bundle, timeout):
    output = sim('launch', '--terminate-running-process', udid, bundle, timeout=timeout)
    match = re.fullmatch(re.escape(bundle) + r':\s*([1-9][0-9]*)', output)
    if not match:
        raise ValueError(f'simctl launch did not report a PID for {bundle}')
    return int(match[1])


def report_launch_log(udid):
    # Only simulator lifecycle messages for the two launches, not client output.
    predicate = ('(process == "SpringBoard" OR process == "runningboardd" OR process == "launchd_sim") '
                 f'AND (eventMessage CONTAINS "{BUNDLE_ID}" OR eventMessage CONTAINS "{SETTINGS}")')
    try:
        log = sim('spawn', udid, 'log', 'show', '--last', '5m', '--info', '--style', 'compact',
                  '--predicate', predicate, timeout=20)
        print('\n'.join(log.splitlines()[-30:])[-6000:] or '(no matching lifecycle messages)', file=sys.stderr)
    except (OSError, subprocess.SubprocessError, UnicodeError) as exc:
        print(f'lifecycle log unavailable: {exc}', file=sys.stderr)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('model', choices=MODELS)
    model = parser.parse_args().model
    if (os.environ.get('GITHUB_ACTIONS') != 'true' or os.environ.get('RUNNER_OS') != 'macOS'
            or os.environ.get('RUNNER_ENVIRONMENT') != 'github-hosted'):
        raise SystemExit('Run only on the macOS QA runner, never a personal simulator.')
    archive = Path('dist/shifr-ios-simulator-universal-debug.zip').resolve(strict=True)
    devices = json.loads(sim('list', 'devices', 'available', '-j', timeout=30))
    udid, state = choose_device(devices, model)
    print(f'{model} ({RUNTIME}, {udid}): initial state {state}', flush=True)
    with tempfile.TemporaryDirectory(dir=os.environ['RUNNER_TEMP']) as temp:
        subprocess.run(['ditto','-x','-k',archive,temp],check=True,timeout=120)
        app = Path(temp)/'Runner.app'
        info = plistlib.loads((app/'Info.plist').read_bytes())
        if info['CFBundleIdentifier'] != BUNDLE_ID or info['CFBundleSupportedPlatforms'] != ['iPhoneSimulator']:
            raise ValueError('not the expected simulator application')
        # Stop only the other QA model if prebooted on this disposable runner.
        # Never shut down all devices or fall back to an unpinned runtime.
        for d in devices['devices'][RUNTIME]:
            if d['name'] in MODELS and d['name'] != model and d['state'] == 'Booted' and d.get('isAvailable'):
                peer, _ = choose_device(devices, d['name'])
                sim('shutdown', peer, timeout=60)
        try:
            sim('bootstatus',udid,'-b',timeout=480)
            sim('install',udid,app)
            # Get the installed container for this exact device and bundle, not a local build dir.
            installed = Path(sim('get_app_container', udid, BUNDLE_ID, 'app', timeout=30))
            if not (installed/info['CFBundleExecutable']).is_file():
                raise ValueError(f'{model}: installed app has no runner')
            # Boot/install succeeded in the failing run. Exercise the same GUI launch
            # service independently before submitting the one real app launch.
            launch_once(udid, SETTINGS, timeout=180)
            sim('terminate', udid, SETTINGS, timeout=30)
            pid = launch_once(udid, BUNDLE_ID, timeout=240)
            time.sleep(3)
            try:
                os.kill(pid, 0)
            except ProcessLookupError as exc:
                raise RuntimeError(f'{model}: {BUNDLE_ID} PID {pid} exited during startup') from exc
        except Exception as exc:
            print(f'{model} ({RUNTIME}): {exc}', file=sys.stderr, flush=True)
            report_launch_log(udid)
            try:
                sim('shutdown', udid, timeout=60)
            except (OSError, subprocess.SubprocessError) as cleanup:
                print(f'secondary shutdown failure: {cleanup}', file=sys.stderr)
            raise
        else:
            sim('shutdown', udid, timeout=60)
            print(f'{model} ({RUNTIME}): installed extracted app, launched {BUNDLE_ID}, PID {pid} remained live.')


if __name__ == '__main__':
    main()
