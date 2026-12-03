import test from 'node:test';
import assert from 'node:assert/strict';
import { roomScope } from '../lib/room-form.ts';

const deps = [{channel:'#dev',name:'Разработка'}];
test('a room cannot acquire a global audience from an empty, stale or missing selection', () => {
  for (const value of [null,'','#foreign']) assert.equal(roomScope(value,deps),undefined);
  assert.equal(roomScope('__global__',deps),null);
  assert.equal(roomScope('#dev',deps),'#dev');
});
