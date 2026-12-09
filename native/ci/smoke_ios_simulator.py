"""Hosted CI only: install the archived Runner.app on one explicitly named simulator."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile
import time


RUNTIME = 'com.apple.CoreSimulator.SimRuntime.iOS-26-5'
BUNDLE_ID = 'ru.shifrsvyaz.shifrClient'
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
    return subprocess.check_output(['xcrun','simctl',*map(str,args)], text=True, timeout=timeout).strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('model', choices=MODELS)
    model = parser.parse_args().model
    if os.environ.get('GITHUB_ACTIONS') != 'true' or os.environ.get('RUNNER_OS') != 'macOS':
        raise SystemExit('Run only on the macOS QA runner, never a personal simulator.')
    archive = Path('dist/shifr-ios-simulator-universal-debug.zip').resolve(strict=True)
    udid,state = choose_device(json.loads(sim('list','devices','available','-j')), model)
    with tempfile.TemporaryDirectory(dir=os.environ['RUNNER_TEMP']) as temp:
        subprocess.run(['ditto','-x','-k',archive,temp],check=True,timeout=120)
        app = Path(temp)/'Runner.app'
        info = plistlib.loads((app/'Info.plist').read_bytes())
        if info['CFBundleIdentifier'] != BUNDLE_ID or info['CFBundleSupportedPlatforms'] != ['iPhoneSimulator']:
            raise ValueError('not the expected simulator application')
        launched = False
        try:
            sim('bootstatus',udid,'-b',timeout=480)
            sim('install',udid,app)
            # Get the installed container for this exact device and bundle, not a local build dir.
            installed = Path(sim('get_app_container',udid,BUNDLE_ID,'app'))
            if not (installed/info['CFBundleExecutable']).is_file():
                raise ValueError(f'{model}: installed app has no runner')
            output = sim('launch',udid,BUNDLE_ID)
            match = re.fullmatch(re.escape(BUNDLE_ID)+r':\s*([1-9][0-9]*)',output)
            if not match:
                raise ValueError(f'{model}: simctl did not report an application PID')
            launched = True
            pid = int(match[1]); time.sleep(3); os.kill(pid,0)
            print(f'{model} ({RUNTIME}): installed extracted app, launched {BUNDLE_ID}, PID {pid} remained live.')
        finally:
            if state == 'Shutdown':
                sim('shutdown',udid)
            elif launched:
                sim('terminate',udid,BUNDLE_ID)


if __name__ == '__main__':
    main()
