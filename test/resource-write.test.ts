import test from 'node:test';
import assert from 'node:assert/strict';
import { publishItem } from '../lib/resource-library.ts';
import * as resources from '../lib/resource-library.ts';

const fields = { title:'Памятка', type:'Инструкция', description:'', tags:[], position:0 };
const source = {url:'https://example.test/guide'};
const noUpload = async (): Promise<never> => { throw Error('unexpected upload'); };

test('item create and edit send the revisions of the destination and original item shown to the editor', async () => {
  const calls: unknown[] = [];
  const transport = {stage:noUpload, post:async (path:string, body:unknown) => { calls.push([path,body]); }};
  const folder = {id:'private',revision:4};
  await publishItem(fields,source,{folder},transport);
  await publishItem(fields,source,{folder,item:{id:'entry/1',revision:7}},transport);
  const body = {...fields,...source,folderId:'private',expectedFolderRevision:4};
  assert.deepEqual(calls, [['/api/resources/items',body],['/api/resources/items/entry%2F1',{...body,expectedRevision:7}]]);
});

test('a rename carries the folder revision seen by the editor; new folders do not expect an existing row', () => {
  const rename = {name:'Новое название',position:2,department:null};
  assert.deepEqual(resources.folderPayload(rename,{revision:5}),{...rename,expectedRevision:5});
  assert.deepEqual(resources.folderPayload(rename),rename);
  assert.throws(() => resources.folderPayload(rename,JSON.parse('{}')), /верси/i);
});

test('a missing or invalid revision blocks changes before a file is staged', async () => {
  const calls:string[] = [];
  const transport = {stage:async (f:File) => { calls.push('stage'); return {id:'draft',name:f.name,size:f.size}; },
    post:async () => { calls.push('post'); }};
  for (const snapshot of [{folder:JSON.parse('{"id":"f"}')},
    {folder:{id:'f',revision:4},item:{id:'i',revision:0}}]) {
    await assert.rejects(publishItem(fields,{file:new File(['x'],'x')},snapshot,transport),/верси/i);
  }
  assert.deepEqual(calls,[]);
});
