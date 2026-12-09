import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { mkdir, mkdtemp, rename, rm, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { checkInventoryMetadata } from '../scripts/release-inventory.mjs';

// Synthetic inventory only; verification does not download apps or use credentials.
const names = {
  'android-arm64-test-apk': 'shifr-android-arm64-test-debug.apk',
  'android-unsigned': 'shifr-android-arm64-release-unsigned.apk',
  'ios-device-unsigned': 'shifr-ios-device-arm64-unsigned.ipa',
  'ios-simulator': 'shifr-ios-simulator-universal-debug.zip',
  'windows-full-x64': 'shifr-windows-full-x64.zip',
  macos: 'shifr-macos-universal.zip',
  'linux-arm64': 'shifr-linux-arm64.tar.gz',
  'linux-x64': 'shifr-linux-x64.tar.gz',
  'windows-lite-x86': 'shifr-windows-lite-x86.exe',
  'windows-lite-x64': 'shifr-windows-lite-x64.exe',
  checksums: 'SHA256SUMS.txt',
};
const source = 'a'.repeat(40);
const bytesFor = r => Buffer.from(r.filter(x=>x.target!=='checksums')
  .map(x=>[x.name,x.sha256]).sort(([a],[b])=>a<b?-1:1)
  .map(([n,h])=>`${h}  ${n}\n`).join(''), 'ascii');
const digest = b => createHash('sha256').update(b).digest('hex');
const sample = () => {
  const r = Object.entries(names).map(([target,name],i) => ({
    target, name, size:1234, sha256:(i+1).toString(16).padStart(64,'0'), source,
  }));
  const manifest = bytesFor(r);
  Object.assign(r.at(-1), {size:manifest.length, sha256:digest(manifest)});
  return r;
};
const published = records => records.map(a => ({name:a.name, size:a.size, state:'uploaded', digest:'sha256:'+a.sha256}));
const verify = (r,a=published(r),manifest=bytesFor(r)) => checkInventoryMetadata(r,a,source,manifest);

test('requires complete device coverage and matching published asset metadata',()=>{
  const good = sample();
  assert.deepEqual(verify(good), Object.values(names).sort());
  for (const target of Object.keys(names)) {
    assert.throws(() => verify(good.filter(a=>a.target!==target)), new RegExp(target));
  }
  assert.throws(()=>verify(good,published(good).slice(1)), /shifr-android/);
  const wrong=published(good); wrong[1].digest=wrong[0].digest;
  assert.throws(()=>verify(good,wrong),/digest/i);
});
test('checks the downloaded checksum file contents, not just its published filename and remote digest',()=>{
  const r=sample(), good=bytesFor(r), lines=good.toString('ascii').trimEnd().split('\n');
  for (const bad of [Buffer.from('No checksums\n'), Buffer.from(lines.slice(1).join('\n')+'\n'),
    Buffer.from([...lines.slice(1),lines[1]].join('\n')+'\n'),
    Buffer.from(good.toString('ascii').replace(lines[0].slice(0,64),'f'.repeat(64))),
    Buffer.from(good.toString('ascii')+'a'.repeat(64)+'  SHA256SUMS.txt\n')]) {
    const consistentButWrong=r.map(x=>x.target==='checksums'?{...x,size:bad.length,sha256:digest(bad)}:x);
    assert.throws(()=>verify(consistentButWrong,published(consistentButWrong),bad),/checksum|manifest/i);
  }
  assert.throws(()=>checkInventoryMetadata(r,published(r),source),/checksum|manifest/i);
  const off=r.map(x=>x.target==='checksums'?{...x,sha256:'f'.repeat(64)}:x);
  assert.throws(()=>verify(off,published(off),good),/checksum|manifest/i);
  assert.deepEqual(verify(r,published(r),good),Object.values(names).sort());
});
test('rejects reused targets, foreign commits, duplicate names and arbitrary extras',()=>{
  const r=sample(); assert.throws(()=>verify([...r,r[0]]));
  assert.throws(()=>verify(r.map(a=>({...a,source:'b'.repeat(40)}))));
  assert.throws(()=>verify(r.map((a,i)=>i===1?{...a,name:r[0].name}:a)));
  assert.throws(()=>verify(r,[...published(r),{name:'accidental-file'}]));
});
test('requires the exact name per build: no renamed, cross-platform or cross-architecture packages',()=>{
  const edit=(target,name)=>sample().map(a=>a.target===target?{...a,name}:a);
  assert.throws(()=>verify(edit('ios-device-unsigned','shifr-ios.ipa')));
  assert.throws(()=>verify(edit('ios-simulator','shifr-ios-device.ipa')));
  assert.throws(()=>verify(edit('android-arm64-test-apk','shifr-android-arm64.exe')));
  assert.throws(()=>verify(edit('android-arm64-test-apk','shifr-android.apk')));
  for (const [left,right] of [['windows-full-x64','macos'], ['linux-arm64','linux-x64']]) {
    const swapped=sample().map(a=>({...a,name:a.target===left?names[right]:a.target===right?names[left]:a.name}));
    assert.throws(()=>verify(swapped));
  }
});
test('cannot promote the same binary for different targets even with two distinct names',()=>{
  const r=sample(); r[1].sha256=r[0].sha256;
  assert.throws(()=>verify(r),/digest|bytes/i);
});

// Invoke the maintainer's actual command with independently generated, tiny binary files.
async function readbackFixture(t) {
  const root = await mkdtemp(join(tmpdir(), 'shifr-release-readback-'));
  t.after(() => rm(root, {recursive:true, force:true}));
  const dir = join(root, 'downloads');
  await mkdir(dir);
  const files = new Map(), rows = [];
  for (const [target, name] of Object.entries(names)) {
    if (target === 'checksums') continue;
    const bytes = Buffer.concat([Buffer.from([0, 0xff]), Buffer.from(target),
      target === 'macos' ? Buffer.alloc(512 * 1024, 0x5a) : Buffer.alloc(0)]);
    files.set(name, bytes);
    rows.push({target, name, source, size:bytes.length, sha256:digest(bytes)});
  }
  const sums = bytesFor(rows), manifest = join(dir, names.checksums);
  rows.push({target:'checksums', name:names.checksums, source, size:sums.length, sha256:digest(sums)});
  const inventory = join(root,'inventory.json'), remote = join(root,'release-assets.json');
  await Promise.all([writeFile(inventory,JSON.stringify(rows)), writeFile(remote,JSON.stringify(published(rows))), writeFile(manifest,sums)]);
  const script = fileURLToPath(new URL('../scripts/release-inventory.mjs',import.meta.url));
  const run = (checksumPath=manifest) => {
    const result = spawnSync(process.execPath,[script,inventory,remote,source,checksumPath],{encoding:'utf8',timeout:15000});
    assert.ifError(result.error);
    assert.equal(result.signal,null);
    return result;
  };
  return {root, dir, files, run, manifest};
}

test('release CLI cannot verify a checksum manifest with no downloaded packages',async t=>{
  const {run} = await readbackFixture(t);
  const result = run();
  assert.notEqual(result.status,0,result.stdout);
  assert.doesNotMatch(result.stdout,/verified/i);
});

test('release CLI hashes all ten downloaded packages independently of remote metadata',async t=>{
  const {dir, files, run} = await readbackFixture(t);
  for (const [name,bytes] of files) await writeFile(join(dir,name),bytes);
  const good = run();
  assert.equal(good.status,0,good.stderr);
  for (const name of [...files.keys(),names.checksums]) assert.ok(good.stdout.includes(name),name);
  for (const [name,bytes] of files) {
    await t.test(name, async()=>{
      const path=join(dir,name), changed=Buffer.from(bytes);
      changed[changed.length - 1] ^= 0xff; // Same length; for the macOS fixture this is beyond the first I/O chunk.
      try {
        await rename(path,path+'.withheld');
        const missing=run();
        assert.notEqual(missing.status,0,`missing ${name}: ${missing.stdout}`);
        assert.ok(missing.stderr.includes(name),missing.stderr);
        await rename(path+'.withheld',path);
        for (const wrong of [changed, bytes.subarray(1)]) {
          await writeFile(path,wrong);
          const result=run();
          assert.notEqual(result.status,0,`${name} accepted changed bytes: ${result.stdout}`);
          assert.ok(result.stderr.includes(name),result.stderr);
          assert.doesNotMatch(result.stdout,/verified/i);
        }
      } finally { await writeFile(path,bytes); }
    });
  }
});

test('release CLI requires the named downloaded checksum file',async t=>{
  const {root,dir,files,run,manifest} = await readbackFixture(t);
  for (const [name,bytes] of files) await writeFile(join(dir,name),bytes);
  const other = join(root,'some-other-manifest');
  await rename(manifest,other);
  const result=run(other);
  assert.notEqual(result.status,0,result.stdout);
  assert.match(result.stderr,/SHA256SUMS\.txt/);
});

test('release CLI refuses symlinks to originals in place of downloads',{skip:process.platform==='win32'},async t=>{
  const {root,dir,files,run,manifest} = await readbackFixture(t);
  for (const [name,bytes] of files) await writeFile(join(dir,name),bytes);
  for (const path of [join(dir,names['ios-device-unsigned']),manifest]) {
    const staged=join(root,'locally staged original');
    await rename(path,staged);
    await symlink(staged,path);
    try { assert.notEqual(run().status,0,'accepted a borrowed original instead of a download: '+path); }
    finally { await rm(path); await rename(staged,path); }
  }
});
