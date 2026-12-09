"""Stage original verified downloads from a native + a Lite Actions run. Never publishes.

Each input directory contains the GitHub REST run.json, jobs.json (the specific
attempt), artifacts.json (all pages) and the original Action ZIPs as <id>.zip.
The output directory must not exist. See README.md for endpoint details.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import stat
import subprocess
import tempfile
import zipfile

from verify_asset import ASSETS, need, verify, version

REPO = 'thrandishow/sec_messanger_frontend'
TEST = 'Analyze and test the locked Flutter client'
LITE_CHECKS = ('Locked Windows Lite tests', 'Build Windows Lite release executable',
               'Test the Windows smoke fixture and assertions', 'Verify both TLS client sessions on Windows',
               'Smoke test on Windows', 'Verify the tested GUI executable and record its inner digest',
               'Upload verified Windows Lite package')
TEST_CHECKS = ('Test release packaging checks', 'Test release inventory and client versions',
               'Analyze locked client', 'Run Flutter test suite')
SIM_CHECKS = ('Install and launch the extracted app on a virtual iPhone (not device QA)',
              'Install and launch the same archive on a virtual iPad (not device QA)')
BUILD = {'android': 'Build ARM64 APK; inspect alignment, identity, version and signing',
         'apple': 'Build Apple bundle and check signing / target platform',
         'windows': 'Build full Windows client, bundle runtime and open the extracted app',
         'linux': 'Build and launch archived native Linux client on Xvfb'}


def checks(name, lite):
    if lite:
        return LITE_CHECKS
    if name == TEST:
        return TEST_CHECKS
    platform = 'apple' if name == 'macos' or name.startswith('ios-') else name.split('-')[0]
    return (BUILD[platform], 'Verify the final archive, scan for private material and record SHA-256',
            *(SIM_CHECKS if name == 'ios-simulator' else ()), 'Upload only after all package and launch checks have passed')


def select(run, job_data, art_data, lane, sha, branch):
    need(lane in ('native','lite') and re.fullmatch(r'[0-9a-f]{40}',sha), 'invalid release identity')
    need(re.fullmatch(r'release-build/devices-[A-Za-z0-9._-]+',branch), 'unexpected QA branch')
    lite = lane == 'lite'
    flow = 'rust-windows.yml' if lite else 'native-devices.yml'
    need(run['repository']['full_name'] == run['head_repository']['full_name'] == REPO and
         run['path'] == '.github/workflows/'+flow and run['event'] == 'push' and
         run['head_branch'] == branch and run['head_sha'] == sha and
         (run['status'],run['conclusion']) == ('completed','success'), 'not the successful matching QA push')
    rid, attempt = run['id'], run['run_attempt']
    need(all(type(n) is int and n > 0 for n in (rid,attempt)), 'invalid run/attempt identity')
    targets = [k for k in ASSETS if k.startswith('windows-lite-') == lite]
    expected_jobs = {'Windows '+k.rsplit('-',1)[1] if lite else k for k in targets}
    if not lite:
        expected_jobs.add(TEST)
    jobs = job_data['jobs']; actual = {j['name'] for j in jobs}
    need(len(jobs) == job_data['total_count'] == len(actual) and actual == expected_jobs, 'missing, repeated or unexpected build jobs')
    for j in jobs:
        need((j['status'],j['conclusion'],j['run_id'],j['run_attempt'],j['head_sha']) ==
             ('completed','success',rid,attempt,sha), f"wrong or incomplete job: {j['name']}")
        for required in checks(j['name'],lite):
            need([s['conclusion'] for s in j['steps'] if s['name'] == required] == ['success'],
                 f"required step did not pass: {j['name']}: {required}")
    arts = art_data['artifacts']; selected = {}
    need(len(arts) == art_data['total_count'] and len({a['id'] for a in arts}) == len(arts), 'incomplete or duplicate artifact list')
    for art in arts:
        match = re.fullmatch(r'shifr-([a-z0-9-]+)-attempt-([1-9][0-9]*)',art['name'])
        if match is None or match[1] not in targets or int(match[2]) > attempt:
            raise ValueError('unexpected artifact identity')
        if int(match[2]) != attempt:
            continue   # never substitute a package from an older attempt
        target = match[1]
        need(target not in selected and not art['expired'] and type(art['id']) is int and art['id'] > 0 and
             (art['workflow_run']['id'],art['workflow_run']['head_sha']) == (rid,sha) and
             re.fullmatch(r'sha256:[a-f0-9]{64}',art['digest']) and art['size_in_bytes'] > 0,
             'unusable or duplicate artifact: '+target)
        selected[target] = art
    need(set(selected) == set(targets), 'not all packages belong to this successful attempt; rerun all jobs')
    return selected


def hash_stream(stream, dest=None):
    h = hashlib.sha256(); size = 0
    for part in iter(lambda: stream.read(1024*1024),b''):
        h.update(part); size += len(part)
        if dest is not None:
            dest.write(part)
    return size,h.hexdigest()


def unpack(path, directory, target, sha, rid, attempt, outer):
    with path.open('rb') as raw:
        size,digest = hash_stream(raw)
        need(size == outer['size_in_bytes'] and 'sha256:'+digest == outer['digest'], 'Actions ZIP hash or length differs')
        raw.seek(0)
        with zipfile.ZipFile(raw) as z:
            name = ASSETS[target]
            need(sorted(z.namelist()) == sorted([name,'inventory.json']), 'expected one package and inventory.json')
            for i in z.infolist():
                filetype = stat.S_IFMT(i.external_attr >> 16)
                need(not i.is_dir() and filetype in (0,stat.S_IFREG), 'not a regular archive member')
            need(z.getinfo('inventory.json').file_size < 16384, 'oversized package inventory')
            entries = json.loads(z.read('inventory.json'))
            need(isinstance(entries,list) and len(entries)==1 and isinstance(entries[0],dict), 'invalid inner inventory')
            row = entries[0]
            need((row.get('target'),row.get('name'),row.get('source'),row.get('runId'),row.get('runAttempt')) ==
                 (target,name,sha,rid,attempt), 'inner package identity differs')
            need(type(row.get('size')) is int and 0 < row['size'] == z.getinfo(name).file_size <= 1024**3, 'inner byte length differs')
            with tempfile.TemporaryFile(dir=directory) as tmp, z.open(name) as member:
                actual_size,actual_hash = hash_stream(member,tmp)
                need((row['size'],row.get('sha256')) == (actual_size,actual_hash), 'inner bytes differ from inventory')
                tmp.seek(0)
                with (directory/name).open('xb') as out:
                    shutil.copyfileobj(tmp,out)
            return row


def stage(native, lite, output, sha, branch):
    repo = Path(__file__).resolve().parents[2]
    head = subprocess.check_output(['git','-C',str(repo),'rev-parse','--verify','HEAD'],text=True).strip()
    need(head == sha, 'run from a checkout of the exact release commit')
    need(not output.exists() and output.parent.is_dir(), 'supply a new output directory under an existing parent')
    ver = version(repo/'native/pubspec.yaml')
    records = []; runs = set()
    with tempfile.TemporaryDirectory(dir=output.parent) as temp:
        work = Path(temp); packages = work/'packages'; packages.mkdir()
        for lane,folder in [('native',native),('lite',lite)]:
            run,jobs,artifacts = (json.loads((folder/(k+'.json')).read_bytes()) for k in ('run','jobs','artifacts'))
            selected = select(run,jobs,artifacts,lane,sha,branch)
            need(run['id'] not in runs, 'reused a workflow run'); runs.add(run['id'])
            for target,a in selected.items():
                row = unpack(folder/(str(a['id'])+'.zip'),packages,target,sha,run['id'],run['run_attempt'],a)
                verify(target,packages/row['name'],ver)
                records.append(row)
        need(len(records)==len(ASSETS) and len({r['sha256'] for r in records})==len(records),'duplicate package content')
        records.sort(key=lambda r:r['name'])
        manifest = ''.join(f"{r['sha256']}  {r['name']}\n" for r in records).encode('ascii')
        name='SHA256SUMS.txt'; (packages/name).write_bytes(manifest)
        records.append(dict(target='checksums',name=name,source=sha,size=len(manifest),sha256=hashlib.sha256(manifest).hexdigest()))
        # The inventory is private QA evidence, not an extra user download. No partial data is published.
        output.mkdir()
        packages.rename(output/'packages')
        with (output/'inventory.json').open('x',encoding='utf-8') as f:
            json.dump(records,f,indent=2); f.write('\n')
    return records


if __name__ == '__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    for key in ('native','lite','output'):
        parser.add_argument(key,type=Path)
    parser.add_argument('sha'); parser.add_argument('branch')
    args=parser.parse_args()
    rows=stage(args.native,args.lite,args.output,args.sha,args.branch)
    print(f'{len(rows)-1} packages and SHA256SUMS.txt staged locally; no upload or release performed.')
