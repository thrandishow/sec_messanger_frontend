'use client';
import { useEffect, useId, useMemo, useState, type Dispatch, type SetStateAction, type FormEvent } from 'react';
import { ChevronDown, ChevronRight, Download, ExternalLink, FileText, Folder, FolderPlus, Link as LinkIcon, Pencil, Plus, Search, Trash2 } from 'lucide-react';
import { api, ApiError, fileUrl, requestError } from '@/lib/api';
import type { Attachment, Department, User } from '@/lib/protocol';
import { defaultFilters, draftUploadPath, filterLibrary, folderPayload, parseTags, publishItem, ResourceSnapshotError, safeWebLink,
  type Library, type LibraryFilters, type ResourceFolder, type ResourceItem } from '@/lib/resource-library';
import { Modal } from './modal';
import styles from './resources.module.css';

type Editor = { kind: 'folder'; folder?: ResourceFolder; scope: string } | { kind: 'item'; item?: ResourceItem; folderId: string };
type Run = (action: () => Promise<unknown>, message: string) => Promise<void>;
type Props = { user: User; onClose: () => void };
const root = '/api/resources';
const endpoint = (group: 'folders' | 'items', id?: string) => `${root}/${group}${id ? '/'+encodeURIComponent(id) : ''}`;
const audience = (scope: string | null, depts: Department[]) => scope ? (depts.find(d => d.channel === scope)?.name ?? scope) : 'Вся организация';
const choices = (values: string[]) => [...new Set(values)].sort((a,b) => a.localeCompare(b,'ru'));
const text = (form: FormData, key: string) => String(form.get(key) ?? '').trim();
function problem(e: unknown) {
  if (e instanceof ApiError) {
    if (e.code === 'FOLDER_NOT_EMPTY') return 'Сначала перенесите или удалите все материалы из папки.';
    if (e.code === 'STALE_RESOURCE') return 'Другой редактор изменил папку или материал. Ваши изменения не сохранены. Откройте запись заново и проверьте, кому она доступна.';
    if (e.code === 'INVALID_INPUT') return 'Проверьте название, адрес ссылки, теги и порядок.';
    return e.message;
  }
  return e instanceof Error && !(e instanceof TypeError) ? e.message : requestError(e);
}
async function stage(file: File): Promise<Attachment> {
  const base = (process.env.NEXT_PUBLIC_API_URL ?? '').replace(/\/$/, '');
  const r = await fetch(base + draftUploadPath(file.name), { method: 'POST', credentials: 'include', headers: { 'Content-Type': 'application/octet-stream' }, body: file });
  if (!r.ok) {
    const body = await r.json().catch(() => ({}));
    if (r.status === 413) throw new Error('Файл превышает 10 МиБ.');
    throw new ApiError(r.status, body.error ?? 'UNAVAILABLE');
  }
  return (await r.json()).file;
}
async function load(signal?: AbortSignal) {
  const [library, directory] = await Promise.all([api<Library>(root, undefined, signal), api<{ departments: Department[] }>('/api/directory', undefined, signal)]);
  if (!Array.isArray(library.folders) || !Array.isArray(library.items) || !Array.isArray(directory.departments)) throw new Error('Для библиотеки папок требуется обновление сервера.');
  return { library, departments: directory.departments };
}

export function Resources({ user, onClose, revision }: Props & { revision: number }) {
  const [filters, setFilters] = useState<LibraryFilters>(defaultFilters);
  // Retain the user's filter, never the previous catalog, editor or pending request.
  return <ResourcePanel key={`${user.id}:${user.role}:${user.departments?.join(',') ?? user.department ?? ''}:${revision}`} user={user} onClose={onClose} filters={filters} setFilters={setFilters} />;
}
function ResourcePanel({ user, onClose, filters, setFilters }: Props & {
  filters: LibraryFilters; setFilters: Dispatch<SetStateAction<LibraryFilters>>;
}) {
  const [data, setData] = useState<Awaited<ReturnType<typeof load>> | null>(null);
  const [editor, setEditor] = useState<Editor | null>(null);
  const [retry, setRetry] = useState(0);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const [notice, setNotice] = useState('');
  const editable = user.role === 'admin' || user.role === 'moderator';
  useEffect(() => {
    const c = new AbortController();
    load(c.signal).then(result => { if (!c.signal.aborted) setData(result); }).catch(e => { if (!c.signal.aborted) setError(problem(e)); });
    return () => c.abort();
  }, [retry]);
  const groups = useMemo(() => data ? filterLibrary(data.library, filters) : [], [data, filters]);
  const advanced = Boolean(filters.type || filters.tag || filters.kind);
  const filtered = Boolean(filters.q.trim() || filters.scope || advanced || filters.sort !== 'position');
  function change<K extends keyof LibraryFilters>(key: K, value: LibraryFilters[K]) { setFilters(f => ({ ...f, [key]: value })); }
  function open(next: Editor | null) { setEditor(next); setError(''); setNotice(''); }
  const run: Run = async (action, message) => {
    setBusy(true); setError(''); setNotice('');
    try {
      await action(); setEditor(null); setNotice(message);
      setData(null); setRetry(n => n + 1);
    } catch (e) {
      if (e instanceof ResourceSnapshotError || (e instanceof ApiError && (e.code === 'STALE_RESOURCE' || e.status === 404))) {
        // The form's source or audience may no longer be valid. Reload, never replay the write.
        setEditor(null); setData(null); setRetry(n => n + 1);
      }
      setError(problem(e));
    }
    finally { setBusy(false); }
  };
  function reload() { setError(''); setData(null); setRetry(n => n + 1); }
  function remove(group: 'folders' | 'items', id: string, name: string) {
    if (window.confirm(`Удалить ${group === 'folders' ? 'папку' : 'материал'} «${name}»?`)) {
      void run(() => api(`${endpoint(group,id)}/delete`, {}), group === 'folders' ? 'Папка удалена.' : 'Материал удалён.');
    }
  }
  const title = editor?.kind === 'folder' ? (editor.folder ? 'Редактировать папку' : 'Новая папка') : editor?.kind === 'item' ? (editor.item ? 'Редактировать материал' : 'Новый материал') : 'Полезные ресурсы';
  return <Modal title={title} onClose={onClose}><section className={styles.library} aria-label="Библиотека ресурсов">
    {error && <p className="form-error" role="alert">{error}</p>}
    {notice && <p className={styles.notice} role="status">{notice}</p>}
    {!data ? (error ? <button className="secondary-button" onClick={reload}>Повторить загрузку</button> : <p role="status">Загружаем ресурсы…</p>) :
      editor?.kind === 'folder' ? <FolderEditor editor={editor} departments={data.departments} busy={busy} run={run} cancel={() => open(null)} /> :
      editor?.kind === 'item' ? <ItemEditor editor={editor} library={data.library} departments={data.departments} busy={busy} run={run} cancel={() => open(null)} /> : <>
        <p className={styles.intro}>Инструкции, шаблоны и ссылки для всей организации и ваших отделов.</p>
        <div className={styles.toolbar}><label className={`search-box ${styles.search}`}><Search size={18}/><input aria-label="Поиск по ресурсам" type="search" maxLength={256} placeholder="Поиск по названию, описанию или тегу" value={filters.q} onChange={e => change('q',e.target.value)}/></label>
          {editable && <div className={styles.actions}><button className="secondary-button" disabled={busy} onClick={() => open({ kind:'folder', scope:filters.scope })}><FolderPlus size={16}/>Новая папка</button>
            <button className="primary-button" disabled={busy || !data.library.folders.length} onClick={() => open({ kind:'item', folderId:'' })}><Plus size={16}/>Добавить материал</button></div>}</div>
        <div className={styles.filters}>
          <label>Область<select value={filters.scope} onChange={e => change('scope',e.target.value)}><option value="">Все доступные</option><option value="global">Вся организация</option>{data.departments.map(d => <option key={d.channel} value={d.channel}>{d.name}</option>)}</select></label>
          <label>Сортировка<select value={filters.sort} onChange={e => change('sort', e.target.value as LibraryFilters['sort'])}><option value="position">По порядку</option><option value="title">По названию</option><option value="newest">Сначала новые</option></select></label>
        </div>
        <details className={styles.more}><summary>Фильтры{advanced ? ' · применены' : ''}</summary><div className={styles.filters}>
          <label>Формат<select value={filters.kind} onChange={e => change('kind',e.target.value)}><option value="">Все форматы</option><option value="file">Файлы</option><option value="link">Ссылки</option></select></label>
          <label>Тип<select value={filters.type} onChange={e => change('type',e.target.value)}><option value="">Все типы</option>{choices(data.library.items.map(i => i.type)).map(v => <option key={v}>{v}</option>)}</select></label>
          <label>Тег<select value={filters.tag} onChange={e => change('tag',e.target.value)}><option value="">Все теги</option>{choices(data.library.items.flatMap(i => i.tags)).map(v => <option key={v}>{v}</option>)}</select></label>
        </div></details>
        <div className={styles.count}><span aria-live="polite">Папки: {groups.length} · материалы: {groups.reduce((n,g) => n + g.items.length,0)}</span>{filtered && <button className="text-button" onClick={() => setFilters(defaultFilters)}>Сбросить фильтры</button>}</div>
        {!groups.length && <div className={styles.empty}><Folder size={28}/><strong>{filtered ? 'Ничего не найдено' : 'Ресурсов пока нет'}</strong><p>{filtered ? 'Попробуйте другой запрос или сбросьте фильтры.' : editable ? 'Создайте папку и выберите, кому она будет доступна.' : 'Здесь появятся материалы, опубликованные для вас.'}</p></div>}
        <div className={styles.folders}>{groups.map(({folder,items}) => <FolderCard key={folder.id+':'+filters.q+':'+filters.tag+':'+filters.kind+':'+filters.type} folder={folder} items={items} scopeName={audience(folder.department,data.departments)} editable={editable} busy={busy} open={open} remove={remove} onTag={tag => change('tag',tag)} />)}</div>
      </>}
    {busy && <p className={styles.status} role="status">Сохраняем изменения…</p>}
  </section></Modal>;
}

function FolderCard({ folder, items, scopeName, editable, busy, open, remove, onTag }: {
  folder: ResourceFolder; items: ResourceItem[]; scopeName: string; editable: boolean; busy: boolean;
  open: (e: Editor) => void; remove: (group: 'folders' | 'items', id: string, name: string) => void; onTag: (tag: string) => void;
}) {
  const [expanded, setExpanded] = useState(true);
  const region = useId();
  return <section className={styles.folder}><header className={styles.folderHead}>
    <h3><button className={styles.folderToggle} aria-expanded={expanded} aria-controls={region} onClick={() => setExpanded(!expanded)}>{expanded ? <ChevronDown size={16}/> : <ChevronRight size={16}/>}<Folder size={20}/><span><strong>{folder.name}</strong><small>{scopeName} · {items.length}</small></span></button></h3>
    {editable && <div className={styles.icons}><button className="icon-button" disabled={busy} aria-label={`Добавить материал в папку ${folder.name}`} title="Добавить материал" onClick={() => open({kind:'item',folderId:folder.id})}><Plus/></button>
      <button className="icon-button" disabled={busy} aria-label={`Редактировать папку ${folder.name}`} title="Редактировать папку" onClick={() => open({kind:'folder',folder,scope:folder.department ?? 'global'})}><Pencil/></button>
      <button className="icon-button" disabled={busy} aria-label={`Удалить папку ${folder.name}`} title="Удалить пустую папку" onClick={() => remove('folders',folder.id,folder.name)}><Trash2/></button></div>}
  </header><div id={region} hidden={!expanded}>
    {!items.length && <p className={styles.emptyFolder}>В папке пока нет материалов.</p>}
    {items.map(item => {
      const href = item.file ? fileUrl(item.file.id) : safeWebLink(item.url);
      return <article className={styles.item} key={item.id}><div className={styles.itemTop}>
        <span className={styles.kind}>{item.file ? <FileText size={17}/> : <LinkIcon size={17}/>}</span><div className={styles.content}>
          {href ? <a href={href} {...(item.file ? { download: true } : { target:'_blank', rel:'noopener noreferrer', referrerPolicy:'no-referrer' as const })}>{item.title}{item.file ? <Download size={14}/> : <ExternalLink size={14}/>}</a> : <strong>{item.title}</strong>}
          <small>{item.type} · {item.file ? `${item.file.name} · ${item.file.size < 1048576 ? `${Math.ceil(item.file.size / 1024)} КиБ` : `${(item.file.size / 1048576).toFixed(1)} МиБ`}` : (href ? new URL(href).host : 'Ссылка недоступна')}</small></div>
        {editable && <div className={styles.icons}><button className="icon-button" disabled={busy} aria-label={`Редактировать материал ${item.title}`} onClick={() => open({kind:'item',item,folderId:folder.id})}><Pencil/></button><button className="icon-button" disabled={busy} aria-label={`Удалить материал ${item.title}`} onClick={() => remove('items',item.id,item.title)}><Trash2/></button></div>}
      </div>{item.description && <p>{item.description}</p>}{item.tags.length > 0 && <div className={styles.tags}>{item.tags.map(tag => <button key={tag} onClick={() => onTag(tag)} aria-label={`Фильтровать по тегу ${tag}`}>#{tag}</button>)}</div>}</article>;
    })}</div></section>;
}

function OrderField({ value = 0 }: { value?: number }) { return <label className="field">Порядок<input name="position" type="number" step="1" min="0" max="1000000" required defaultValue={value}/></label>; }
function FormActions({ cancel }: { cancel: () => void }) { return <div className="modal-buttons"><button type="button" className="secondary-button" onClick={cancel}>Отмена</button><button className="primary-button" type="submit">Сохранить</button></div>; }
type EditorProps = { departments: Department[]; busy: boolean; run: Run; cancel: () => void };
function FolderEditor({ editor, departments, busy, run, cancel }: EditorProps & { editor: Extract<Editor,{kind:'folder'}> }) {
  const folder = editor.folder;
  function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault(); const f = new FormData(e.currentTarget); const scope = text(f,'department');
    if (!scope) return;
    const department = scope === 'global' ? null : scope;
    if (folder && folder.department !== department && !window.confirm(`Вся папка «${folder.name}» и её материалы станут доступны: ${audience(department,departments)}. Продолжить?`)) return;
    void run(() => api(endpoint('folders',folder?.id), folderPayload({ name:text(f,'name'), department, position:Number(f.get('position')) },folder)), 'Папка сохранена.');
  }
  return <form onSubmit={submit}><fieldset disabled={busy} className={styles.form}><label className="field">Название папки<input name="name" autoFocus required maxLength={120} defaultValue={folder?.name ?? ''}/></label>
    <label className="field">Кому доступна папка<select name="department" required defaultValue={editor.scope}><option value="" disabled>Выберите область</option><option value="global">Вся организация</option>{departments.map(d => <option key={d.channel} value={d.channel}>{d.name}</option>)}</select></label>
    <p className={styles.hint}>Все материалы внутри наследуют доступ папки.</p><OrderField value={folder?.position}/><FormActions cancel={cancel}/></fieldset></form>;
}
function ItemEditor({ editor, library, departments, busy, run, cancel }: EditorProps & { editor: Extract<Editor,{kind:'item'}>; library: Library }) {
  const item = editor.item;
  // Keep the labels and their revisions from the same catalog the editor opened.
  const [folders] = useState(() => library.folders);
  const [folderId, setFolderId] = useState(editor.folderId);
  const [title, setTitle] = useState(item?.title ?? '');
  const [kind, setKind] = useState<'file'|'link'>(item?.file ? 'file' : 'link');
  const selected = folders.find(f => f.id === folderId);
  const types = useId();
  function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault(); if (!selected) return;
    const f = new FormData(e.currentTarget);
    if (item && folders.find(p => p.id === item.folderId)?.department !== selected.department && !window.confirm(`Материал станет доступен: ${audience(selected.department,departments)}. Продолжить?`)) return;
    void run(async () => {
      const fields = { title:title.trim(),description:text(f,'description'),type:text(f,'type') || (kind === 'file' ? 'Файл' : 'Ссылка'),tags:parseTags(text(f,'tags')),position:Number(f.get('position')) };
      if (!fields.title) throw new Error('Введите название материала.');
      const upload = f.get('file');
      const source = kind === 'link' ? {url:text(f,'url')} : upload instanceof File && upload.name ? {file:upload} : item?.file ? {fileId:item.file.id} : null;
      if (!source) throw new Error('Выберите файл для загрузки.');
      await publishItem(fields,source,{folder:selected,item},{stage,post:api});
    }, 'Материал сохранён.');
  }
  return <form onSubmit={submit}><fieldset disabled={busy} className={styles.form}>
    <label className="field">Название материала<input autoFocus name="title" required maxLength={180} value={title} onChange={e => setTitle(e.target.value)}/></label>
    <label className="field">Папка<select required name="folder" value={folderId} onChange={e => setFolderId(e.target.value)}><option value="" disabled>Выберите папку</option>{folders.map(f => <option key={f.id} value={f.id}>{f.name} — {audience(f.department,departments)}</option>)}</select></label>
    {selected && <p className={styles.hint}>Кому доступен материал: <strong>{audience(selected.department,departments)}</strong></p>}
    <div className={styles.formRow}><label className="field">Формат<select value={kind} onChange={e => setKind(e.target.value as 'file'|'link')}><option value="link">Ссылка</option><option value="file">Файл</option></select></label>
      <label className="field">Тип материала<input name="type" list={types} maxLength={60} placeholder="Например, инструкция" defaultValue={item?.type ?? ''}/><datalist id={types}>{choices(['Инструкция','Шаблон','График',...library.items.map(i => i.type)]).map(v => <option key={v} value={v}/>)}</datalist></label></div>
    {kind === 'link' ? <label className="field">Адрес ссылки<input name="url" type="url" required maxLength={2048} defaultValue={item?.url ?? ''} placeholder="https://…"/></label> :
      <label className="field">{item?.file ? `Заменить файл (сейчас ${item.file.name})` : 'Файл до 10 МиБ'}<input name="file" type="file" required={!item?.file} onChange={e => { if (!title.trim() && e.target.files?.[0]) setTitle(e.target.files[0].name); }}/></label>}
    <label className="field">Описание<textarea name="description" rows={3} maxLength={2000} defaultValue={item?.description ?? ''}/></label>
    <div className={styles.formRow}><label className="field">Теги через запятую<input name="tags" maxLength={504} defaultValue={item?.tags.join(', ') ?? ''} placeholder="выплаты, квартал"/></label><OrderField value={item?.position}/></div>
    <FormActions cancel={cancel}/></fieldset></form>;
}
