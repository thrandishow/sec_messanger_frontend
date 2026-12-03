import test from 'node:test';
import assert from 'node:assert/strict';
// Import dynamically so a missing implementation is an explicit feature failure.
const engagement = () => import('../lib/engagement-tracking.ts');

test('engagement: receipts require uninterrupted foreground exposure, then batch and acknowledge stable IDs', async () => {
  const { VisibleReceipts } = await engagement();
  const tracker = new VisibleReceipts(500);
  tracker.observe([41, 42, -1, 0, Number.MAX_SAFE_INTEGER + 1], 0);
  assert.deepEqual(tracker.due(499), []);
  tracker.observe([], 499); // blur, modal, unmount or a scroll past the message
  tracker.observe([42, 43], 600);
  tracker.observe([42, 43, 44], 900);
  assert.deepEqual(tracker.due(1099), []);
  assert.deepEqual(tracker.due(1100), [42, 43]);
  tracker.acknowledge([42, 43]);
  assert.deepEqual(tracker.due(1600), [44]);
  tracker.observe([], 1700);
  tracker.observe([41, 42], 2000);
  assert.deepEqual(tracker.due(2500), [41], 'an already acknowledged message is not resent');
});

test('engagement: clamp exposure to both the chat scroller and the window; tiny slivers do not count', async () => {
  const { exposedPoint } = await engagement();
  const root = { left: 100, top: 100, right: 600, bottom: 900 };
  const bubble = (top: number, bottom: number) => ({ left: 120, top, right: 260, bottom });
  assert.deepEqual(exposedPoint(bubble(160, 240), root, 900, 600), [190, 200]);
  assert.equal(exposedPoint(bubble(40, 101), root, 900, 600), null, 'one pixel in the scroller');
  assert.equal(exposedPoint(bubble(580, 700), root, 900, 600), null, 'clipped by the viewport');
  assert.equal(exposedPoint(bubble(500, 530), root, 90, 600), null, 'chat hidden horizontally');
  assert.deepEqual(exposedPoint(bubble(-700, 1000), root, 900, 600), [190, 350], 'a tall message can still be read');
});

test('engagement: viewport batches, targeted WS invalidation, reconnect, and cancelled old-chat responses', async t => {
  const { EngagementFeed } = await import('../lib/engagement-feed.ts');
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'] });
  const settle = async (ms: number) => { t.mock.timers.tick(ms); await new Promise<void>(r => setImmediate(r)); };
  const calls: { path: string; ids: number[]; signal?: AbortSignal }[] = [];
  const row = (id: number) => ({ id, readCount: 0, readByMe: false, reactions: [] });
  let release: (() => void) | undefined, slow = false, changes = 0;
  const feed = new EngagementFeed(async <T>(path: string, body?: unknown, signal?: AbortSignal) => {
    const ids = (body as { ids: number[] }).ids;
    calls.push({ path, ids, signal });
    if (slow) await new Promise<void>(r => { release = r; });
    return (path.endsWith('/activity') ? { messages: ids.map(row) } : undefined) as T;
  }, () => { changes++; }, { now: Date.now });
  feed.view([3, 4, -1], [3, 4]);
  await settle(100);
  assert.deepEqual(calls.map(c => c.ids), [[3, 4]]);
  feed.view([3, 4], []); // a covering dialog opened before either receipt was due
  await settle(800);
  assert.equal(calls.filter(c => c.path.endsWith('/read')).length, 0);
  feed.view([3, 4], [3, 4]);
  await settle(700);
  assert.deepEqual(calls.filter(c => c.path.endsWith('/read')).map(c => c.ids), [[3, 4]]);
  await settle(1600);
  calls.length = 0;
  feed.invalidate([4, 99]); feed.invalidate([4]);
  await settle(1600);
  assert.deepEqual(calls.map(c => c.ids), [[4]], 'offscreen IDs and duplicate event IDs produce no extra requests');
  feed.invalidate();
  await settle(1600);
  assert.deepEqual(calls.at(-1)?.ids, [3, 4]);
  slow = true;
  feed.view([8], [8]); await settle(1600);
  assert.deepEqual(calls.at(-1)?.ids, [8]);
  feed.dispose();
  assert.equal(calls.at(-1)?.signal?.aborted, true);
  const before = changes; release?.(); await settle(10_000);
  assert.equal(changes, before, 'a stale result cannot update the new conversation');
});

test('engagement: reaction buttons use explicit desired state, show pending selection and roll back failed writes', async t => {
  const { EngagementFeed } = await import('../lib/engagement-feed.ts');
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'] });
  const settle = async (ms: number) => { t.mock.timers.tick(ms); await new Promise<void>(r => setImmediate(r)); };
  const requests: unknown[] = [];
  let reject = false, finish: (() => void) | undefined, committed = 0;
  const feed = new EngagementFeed(async <T>(path: string, body?: unknown) => {
    if (path.endsWith('/reaction')) {
      requests.push(body); await new Promise<void>(r => { finish = r; });
      if (reject) throw new Error('offline');
      return undefined as T;
    }
    return { messages: [{ id: 8, readCount: 0, readByMe: false, reactions: [{ emoji: '👍', count: 1, mine: false }] }] } as T;
  }, () => {}, { now: Date.now, afterReaction: () => { committed++; } });
  feed.view([8], []); await settle(100);
  const add = feed.toggle(8, '👍');
  assert.deepEqual(feed.summary(8)?.reactions, [{ emoji: '👍', count: 2, mine: true }]);
  assert.equal(feed.pending(8), true);
  await feed.toggle(8, '👍'); // an in-flight button cannot queue a duplicate
  finish?.(); await add;
  assert.equal(feed.pending(8), false); assert.equal(committed, 1);
  reject = true;
  const remove = feed.toggle(8, '👍');
  assert.deepEqual(feed.summary(8)?.reactions, [{ emoji: '👍', count: 1, mine: false }]);
  finish?.(); await assert.rejects(remove, /offline/);
  assert.deepEqual(feed.summary(8)?.reactions, [{ emoji: '👍', count: 2, mine: true }]);
  assert.deepEqual(requests, [{ emoji: '👍', active: true }, { emoji: '👍', active: false }]);
  assert.equal(committed, 1); feed.dispose();
});

test('engagement: reading is gated by document visibility, focus, covering dialogs and the actual hit target', async () => {
  const { sampleMessages } = await import('../lib/engagement-viewport.ts');
  const rect = { left: 0, top: 0, right: 200, bottom: 60 };
  const row = (id: number, incoming: boolean, top = 0) => ({ dataset: { engagementId: String(id), receipt: incoming ? 'yes' : 'no' },
    isConnected: true, getBoundingClientRect: () => ({ ...rect, top, bottom: top + 60 }), contains: (node: unknown) => node === id,
    querySelector: () => ({ getBoundingClientRect: () => ({ ...rect, top, bottom: top + 60 }) }) });
  const rows = [row(3, true), row(4, false), row(7, true, 250), row(-1, true)] as unknown as HTMLElement[];
  const doc = { visibilityState: 'visible', hasFocus: () => true, querySelector: () => null as unknown, elementFromPoint: () => 3 };
  const sample = () => sampleMessages(rows, rect, doc as unknown as Document, 400, 200);
  assert.deepEqual(sample(), { visible: [3, 4], readable: [3] });
  doc.elementFromPoint = () => 8; assert.deepEqual(sample().readable, [], 'an overlay intercepts the hit test');
  doc.elementFromPoint = () => 3; doc.hasFocus = () => false; assert.deepEqual(sample().readable, []);
  doc.hasFocus = () => true; doc.querySelector = () => ({}); assert.deepEqual(sample().readable, []);
  doc.querySelector = () => null; doc.visibilityState = 'hidden'; assert.deepEqual(sample(), { visible: [], readable: [] });
});

test('engagement: seeing reaction buttons alone must not mark the clipped message text as read', async () => {
  const { sampleMessages } = await import('../lib/engagement-viewport.ts');
  const viewport = { left: 0, top: 100, right: 320, bottom: 300 };
  const content = { getBoundingClientRect: () => ({ left: 0, top: 40, right: 160, bottom: 80 }) };
  const row = { dataset: { engagementId: '4', receipt: 'yes' }, isConnected: true, contains: () => true,
    getBoundingClientRect: () => ({ left: 0, top: 40, right: 160, bottom: 240 }), querySelector: () => content };
  const doc = { visibilityState: 'visible', hasFocus: () => true, querySelector: () => null, elementFromPoint: () => ({}) };
  assert.deepEqual(sampleMessages([row as unknown as HTMLElement], viewport, doc as unknown as Document, 320, 300), { visible: [4], readable: [] });
});

test('engagement: recheck visibility at dispatch and respect server throttling without replaying unseen receipts', async t => {
  const { EngagementFeed } = await import('../lib/engagement-feed.ts');
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'] });
  const settle = async (ms: number) => { t.mock.timers.tick(ms); await new Promise<void>(r => setImmediate(r)); };
  let covered = false, writes = 0;
  const feed = new EngagementFeed(async <T>(path: string) => {
    if (path.endsWith('/read')) {
      writes++; if (writes === 1) throw Object.assign(new Error('throttled'), { status: 429 });
      return undefined as T;
    }
    return { messages: [{ id: 8, readCount: 0, readByMe: false, reactions: [] }] } as T;
  }, () => {}, { now: Date.now, beforeRead: () => feed.view([8], covered ? [] : [8]) });
  feed.view([8], [8]); await settle(100);
  covered = true; await settle(900); assert.equal(writes, 0, 'a stale queued observer cannot submit a receipt');
  covered = false; feed.view([8], [8]); await settle(700); assert.equal(writes, 1);
  await settle(59_000); assert.equal(writes, 1);
  covered = true; await settle(1500); assert.equal(writes, 1, 'a rate-limited receipt is not retried behind a dialog');
  covered = false; feed.view([8], [8]); await settle(700); assert.equal(writes, 2);
  feed.dispose();
});

test('engagement: large viewports split into paced batches of at most 100 unique persisted IDs', async t => {
  const { EngagementFeed } = await import('../lib/engagement-feed.ts');
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'] });
  const batches: number[][] = [], ids = Array.from({ length: 235 }, (_, i) => i + 1);
  const feed = new EngagementFeed(async <T>(_path: string, body?: unknown) => {
    const batch = (body as { ids: number[] }).ids; batches.push(batch);
    return { messages: batch.map(id => ({ id, readCount: 0, readByMe: false, reactions: [] })) } as T;
  }, () => {}, { now: Date.now });
  feed.view([...ids, -100, 0, ...ids], []);
  for (const ms of [100, 1500, 1500]) { t.mock.timers.tick(ms); await new Promise<void>(r => setImmediate(r)); }
  assert.deepEqual(batches.map(batch => batch.length), [100, 100, 35]);
  assert.deepEqual(batches.flat(), ids); feed.dispose();
});

test('engagement: an open dialog stays subscribed when its bubble leaves view, without creating a receipt', async t => {
  const { EngagementFeed } = await import('../lib/engagement-feed.ts');
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'] });
  const settle = async (ms: number) => { t.mock.timers.tick(ms); await new Promise<void>(r => setImmediate(r)); };
  const calls: unknown[] = [];
  const feed = new EngagementFeed(async <T>(path: string, body?: unknown) => {
    calls.push([path, body]);
    return { messages: [{ id: 8, readCount: 0, readByMe: false, reactions: [] }] } as T;
  }, () => {}, { now: Date.now });
  feed.view([8], [8]); await settle(100);
  feed.watch(8); feed.view([], []); await settle(1500); calls.length = 0;
  feed.invalidate([8, 999]); await settle(1500);
  assert.deepEqual(calls, [['/api/messages/activity', { ids: [8] }]]);
  feed.watch(null); feed.invalidate([8]); await settle(1500);
  assert.equal(calls.length, 1); feed.dispose();
});

test('engagement: an unexpected response row never makes a synthetic ID actionable', async t => {
  const { EngagementFeed } = await import('../lib/engagement-feed.ts');
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'] });
  const calls: string[] = [];
  const feed = new EngagementFeed(async <T>(path: string) => {
    calls.push(path);
    return { messages: [-1, 200].map(id => ({ id, readCount: 0, readByMe: false, reactions: [] })) } as T;
  }, () => {}, { now: Date.now });
  feed.view([8], []); t.mock.timers.tick(100); await new Promise<void>(r => setImmediate(r));
  await feed.toggle(-1, '👍'); await feed.toggle(200, '👍');
  assert.deepEqual(calls, ['/api/messages/activity']); feed.dispose();
});
