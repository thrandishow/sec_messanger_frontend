// A release is not complete just because GitHub accepted a tag or some files.
// Match the trusted staging inventory, GitHub asset metadata, and the downloaded files.
// This command only reads local evidence. It does not download, publish or sign anything.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { constants } from 'node:fs';
import { lstat, open, readFile } from 'node:fs/promises';
import { basename, dirname, join } from 'node:path';
import { pathToFileURL } from 'node:url';

const required = {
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

export function checkInventoryMetadata(inventory, remote, sha, checksumBytes) {
  assert.match(sha, /^[a-f0-9]{40}$/);
  assert.ok(Array.isArray(inventory) && Array.isArray(remote), 'expected two asset lists');
  const targets = new Set(), names = new Set(), digests = new Set();
  const byName = new Map(remote.map(r=>[r.name,r]));
  assert.equal(byName.size, remote.length, 'duplicate GitHub asset names');
  for (const {target, name, size, source, sha256} of inventory) {
    assert.ok(Object.hasOwn(required,target), `unexpected target ${target}`);
    assert.ok(!targets.has(target) && !names.has(name), `duplicate ${target} or ${name}`);
    targets.add(target); names.add(name);
    assert.equal(name, required[target], `invalid filename for ${target}`);
    assert.equal(source,sha,`wrong build commit: ${name}`);
    assert.ok(Number.isSafeInteger(size) && size>0,`invalid size: ${name}`);
    assert.match(sha256,/^[a-f0-9]{64}$/);
    assert.ok(!digests.has(sha256), `reused bytes/digest: ${name}`);
    digests.add(sha256);
    const asset=byName.get(name);
    assert.ok(asset,`missing published asset: ${name}`);
    assert.equal(asset.state,'uploaded',`not uploaded: ${name}`);
    assert.equal(asset.size,size,`size differs: ${name}`);
    assert.equal(asset.digest,`sha256:${sha256}`,`digest differs: ${name}`);
  }
  for (const target of Object.keys(required)) assert.ok(targets.has(target),`missing target: ${target}`);
  assert.equal(remote.length, inventory.length,'unexpected published assets');
  // The downloaded manifest is not evidence merely because it has the right name.
  // Render the standard two-space format from the verified package records; never list itself.
  assert.ok(checksumBytes instanceof Uint8Array, 'downloaded checksum manifest bytes required');
  const checksum=inventory.find(record=>record.target==='checksums');
  const expected=inventory.filter(record=>record.target!=='checksums')
    .map(record=>[record.name, record.sha256]).sort(([a],[b])=>a<b?-1:a>b?1:0)
    .map(([name,hash])=>`${hash}  ${name}\n`).join('');
  const bytes=Buffer.from(checksumBytes);
  assert.ok(bytes.equals(Buffer.from(expected,'ascii')), 'checksum manifest must list each exact package and digest once in filename order');
  assert.equal(bytes.length,checksum.size,'checksum manifest size differs');
  assert.equal(createHash('sha256').update(bytes).digest('hex'),checksum.sha256,'checksum manifest digest differs');
  return [...names].sort();
}

async function openDownload(path) {
  assert.ok((await lstat(path)).isFile(), `download is not a regular file: ${path}`);
  const file = await open(path, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0) | (constants.O_NONBLOCK ?? 0));
  try {
    const stat = await file.stat();
    assert.ok(stat.isFile(), `download is not a regular file: ${path}`);
    return {file, size:stat.size};
  } catch (error) { await file.close(); throw error; }
}

async function verifyDownloads(inventory, remote, sha, manifestPath) {
  assert.equal(basename(manifestPath), required.checksums, `expected downloaded ${required.checksums}`);
  const manifest = await openDownload(manifestPath);
  let names;
  try {
    // The exact ten-line ASCII manifest cannot be larger than this.
    const manifestSize = Object.values(required).filter(n=>n!==required.checksums)
      .reduce((n, name)=>n + 64 + 2 + name.length + 1, 0);
    assert.equal(manifest.size, manifestSize, `downloaded size differs: ${required.checksums}`);
    names = checkInventoryMetadata(inventory, remote, sha, await manifest.file.readFile());
  } finally { await manifest.file.close(); }
  // Only names already checked against the closed target list reach the filesystem.
  for (const {target, name, size, sha256} of inventory) {
    if (target === 'checksums') continue;
    const download = await openDownload(join(dirname(manifestPath), name));
    try {
      assert.equal(download.size, size, `downloaded size differs: ${name}`);
      const hash = createHash('sha256');
      let bytes = 0;
      for await (const chunk of download.file.createReadStream({autoClose:false})) {
        bytes += chunk.length;
        assert.ok(bytes <= size, `download grew during verification: ${name}`);
        hash.update(chunk);
      }
      assert.equal(bytes, size, `downloaded byte count differs: ${name}`);
      assert.equal(hash.digest('hex'), sha256, `downloaded SHA-256 differs: ${name}`);
    } finally { await download.file.close(); }
  }
  return names;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [inventory, remote, sha, checksums] = process.argv.slice(2);
  if (!inventory || !remote || !sha || !checksums || process.argv.length!==6) throw Error('Usage: node scripts/release-inventory.mjs inventory.json release-assets.json commit-sha downloaded/SHA256SUMS.txt');
  const read = async p => JSON.parse(await readFile(p,'utf8'));
  const names = await verifyDownloads(await read(inventory),await read(remote),sha,checksums);
  console.log(`Verified downloaded bytes of ${names.length} assets for ${sha}:\n${names.join('\n')}`);
}
