import test from 'node:test';
import assert from 'node:assert/strict';
import { setImmediate } from 'node:timers/promises';
import { chatReducer, initialState, type Message } from '../lib/chat-state.ts';
import { ChatHistory, type HistoryPage } from '../lib/chat-history.ts';

const target = '#general';
const msg = (id: number): Message => ({id, from:'bob', text:`m${id}`, time:'now'});
const page = (ids: number[], nextBefore: number | null): HistoryPage => ({messages:ids.map(msg), nextBefore});
function fixture() {
  const requests: {target:string; before?:number; signal:AbortSignal; reply:ReturnType<typeof Promise.withResolvers<HistoryPage>>}[] = [];
  const errors: unknown[] = [];
  let state = initialState();
  const history = new ChatHistory((target, before, signal) => {
    const reply = Promise.withResolvers<HistoryPage>(); requests.push({target, before, signal, reply}); return reply.promise;
  }, (target, messages) => { state = chatReducer(state, {type:'history', target, messages}); }, () => {}, e => errors.push(e));
  return {history, requests, errors, ids:() => state.conversations[target]!.messages.map(m => m.id)};
}

test('a join during initial history fetch triggers a post-confirmation snapshot and bridges even a multiple-page gap', async () => {
  const {history, requests, ids} = fixture();
  const initial = history.refresh(target); await setImmediate();
  void history.refresh(target); void history.refresh(target); // self-JOIN while the original HTTP snapshot is outstanding.
  assert.equal(requests.length, 1);
  requests[0]!.reply.resolve(page([20, 21], 20)); await setImmediate();
  assert.equal(requests.length, 2);
  assert.equal(requests[1]!.before, undefined);
  const older = history.older(target); await setImmediate();
  assert.equal(requests[2]!.before, 20);
  requests[2]!.reply.resolve(page([18, 19], 18)); await older;
  requests[1]!.reply.resolve(page([24, 25], 24)); await setImmediate();
  assert.equal(requests[3]!.before, 24);
  requests[3]!.reply.resolve(page([22, 23], 22)); await setImmediate();
  assert.equal(requests[4]!.before, 22);
  requests[4]!.reply.resolve(page([20, 21], 20)); await initial;
  assert.deepEqual(ids(), [18,19,20,21,22,23,24,25]);
  assert.equal(history.cursor(target), 18, 'head reconciliation cannot rewind the user’s older-page position');
  assert.equal(history.busy(target), false);
});

test('a transient post-join history error retries from the previous anchor; a revoked target cancels its scheduled retry', async t => {
  t.mock.timers.enable({apis:['setTimeout']});
  const {history, requests, ids} = fixture();
  const initial = history.refresh(target); await setImmediate();
  requests[0]!.reply.resolve(page([10], null)); await initial;
  const head = history.refresh(target); await setImmediate();
  requests[1]!.reply.reject(new Error('offline')); await head;
  t.mock.timers.tick(100); await setImmediate(); assert.equal(requests.length, 2);
  t.mock.timers.tick(30_000); await setImmediate(); assert.equal(requests.length, 3);
  requests[2]!.reply.resolve(page([10,11], null)); await setImmediate();
  assert.deepEqual(ids(), [10,11]); assert.equal(history.cursor(target), null);
  const revoked = history.refresh(target); await setImmediate(); requests[3]!.reply.reject(new Error('offline')); await revoked;
  history.forget(target); t.mock.timers.tick(60_000); await setImmediate();
  assert.equal(requests.length, 4);
});

test('revoking then regranting a room aborts both history requests and rejects stale data even if transport ignores abort', async () => {
  const {history, requests, ids, errors} = fixture();
  const initial = history.refresh(target); await setImmediate();
  requests[0]!.reply.resolve(page([20,21], 20)); await initial;
  const lateHead = history.refresh(target), latePage = history.older(target); await setImmediate();
  history.forget(target);
  assert.ok(requests[1]!.signal.aborted && requests[2]!.signal.aborted);
  assert.equal(history.cursor(target), undefined);
  const regranted = history.refresh(target); await setImmediate();
  requests[3]!.reply.resolve(page([30], null)); await regranted;
  requests[1]!.reply.reject(new Error('old rejected fetch')); requests[2]!.reply.resolve(page([1], 1));
  await Promise.all([lateHead, latePage]);
  assert.deepEqual(ids(), [20,21,30]); assert.deepEqual(errors, []);
  assert.equal(history.cursor(target), null);
});
