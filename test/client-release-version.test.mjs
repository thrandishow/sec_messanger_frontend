import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const source = path => readFileSync(new URL('../'+path,import.meta.url),'utf8');

test('native, Windows Lite and the root frontend agree on the application release version',()=>{
  const spec = /^version:\s*(\d+\.\d+\.\d+)\+([1-9]\d*)\s*$/m.exec(source('native/pubspec.yaml'));
  assert.ok(spec,'explicit Flutter version and build number required');
  const [,version] = spec;
  const lite = source('windows-lite/Cargo.toml').split('[package]')[1].split('\n[')[0];
  assert.equal(/^version\s*=\s*"([^"]+)"/m.exec(lite)?.[1], version, 'Lite manifest version');
  const crate=source('windows-lite/Cargo.lock').split('[[package]]').find(p=>/^name = "shifr-windows"$/m.test(p));
  assert.equal(/^version = "([^"]+)"$/m.exec(crate??'')?.[1],version,'Lite lockfile version');
  const root=JSON.parse(source('package.json')),lock=JSON.parse(source('package-lock.json'));
  assert.equal(root.version,version,'root client version');
  assert.equal(lock.version,version,'web lockfile version');
  assert.equal(lock.packages[''].version,version,'web root package in lockfile');
});
