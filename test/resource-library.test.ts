import test from 'node:test';
import assert from 'node:assert/strict';
import { defaultFilters, draftUploadPath, filterLibrary, parseTags, publishItem, safeWebLink, type Library } from '../lib/resource-library.ts';

const metadata = { description: '', tags: [], type: 'Инструкция', position: 0, url: null, file: null, created_at: 20, revision: 1 };
const library: Library = {
  folders: [
    { id: 'b', name: 'Финансы', department: '#finance', position: 8, revision: 1 },
    { id: 'a', name: 'Справочник', department: null, position: 1, revision: 1 },
    { id: 'c', name: 'Архив', department: '#finance', position: 9, revision: 2 },
  ],
  items: [
    { ...metadata, id: 'x', title: 'Отчёт', folderId: 'b', description: 'Порядок выплат', tags: ['Квартал'], position: 5, file: { id: 'fx', name: 'report.pdf', size: 12 } },
    { ...metadata, id: 'y', title: 'Аванс', folderId: 'b', type: 'Шаблон', position: 10, created_at: 8, url: 'https://example.test/advance' },
    { ...metadata, id: 'z', title: 'Адреса', folderId: 'a', url: 'https://example.test/locations' },
  ],
};

test('folders preserve empty shelves, combine scope/format/type/tag/text filters, and sort entries without mutating the catalog', () => {
  const view = (overrides = {}) => filterLibrary(library, { ...defaultFilters, ...overrides }).map(group => [group.folder.id, group.items.map(i => i.id)]);
  assert.deepEqual(view(), [['a', ['z']], ['b', ['x', 'y']], ['c', []]]);
  assert.deepEqual(view({ scope: 'global' }), [['a', ['z']]]);
  assert.deepEqual(view({ scope: '#finance', q: 'ВЫПЛАТ', kind: 'file', type: 'Инструкция', tag: 'квартал' }), [['b', ['x']]]);
  assert.deepEqual(view({ q: 'REPORT.pdf' }), [['b', ['x']]]);
  assert.deepEqual(view({ q: 'Архив' }), [['c', []]]);
  assert.deepEqual(view({ q: 'Архив', kind: 'link' }), []);
  assert.deepEqual(view({ scope: '#finance', sort: 'title' }), [['b', ['y', 'x']], ['c', []]]);
  assert.deepEqual(view({ scope: '#finance', sort: 'newest' }), [['b', ['x', 'y']], ['c', []]]);
  assert.deepEqual(library.folders.map(f => f.id), ['b', 'a', 'c']);
});

const folder = { id:'private', revision:3 };
const fields = { title: 'Памятка', type: 'Шаблон', description: 'Для отдела', tags: ['Отдел'], position: 2 };
test('editor stages only private bytes, publishes once, and can edit metadata without re-uploading', async () => {
  const file = new File(['test'], 'Итог & №1.txt');
  const url = new URL(draftUploadPath(file.name), 'https://local.test');
  assert.equal(url.pathname, '/api/files'); assert.equal(url.searchParams.get('scope'), 'resource-draft'); assert.equal(url.searchParams.get('name'), file.name);
  const calls: unknown[] = [];
  const transport = { stage: async (f: File) => { calls.push(f); return { id: 'my-file', name: f.name, size: f.size }; },
    post: async (path: string, body: unknown) => { calls.push([path, body]); } };
  await publishItem(fields, { file }, {folder}, transport);
  await publishItem(fields, { fileId: 'my-file' }, {folder,item:{id:'entry/1',revision:2}}, transport);
  const payload = { ...fields, folderId:folder.id, expectedFolderRevision:3, fileId: 'my-file' };
  assert.deepEqual(calls, [file, ['/api/resources/items', payload], ['/api/resources/items/entry%2F1', { ...payload, expectedRevision:2 }]]);
});

test('failed publication discards only the staged bytes, never via the published-file delete endpoint', async () => {
  const calls: string[] = [];
  await assert.rejects(publishItem(fields, { file: new File(['x'], 'x') }, {folder}, {
    stage: async () => ({ id: 'draft/one', name: 'x', size: 1 }),
    post: async path => { calls.push(path); if (calls.length === 1) throw Error('publish failed'); },
  }), /publish failed/);
  assert.deepEqual(calls, ['/api/resources/items', '/api/resources/drafts/draft%2Fone/delete']);
});

test('only explicit HTTP(S) links can be opened; tags are deduplicated and bounded', () => {
  assert.equal(safeWebLink('http://intranet:8080/doc#part'), 'http://intranet:8080/doc#part');
  for (const raw of ['javascript:alert(1)', '//elsewhere.test', 'https://user:pass@host.test/', 'https:///bad', 'https://host.test\\trick']) assert.equal(safeWebLink(raw), null);
  assert.deepEqual(parseTags(' Альфа, альфа, , Бета '), ['Альфа', 'Бета']);
  assert.throws(() => parseTags('я'.repeat(41)), /тег/i);
});
