"""Local packaging fixtures only. A matching filename does not prove which run built it."""
import hashlib
import json
from pathlib import Path
import tempfile
import unittest
import zipfile

import verify_asset
import stage_release


class StageReleaseTests(unittest.TestCase):
    sha = 'a' * 40

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.repo = 'thrandishow/sec_messanger_frontend'
        self.branch = 'release-build/devices-example'
        self.target = 'windows-lite-x86'
        self.run_id = 31
        self.attempt = 2

    def evidence(self, lite=True):
        targets = [k for k in verify_asset.ASSETS if k.startswith('windows-lite-') == lite]
        jobnames = ['Windows '+t.rsplit('-', 1)[1] if lite else t for t in targets]
        if not lite:
            jobnames.append('Analyze and test the locked Flutter client')
        workflow = 'rust-windows.yml' if lite else 'native-devices.yml'
        run = dict(id=self.run_id, name='Synthetic run', repository={'full_name':self.repo}, head_repository={'full_name':self.repo}, path='.github/workflows/'+workflow, event='push', head_branch=self.branch, head_sha=self.sha, run_attempt=self.attempt, status='completed', conclusion='success')
        jobs = []
        for name in jobnames:
            if lite:
                checks = ['Locked Windows Lite tests','Build Windows Lite release executable',
                          'Test the Windows smoke fixture and assertions', 'Verify both TLS client sessions on Windows',
                          'Smoke test on Windows', 'Verify the tested GUI executable and record its inner digest', 'Upload verified Windows Lite package']
            elif name.startswith('Analyze and test'):
                checks = ['Test release packaging checks','Test release inventory and client versions',
                          'Analyze locked client','Run Flutter test suite']
            else:
                build = ('Build ARM64 APK; inspect alignment, identity, version and signing' if name.startswith('android-') else
                         'Build Apple bundle and check signing / target platform' if name == 'macos' or name.startswith('ios-') else
                         'Build full Windows client, bundle runtime and open the extracted app' if name.startswith('windows-') else
                         'Build and launch archived native Linux client on Xvfb')
                checks = [build, 'Verify the final archive, scan for private material and record SHA-256']
                if name == 'ios-simulator':
                    checks.extend(['Install and launch the extracted app on a virtual iPhone (not device QA)',
                                   'Install and launch the same archive on a virtual iPad (not device QA)'])
                checks.append('Upload only after all package and launch checks have passed')
            jobs.append(dict(id=100+len(jobs), name=name,run_id=self.run_id, head_sha=self.sha,run_attempt=self.attempt,
                             status='completed',conclusion='success',steps=[dict(name=s,conclusion='success') for s in checks]))
        arts=[dict(id=200+i, name=f'shifr-{t}-attempt-{self.attempt}',expired=False, size_in_bytes=13,
                   digest='sha256:'+'1'*64,workflow_run={'id':self.run_id,'head_sha':self.sha}) for i,t in enumerate(targets)]
        return (run, dict(total_count=len(jobs), jobs=jobs), dict(total_count=len(arts),artifacts=arts))

    def check_run(self, data, lane):
        return stage_release.select(*data, lane, self.sha, self.branch)

    def test_selects_all_ten_packages_only_from_their_actual_successful_jobs(self):
        native=self.check_run(self.evidence(False),'native')
        lite=self.check_run(self.evidence(),'lite')
        self.assertEqual(set(native)|set(lite), set(verify_asset.ASSETS))
        self.assertFalse(set(native)&set(lite))
        for field in ('run_attempt','head_sha','conclusion'):
            data=self.evidence(); data[1]['jobs'][0][field]='wrong'
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.check_run(data,'lite')
        data=self.evidence(False)
        job=next(j for j in data[1]['jobs'] if j['name']=='ios-simulator')
        next(s for s in job['steps'] if 'virtual iPhone' in s['name'])['conclusion']='skipped'
        with self.assertRaises(ValueError): self.check_run(data,'native')
        for field, value in [('event','pull_request'),('head_branch','main'),('path','.github/workflows/other.yml'),('head_repository',{'full_name':'another/repo'})]:
            data=self.evidence(); data[0][field]=value
            with self.subTest(field=field), self.assertRaises(ValueError): self.check_run(data,'lite')
        data=self.evidence(); data[2]['artifacts'][0]['name']='shifr-windows-lite-x86-attempt-1'
        with self.assertRaises(ValueError): self.check_run(data,'lite')

    def test_lite_needs_both_session_and_fixture_checks_on_each_architecture(self):
        for arch in ('x86', 'x64'):
            for name in ('Test the Windows smoke fixture and assertions', 'Verify both TLS client sessions on Windows'):
                for outcome in ('skipped', 'failure', None):
                    data = self.evidence()
                    job = next(j for j in data[1]['jobs'] if j['name'] == 'Windows '+arch)
                    step = next(s for s in job['steps'] if s['name'] == name)
                    if outcome is None:
                        job['steps'].remove(step)
                    else:
                        step['conclusion'] = outcome
                    with self.subTest(arch=arch, name=name, outcome=outcome), self.assertRaises(ValueError):
                        self.check_run(data, 'lite')

    def test_tls_gate_requires_the_named_employee_login_case(self):
        # cargo can exit 0 even when an opt-in test is absent or has been renamed.
        workflow = (Path(__file__).resolve().parents[2] / '.github/workflows/rust-windows.yml').read_text()
        section = workflow.split('          $integration = cargo test', 1)[1].split('\n      - name:', 1)[0]
        required = section.split('foreach ($case in @(', 1)[1].split('))', 1)[0]
        self.assertIn("'workspace_tls_tests::workspace_crud_over_verified_tls_employee_credentials'", required)
        self.assertIn('-cnotcontains "test $case ... ok"', section)
        self.assertIn('throw ', section)

    def test_cannot_stage_without_the_download_verifier_tests(self):
        for outcome in ('skipped', 'failure', None):
            data = self.evidence(False)
            job = next(j for j in data[1]['jobs'] if j['name'] == 'Analyze and test the locked Flutter client')
            step = next(s for s in job['steps'] if s['name'] == 'Test release inventory and client versions')
            if outcome is None:
                job['steps'].remove(step)
            else:
                step['conclusion'] = outcome
            with self.subTest(outcome=outcome), self.assertRaises(ValueError):
                self.check_run(data, 'native')

    def test_phone_only_does_not_prove_the_tablet_simulator_started(self):
        for outcome in ['skipped', 'failure', None]:
            data = self.evidence(False)
            job = next(j for j in data[1]['jobs'] if j['name'] == 'ios-simulator')
            step = next(s for s in job['steps'] if 'virtual iPad' in s['name'])
            if outcome is None:
                job['steps'].remove(step)
            else:
                step['conclusion'] = outcome
            with self.subTest(outcome=outcome), self.assertRaises(ValueError):
                self.check_run(data, 'native')

    def test_validates_outer_and_inner_bytes_source_and_attempt_before_handoff(self):
        data=b'local packaging test, not a released binary'; name=verify_asset.ASSETS[self.target]
        base=dict(name=name,target=self.target,source=self.sha,runId=self.run_id,runAttempt=self.attempt,size=len(data),sha256=hashlib.sha256(data).hexdigest())
        for i, patch in enumerate([{}, {'runAttempt':1},{'runId':30},{'sha256':'f'*64},{'size':2},{'source':'b'*40},{'name':verify_asset.ASSETS['windows-lite-x64']} ,{'target':'windows-lite-x64'}]):
            zip_path=self.root/f'{i}.zip'; dest=self.root/f'd{i}';dest.mkdir()
            with zipfile.ZipFile(zip_path,'w') as z:
                z.writestr(name,data);z.writestr('inventory.json',json.dumps([{**base,**patch}]))
            outer=dict(size_in_bytes=zip_path.stat().st_size,digest='sha256:'+hashlib.sha256(zip_path.read_bytes()).hexdigest())
            args=(zip_path,dest,self.target,self.sha,self.run_id,self.attempt)
            if patch:
                with self.subTest(patch=patch), self.assertRaises(ValueError): stage_release.unpack(*args,outer)
            else:
                with self.assertRaises(ValueError): stage_release.unpack(*args,{**outer,'digest':'sha256:'+'0'*64})
                self.assertEqual(stage_release.unpack(*args,outer),base);self.assertEqual((dest/name).read_bytes(),data)


if __name__ == '__main__':
    unittest.main()
