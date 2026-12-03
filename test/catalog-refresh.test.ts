import test from 'node:test';
import assert from 'node:assert/strict';
import { setImmediate } from 'node:timers/promises';
import * as directory from '../lib/room-directory.ts';
import type { Channel } from '../lib/protocol.ts';

const catalog = (...rooms: string[]) => ({channels:rooms.map((channel): Channel => ({channel, name:channel, kind:'chat', department:null, canWrite:true})), departments:[], conversations:[], users:[]});

test('an absent created room rejects after bounded attempts; the next invalidation can recover', async t => {
  t.mock.timers.enable({apis:['setTimeout']});
  let calls = 0;
  const service = new directory.DirectoryRefresh(async () => { calls++; return catalog('#old'); }, () => {}, () => {});
  t.after(() => service.dispose());
  const rejected = assert.rejects(service.refresh('#missing'));
  for (let i=0; i<10; i++) { await setImmediate(); t.mock.timers.tick(60_000); }
  await rejected;
  const finished = calls;
  assert.ok(calls > 1 && calls <= 6);
  t.mock.timers.tick(60_000); assert.equal(calls, finished);
  service.invalidate(); t.mock.timers.tick(1000); await setImmediate();
  assert.equal(calls, finished + 1);
});

test('disposing aborts a catalog request, rejects waiters and never applies its late snapshot', async () => {
  const response = Promise.withResolvers<ReturnType<typeof catalog>>();
  let signal: AbortSignal | undefined, applied = 0;
  const service = new directory.DirectoryRefresh(s => { signal = s; return response.promise; }, () => { applied++; }, () => {});
  const rejected = assert.rejects(service.refresh(), {name:'AbortError'});
  service.dispose(); assert.ok(signal?.aborted); await rejected;
  response.resolve(catalog('#late')); await setImmediate();
  assert.equal(applied, 0);
});

test('one catalog fetch at a time: an overlapping change and a failed follow-up cannot discard a successful snapshot or open a missing room', async t => {
  t.mock.timers.enable({apis:['setTimeout']});
  const requests: ReturnType<typeof Promise.withResolvers<ReturnType<typeof catalog>>>[] = [];
  const applied: string[][] = [];
  const service = new directory.DirectoryRefresh(() => {
    const request = Promise.withResolvers<ReturnType<typeof catalog>>(); requests.push(request); return request.promise;
  }, d => applied.push(d.channels.map(c => c.channel)), () => {});
  t.after(() => service.dispose());
  let opened = false;
  const created = service.refresh('#new').then(() => { assert.ok(applied.at(-1)?.includes('#new')); opened = true; });
  service.invalidate(); service.invalidate(); service.invalidate();
  const manual = service.refresh();
  assert.equal(requests.length, 1);
  requests[0]!.resolve(catalog('#old')); await setImmediate();
  assert.deepEqual(applied, [['#old']]);
  assert.equal(opened, false);
  t.mock.timers.tick(1000);
  assert.equal(requests.length, 2);
  requests[1]!.reject(new Error('transient')); await setImmediate();
  assert.equal(requests.length, 2); assert.equal(opened, false);
  t.mock.timers.tick(30_000);
  assert.equal(requests.length, 3);
  requests[2]!.resolve(catalog('#old', '#new')); await Promise.all([created, manual]);
  assert.deepEqual(applied, [['#old'], ['#old', '#new']]);
  t.mock.timers.tick(30_000); assert.equal(requests.length, 3);
});
