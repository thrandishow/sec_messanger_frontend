import type { Attachment } from './protocol';

export type ResourceFolder = { id: string; revision: number; name: string; department: string | null; position: number };
export type ResourceItem = { id: string; revision: number; folderId: string; title: string; description: string; tags: string[];
  type: string; url: string | null; file: Attachment | null; position: number; created_at: number };
export type Library = { folders: ResourceFolder[]; items: ResourceItem[] };
export type LibraryFilters = { q: string; scope: string; kind: string; type: string; tag: string; sort: 'position' | 'title' | 'newest' };
export const defaultFilters: LibraryFilters = { q: '', scope: '', kind: '', type: '', tag: '', sort: 'position' };

const fold = (s: string) => s.trim().toLocaleLowerCase('ru');
const byText = (a: string, b: string) => a.localeCompare(b, 'ru', { sensitivity: 'base' });
export function filterLibrary(library: Library, filters: LibraryFilters) {
  const q = fold(filters.q), type = fold(filters.type), tag = fold(filters.tag);
  const grouped = new Map<string, ResourceItem[]>();
  for (const item of library.items) {
    const group = grouped.get(item.folderId);
    if (group) group.push(item); else grouped.set(item.folderId, [item]);
  }
  return library.folders.filter(f => !filters.scope || (f.department ?? 'global') === filters.scope)
    .sort((a, b) => a.position - b.position || byText(a.name, b.name) || byText(a.id, b.id))
    .map(folder => {
      const folderMatch = fold(folder.name).includes(q);
      const items = (grouped.get(folder.id) ?? []).filter(i =>
        (!filters.kind || (i.file ? 'file' : 'link') === filters.kind) && (!type || fold(i.type) === type) &&
        (!tag || i.tags.some(t => fold(t) === tag)) && (folderMatch ||
          [i.title, i.description, i.type, i.url ?? '', i.file?.name ?? '', ...i.tags].some(s => fold(s).includes(q))));
      items.sort((a, b) => (filters.sort === 'position' ? a.position - b.position : filters.sort === 'newest' ? b.created_at - a.created_at : 0)
        || byText(a.title, b.title) || byText(a.id, b.id));
      return { folder, items, folderMatch };
    }).filter(g => g.items.length || (g.folderMatch && !filters.kind && !type && !tag));
}

export const draftUploadPath = (name: string) => `/api/files?${new URLSearchParams({ scope: 'resource-draft', name })}`;

export function safeWebLink(raw: string | null): string | null {
  if (!raw) return null;
  const value = raw.trim();
  const authority = /^https?:\/\/([^/?#]+)/i.exec(value)?.[1];
  if (!authority || /[\s\\\x00-\x1f\x7f]/.test(value) || /[@%]/.test(authority)) return null;
  try {
    const url = new URL(value);
    return url.hostname && !url.username && !url.password && url.href.length <= 2048 ? url.href : null;
  } catch { return null; }
}

export function parseTags(input: string): string[] {
  const seen = new Set<string>();
  const result = input.split(',').map(t => t.trim()).filter(t => {
    if (!t || seen.has(fold(t))) return false;
    seen.add(fold(t)); return true;
  });
  if (result.length > 12 || result.some(t => t.length > 40 || /[\x00-\x1f\x7f]/.test(t))) {
    throw new Error('Можно указать до 12 тегов, каждый длиной до 40 символов.');
  }
  return result;
}

export type ItemFields = Pick<ResourceItem, 'title' | 'description' | 'type' | 'tags' | 'position'>;
type ResourceRef = { id: string; revision: number };
type ItemSource = { file: File } | { fileId: string } | { url: string };
type Transport = { stage: (file: File) => Promise<Attachment>; post: (path: string, body: unknown) => Promise<unknown> };

export class ResourceSnapshotError extends Error {}
function revision(row: Pick<ResourceRef, 'revision'>): number {
  if (!Number.isSafeInteger(row.revision) || row.revision < 1)
    throw new ResourceSnapshotError('Не удалось проверить версию записи. Изменения не отправлены. Проверьте версию сервера и заново откройте форму.');
  return row.revision;
}
export function folderPayload(fields: Pick<ResourceFolder,'name'|'position'|'department'>, original?: Pick<ResourceRef,'revision'>) {
  return original ? {...fields, expectedRevision:revision(original)} : fields;
}

export async function publishItem(fields: ItemFields, source: ItemSource,
  snapshot: { folder: ResourceRef; item?: ResourceRef }, transport: Transport) {
  const {folder, item} = snapshot;
  const path = `/api/resources/items${item ? '/'+encodeURIComponent(item.id) : ''}`;
  const metadata = { ...fields, folderId: folder.id, expectedFolderRevision: revision(folder),
    ...(item ? { expectedRevision: revision(item) } : {}) };
  let staged: Attachment | null = null;
  let attachment: { fileId: string } | { url: string };
  if ('file' in source) {
    if (!source.file.size || source.file.size > 10 * 1024 * 1024) throw new Error('Выберите непустой файл размером до 10 МиБ.');
    staged = await transport.stage(source.file);
    attachment = { fileId: staged.id };
  } else if ('url' in source) {
    const url = safeWebLink(source.url);
    if (!url) throw new Error('Укажите полный адрес http:// или https:// без имени пользователя и пароля.');
    attachment = { url };
  } else { attachment = source; }
  try {
    await transport.post(path, { ...metadata, ...attachment });
  } catch (e) {
    // If the commit succeeded but the response was lost, this draft-only endpoint
    // cannot remove the published file. Unreachable/unclaimed drafts also expire.
    if (staged) await transport.post(`/api/resources/drafts/${encodeURIComponent(staged.id)}/delete`, {}).catch(() => undefined);
    throw e;
  }
}
