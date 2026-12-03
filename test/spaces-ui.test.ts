import test from 'node:test';
import assert from 'node:assert/strict';
import { chatReducer, initialState } from '../lib/chat-state.ts';
import { groupThreads, mayPublish, subscribedRooms } from '../lib/room-directory.ts';
import type { Channel } from '../lib/protocol.ts';

const catalog: Channel[] = [
  {channel:'#schedule', name:'Расписание', department:null, kind:'channel', canWrite:false},
  {channel:'#red',name:'Дизайн', department:'#red',kind:'chat',canWrite:true},
];
test('sidebar separates globals, department rooms and direct messages; unknown permissions fail closed', () => {
  const state = chatReducer(initialState(), {type:'catalog', targets:[...catalog.map(c=>c.channel),'bob']});
  const threads = Object.values(state.conversations).filter(t=>t.target!=='#general');
  const groups = groupThreads(threads,catalog,[{channel:'#red',name:'Дизайн'}]);
  assert.deepEqual(groups.map(g=>[g.label,...g.threads.map(t=>t.target)]),[
    ['Вне отделов','#schedule'], ['Дизайн','#red'], ['Личные сообщения','bob']]);
  assert.equal(mayPublish('#schedule',catalog),false);
  assert.equal(mayPublish('#red',catalog),true);
  assert.equal(mayPublish('#unknown',catalog),false);
});
test('the active room always gets a broker subscription even after 20 departments', () => {
  const all=Array.from({length:48},(_,i)=>`#room-${i}`);
  const wanted=subscribedRooms(all,'#room-47');
  assert.equal(wanted.length,20); assert.equal(wanted[0],'#room-47');
  assert.equal(new Set(wanted).size,20);
});

test('all visible rooms remain addressable even when an employee belongs to many departments', () => {
  const targets = Array.from({length: 65}, (_, i) => `#room-${i}`);
  const state = chatReducer(initialState(), {type:'catalog',targets});
  assert.ok(state.conversations['#room-64'], 'the last room must not silently disappear');
  assert.equal(chatReducer(state, {type:'open',target:'#room-64'}).active, '#room-64');
});

test('NAMES containing self confirms membership when a duplicate JOIN is answered without self-JOIN', () => {
  const names = (nickname: string) => chatReducer(initialState(), {type:'event', nickname:'alice',
    event:{type:'names', channel:'#general', members:[{nickname, prefix:''}]}});
  assert.equal(names('bob').conversations['#general']?.joined, false);
  assert.equal(names('alice').conversations['#general']?.joined, true);
});

test('removing a broker subscription keeps the room and history in the catalog', () => {
  const state = chatReducer(initialState(), {type:'event',nickname:'alice',event:{type:'part',nickname:'alice',channel:'#general'}});
  assert.equal(state.conversations['#general']?.joined, false);
  assert.equal(state.active, '#general');
});

test('an authoritative catalog forgets revoked rooms atomically, without treating revocation as a user close', () => {
  let state = chatReducer(initialState(), {type:'catalog', targets:['#general', '#team']});
  state = chatReducer(state, {type:'open', target:'#team'});
  state = chatReducer(state, {type:'draft', target:'#team', text:'old private draft'});
  state = chatReducer(state, {type:'catalog', targets:['#general']});
  state = chatReducer(state, {type:'event', nickname:'alice', event:{type:'message', target:'#team', from:'bob', text:'stale', id:70, time:'now'}});
  assert.equal(state.conversations['#team'], undefined);
  assert.equal(state.drafts['#team'], undefined);
  assert.equal(state.active, '#general');
  state = chatReducer(state, {type:'catalog', targets:['#general', '#team']});
  assert.deepEqual(state.conversations['#team']?.messages, []);
});

test('closed rooms and DMs survive catalog refresh; only an explicit open or a new incoming DM reopens them', () => {
  const targets = ['#general', '#quiet', 'bob'];
  let state = chatReducer(initialState(), {type:'catalog', targets});
  const message = (from: string, target: string, id: number) => {
    state = chatReducer(state, {type:'event', nickname:'alice', event:{type:'message', from, target, id, text:`m${id}`, time:'now'}});
  };
  message('bob', 'alice', 7);
  state = chatReducer(state, {type:'remove', target:'bob'});
  state = chatReducer(state, {type:'remove', target:'#quiet'});
  state = chatReducer(state, {type:'catalog', targets});
  message('alice', 'bob', 8); // A late outgoing echo is not new incoming mail.
  message('bob', 'alice', 7); // Nor is a replay of the last known message.
  message('bob', '#quiet', 9); // Can arrive while the PART is pending.
  assert.equal(Object.hasOwn(state.conversations, 'bob'), false);
  assert.equal(Object.hasOwn(state.conversations, '#quiet'), false);
  message('bob', 'alice', 10);
  assert.equal(state.conversations.bob?.unread, 1);
  assert.deepEqual(state.conversations.bob?.messages.map(m => m.id), [10]);
  state = chatReducer(state, {type:'open', target:'#quiet'});
  assert.equal(state.active, '#quiet');
  assert.ok(state.conversations['#quiet']);
});

test('a live DM past 50 historical peers keeps the message, unread count and ability to select any peer', () => {
  const peers = Array.from({length: 80}, (_, i) => `peer${i}`);
  let state = chatReducer(initialState(), {type:'catalog', targets:['#general', ...peers]});
  const incoming = {type:'message', from:'constructor', target:'alice', id:55, text:'new', time:'now'} as const;
  for (let i=0; i<2; i++) state = chatReducer(state, {type:'event', nickname:'alice', event:incoming});
  const key: string = incoming.from;
  assert.equal(state.conversations[key]?.unread, 1);
  assert.deepEqual(state.conversations[key]?.messages.map(m => m.id), [55]);
  assert.ok(peers.every(p => state.conversations[p]));
  assert.equal(chatReducer(state, {type:'open', target:'another'}).active, 'another');
});

test('background refresh errors and dismissing notices cannot reject an unrelated send', () => {
  let state = chatReducer(initialState(), {type:'draft', target:'#general', text:'sending'});
  state = chatReducer(state, {type:'sending', target:'#general', text:'sending'});
  const pending = state.pending;
  for (const action of [{type:'error', message:'catalog failed'}, {type:'notice', message:'history failed'}, {type:'error', message:null}] as const) {
    state = chatReducer(state, action);
    assert.equal(state.error, action.message);
    assert.equal(state.pending, pending);
    assert.equal(state.drafts['#general'], 'sending');
  }
  state = chatReducer(state, {type:'send-failed', message:'delivery rejected'});
  assert.equal(state.pending, null);
  assert.equal(state.drafts['#general'], 'sending');
});

test('a legacy live frame without a persisted ID can never be mistaken for an actionable database row', () => {
  const state = chatReducer(initialState(), {type:'event',nickname:'alice',event:{type:'message',from:'bob',target:'#general',text:'old',time:'2026-01-01T10:00:00Z'}});
  assert.ok(state.conversations['#general']!.messages[0]!.id < 0);
});
