import test from 'node:test';
import assert from 'node:assert/strict';
import { subscribedRooms } from '../lib/room-directory.ts';
import { BrokerLane } from '../lib/broker-lane.ts';

const own = 'alice';
const join = (channel: string) => ({type:'join', channel} as const);
const part = (channel: string) => ({type:'part', channel} as const);
const names = (channel: string) => ({type:'names' as const, channel, members:[{nickname:own, prefix:''}]});
const allowed = () => true;
const error = (code: string) => ({type:'error', code, message:code} as const);

test('failed JOIN and PART retry with bounded backoff; NOT_JOINED on PART confirms an empty slot', () => {
  const lane = new BrokerLane();
  const wanted = ['#busy', '#other'];
  assert.deepEqual(lane.next(wanted, allowed, 0), join('#busy'));
  lane.receive(error('BROKER_ROOM_FULL'), own, 100);
  assert.deepEqual(lane.next(wanted, allowed, 101), join('#other'), 'one full room must not starve other joins');
  lane.receive(names('#other'), own, 102);
  assert.equal(lane.next(wanted, allowed, 103), undefined);
  let now = 100;
  for (let i=0; i<10; i++) {
    assert.equal(lane.next(wanted, allowed, now + 200), undefined, 'no hot retry');
    now += 30_000;
    assert.deepEqual(lane.next(wanted, allowed, now), join('#busy'), 'retry delay must be capped');
    if (i !== 9) lane.receive(error('BROKER_ROOM_FULL'), own, now);
  }
  assert.equal(lane.receive(names('#busy'), own, now).joined, '#busy');
  assert.equal(lane.receive(names('#busy'), own, now).joined, undefined, 'ordinary NAMES is not another join');
  assert.deepEqual(lane.next(['#other'], allowed, now), part('#busy'));
  lane.receive(error('NOT_READY'), own, now);
  assert.equal(lane.isJoined('#busy'), true);
  assert.equal(lane.next(['#other'], allowed, now + 200), undefined);
  assert.deepEqual(lane.next(['#other'], allowed, now + 30_000), part('#busy'));
  assert.equal(lane.receive(error('NOT_JOINED'), own, now + 30_001).notJoined, '#busy');
  assert.equal(lane.isJoined('#busy'), false);
});

test('a queued send never overlaps a JOIN; only the send’s own terminal response releases its command slot', () => {
  const lane = new BrokerLane();
  const msg = {type:'message', target:'bob', text:'one'} as const;
  assert.deepEqual(lane.next(['#one'], allowed, 0), join('#one'));
  assert.equal(lane.enqueue(msg, 10), true);
  assert.equal(lane.enqueue(msg, 20), false);
  assert.equal(lane.next(['#one'], allowed, 25), undefined);
  assert.ok(!lane.receive(error('BROKER_ROOM_FULL'), own, 30).sendFailed);
  assert.deepEqual(lane.next(['#one'], allowed, 35), msg);
  assert.equal(lane.next(['#one'], allowed, 900), undefined);
  lane.receive({type:'message', from:'bob', target:own, text:'one', time:'now'}, own, 901);
  assert.equal(lane.next(['#one'], allowed, 902), undefined);
  assert.equal(lane.receive(error('BROKER_RECIPIENT_OFFLINE'), own, 903).sendFailed, true);
  assert.deepEqual(lane.next(['#one'], allowed, 904), join('#one'));
  lane.receive(names('#one'), own, 905);
  assert.ok(lane.enqueue({...msg, target:'#one'}, 905));
  lane.next(['#one'], allowed, 906);
  assert.deepEqual(lane.receive(error('NOT_JOINED'), own, 907), {sendFailed:true, notJoined:'#one'});
  assert.deepEqual(lane.next(['#one'], allowed, 908), join('#one'));
});

test('a send queued by a reopened room waits for the pending PART and a fresh JOIN rather than failing or sending too early', () => {
  const lane = new BrokerLane(), room = '#one', msg = {type:'message', target:room, text:'after reopening'} as const;
  lane.next([room], allowed, 0); lane.receive(names(room), own, 100);
  assert.deepEqual(lane.next([], allowed, 200), part(room));
  assert.ok(lane.enqueue(msg, 300));
  assert.equal(lane.next([room], allowed, 400), undefined);
  lane.receive({...part(room), nickname:own}, own, 500);
  assert.deepEqual(lane.next([room], allowed, 600), join(room));
  assert.equal(lane.next([room], allowed, 700), undefined);
  lane.receive(names(room), own, 800);
  assert.deepEqual(lane.next([room], allowed, 900), msg);
  assert.equal(lane.receive({...msg, from:own, time:'now'}, own, 1000).sent, true);
  assert.equal(lane.next([room], allowed, 1200), undefined);
});

test('lost acknowledgement reconnects rather than assigning a late error to a different command', () => {
  const lane = new BrokerLane();
  lane.next(['#one'], allowed, 0);
  assert.deepEqual(lane.next(['#two'], allowed, 60_000), {type:'reconnect'});
});

test('a capacity switch waits for the actual PART; reopening during PART waits, then reacquires exactly one slot', () => {
  const lane = new BrokerLane();
  const rooms = Array.from({length:21}, (_,i) => `#r${i}`);
  const wanted = (active: string) => subscribedRooms(rooms, active);
  for (const room of rooms.slice(0,20)) {
    assert.deepEqual(lane.next(wanted('#r0'), allowed, 0), join(room));
    assert.equal(lane.isJoined(room), false);
    assert.equal(lane.next(wanted('#r0'), allowed, 300), undefined);
    assert.equal(lane.receive({...join(room), nickname:own}, own, 301).joined, room);
  }
  assert.deepEqual(lane.next(wanted('#r20'), allowed, 500), part('#r19'));
  assert.equal(lane.isJoined('#r19'), true);
  assert.equal(lane.next(wanted('#r20'), allowed, 800), undefined);
  assert.equal(lane.next(wanted('#r19'), allowed, 1000), undefined);
  lane.receive({...part('#r19'), nickname:'bob'}, own, 1100);
  assert.equal(lane.next(wanted('#r19'), allowed, 1200), undefined);
  lane.receive({...part('#r19'), nickname:own}, own, 1250);
  assert.equal(lane.isJoined('#r19'), false);
  assert.deepEqual(lane.next(wanted('#r19'), allowed, 1300), join('#r19'));
  assert.equal(lane.receive(names('#r19'), own, 1400).joined, '#r19');
  assert.equal(lane.next(wanted('#r19'), allowed, 1600), undefined);
});
