'use client';
import { useEffect, useState, type FormEvent } from 'react';
import { Download, FileText, Plus } from 'lucide-react';
import { api, ApiError, fileUrl, requestError } from '@/lib/api';
import type { Attachment, Department, Role, User } from '@/lib/protocol';
import { Modal } from './modal';
import { ServerStatus } from './server-status';

const roles: Record<Role, string> = { admin: 'Администратор', moderator: 'Модератор', member: 'Сотрудник' };
const sizeLabel = (size: number) => size < 1024 * 1024 ? `${Math.ceil(size / 1024)} КиБ` : `${(size / 1024 / 1024).toFixed(1)} МиБ`;
export function FileLink({ file }: { file: Attachment }) {
  return <a className="file-link" href={fileUrl(file.id)} download><FileText size={20} /><span>{file.name}<small>{sizeLabel(file.size)}</small></span><Download size={16} /></a>;
}
export { Resources } from './resources';

type Audit = { id: number; time: string; nickname: string | null; action: string; subject: string | null; ip: string };
const actions: Record<string, string> = { 'auth.login': 'Вход', 'auth.login_failed': 'Неудачный вход', 'auth.logout': 'Выход',
  'user.create': 'Создание аккаунта', 'user.update': 'Изменение аккаунта', 'file.upload': 'Загрузка файла',
  'file.download': 'Скачивание файла', 'resource.delete': 'Удаление ресурса', 'department.create': 'Создание отдела', 'department.update': 'Изменение отдела', 'room.create': 'Создание комнаты', 'admin.bootstrap': 'Первый администратор' };
export function Administration({ onClose, onChanged }: { onClose: () => void; onChanged: () => void }) {
  const [tab, setTab] = useState<'users' | 'departments' | 'audit' | 'server'>('users');
  const [users, setUsers] = useState<User[]>([]);
  const [departments, setDepartments] = useState<Department[]>([]);
  const [editingDepartment, setEditingDepartment] = useState<(Department & {originalMembers:string[]}) | null>(null);
  const [editing, setEditing] = useState<User | null>(null);
  const [entries, setEntries] = useState<Audit[]>([]);
  const [before, setBefore] = useState<number | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const [notice, setNotice] = useState('');
  async function refresh() {
    const data = await api<{ users: User[]; departments: Department[] }>('/api/admin/users');
    setUsers(data.users); setDepartments(data.departments);
  }
  async function loadAudit(cursor?: number) {
    const page = await api<{ entries: Audit[]; nextBefore: number | null }>(`/api/admin/audit${cursor ? `?before=${cursor}` : ''}`);
    setEntries(old => cursor ? [...old, ...page.entries] : page.entries); setBefore(page.nextBefore);
  }
  useEffect(() => { setBusy(true); refresh().catch(e => setError(requestError(e))).finally(() => setBusy(false)); }, []);
  async function run(operation: () => Promise<void>) {
    setBusy(true); setError(''); setNotice('');
    try { await operation(); } catch (e) {
      if (e instanceof ApiError && e.code === 'STALE_MEMBERSHIP') {
        setEditing(null); setEditingDepartment(null);
        try { await refresh(); } catch (refreshError) { setError(requestError(refreshError)); return; }
      }
      setError(requestError(e));
    } finally { setBusy(false); }
  }
  function submitUser(e: FormEvent<HTMLFormElement>) {
    e.preventDefault(); const form = e.currentTarget; const data = new FormData(form);
    const body = { role: String(data.get('role')), departments: data.getAll('departments').map(String),
      ...(editing ? { expectedDepartments:editing.departments, active: data.get('active') === 'on', ...(data.get('password') ? { password: String(data.get('password')) } : {}) }
        : { nickname: String(data.get('nickname')), password: String(data.get('password')) }) };
    void run(async () => { await api(editing ? `/api/admin/users/${editing.id}` : '/api/admin/users', body);
      setEditing(null); form.reset(); await refresh(); onChanged(); setNotice('Аккаунт сохранён. Изменённый пользователь должен войти заново.'); });
  }
  function submitDepartment(e: FormEvent<HTMLFormElement>) {
    e.preventDefault(); const form = e.currentTarget; const data = new FormData(form);
    const name=String(data.get('name')).trim(), members=data.getAll('members').map(String);
    void run(async () => {
      if (editingDepartment) await api(`/api/admin/departments/${encodeURIComponent(editingDepartment.channel)}`, { name, members, expectedMembers:editingDepartment.originalMembers });
      else await api('/api/admin/departments', { name, members, channel: `#${String(data.get('channel')).replace(/^#/, '')}` });
      setEditingDepartment(null); form.reset(); await refresh(); onChanged(); setNotice('Отдел и состав сотрудников сохранены.');
    });
  }
  return <Modal title="Управление организацией" onClose={onClose}>
    <div className="org-tabs" role="group" aria-label="Раздел администрирования">{(['users', 'departments', 'audit', 'server'] as const).map(t => <button key={t} className={tab === t ? 'selected' : ''} onClick={() => { setTab(t); if (t === 'audit') void run(() => loadAudit()); }}>{({ users: 'Сотрудники', departments: 'Отделы', audit: 'Аудит', server: 'Состояние сервера' })[t]}</button>)}</div>
    {error && <p className="form-error" role="alert">{error}</p>}{notice && <p role="status" className="org-notice">{notice}</p>}
    {tab === 'server' && <ServerStatus />}
    {tab === 'users' && <>
      <h3>{editing ? `Изменить ${editing.nickname}` : 'Создать аккаунт'}</h3>
      <form onSubmit={submitUser} key={editing?.id ?? 'new'}>
        <fieldset disabled={busy} className="org-fields">
          {!editing && <label className="field">Ник<input name="nickname" pattern="[a-zA-Z][a-zA-Z0-9_]{2,23}" required autoComplete="off" /></label>}
          <label className="field">{editing ? 'Новый пароль (оставьте пустым, чтобы сохранить)' : 'Пароль'}<input name="password" type="password" minLength={12} maxLength={128} required={!editing} autoComplete="new-password" /></label>
          <label className="field">Роль<select name="role" defaultValue={editing?.role ?? 'member'}>{Object.entries(roles).map(([value, label]) => <option value={value} key={value}>{label}</option>)}</select></label>
          <fieldset className="membership-set"><legend>Отделы сотрудника</legend><p>Можно выбрать несколько или оставить без отдела.</p>
            {departments.map(d => <label key={d.channel} className="org-checkbox"><input type="checkbox" name="departments" value={d.channel} defaultChecked={editing?.departments?.includes(d.channel) ?? false} /> {d.name}</label>)}
            {!departments.length && <small>Сначала создайте отдел во вкладке «Отделы».</small>}
          </fieldset>
          {editing && <label className="org-checkbox"><input name="active" type="checkbox" defaultChecked={Boolean(editing.active)} /> Аккаунт активен</label>}
          <div className="modal-buttons">{editing && <button type="button" className="secondary-button" onClick={() => setEditing(null)}>Отмена</button>}<button className="primary-button" type="submit"><Plus size={16} />{editing ? 'Сохранить' : 'Создать аккаунт'}</button></div>
        </fieldset>
      </form>
      <h3>Сотрудники · {users.length}</h3><div className="org-user-list">{users.map(u => <button className="org-user" key={u.id} disabled={busy} onClick={() => { setEditing(u); setNotice(''); }}><strong>{u.nickname}</strong><span>{roles[u.role]} · {departments.filter(d => u.departments?.includes(d.channel)).map(d => d.name).join(', ') || 'Без отдела'}{!u.active ? ' · Заблокирован' : ''}</span><small>Изменить</small></button>)}</div>
    </>}
    {tab === 'departments' && <>
      <p className="modal-description">Сотрудник видит чаты, каналы и ресурсы всех своих отделов. Снятие отметки закрывает доступ к этому отделу.</p>
      <h3>{editingDepartment ? `Изменить отдел: ${editingDepartment.name}` : 'Создать отдел'}</h3>
      <form onSubmit={submitDepartment} key={editingDepartment?.channel ?? 'new-department'}><fieldset disabled={busy} className="org-fields">
        <label className="field">Название отдела<input name="name" maxLength={80} defaultValue={editingDepartment?.name ?? ''} required /></label>
        {!editingDepartment && <label className="field">Адрес основного чата<input name="channel" pattern="[a-z0-9][a-z0-9_\-]{0,47}" maxLength={48} required placeholder="accounting" /></label>}
        <fieldset className="membership-set"><legend>Сотрудники отдела</legend>
          {users.map(u => <label key={u.id} className="org-checkbox"><input name="members" type="checkbox" value={u.id} defaultChecked={editingDepartment?.originalMembers.includes(u.id) ?? false} /> {u.nickname}{!u.active && ' · заблокирован'}</label>)}
        </fieldset><div className="modal-buttons">{editingDepartment && <button type="button" className="secondary-button" onClick={() => setEditingDepartment(null)}>Отмена</button>}
          <button type="submit" className="primary-button">{editingDepartment ? 'Сохранить отдел' : 'Создать отдел'}</button></div>
      </fieldset></form>
      <h3>Отделы · {departments.length}</h3><div className="org-user-list">{departments.map(d => <button key={d.channel} className="org-user" disabled={busy} onClick={() => {setEditingDepartment({...d,originalMembers:users.filter(u=>u.departments.includes(d.channel)).map(u=>u.id)});setNotice('');}}><strong>{d.name}</strong><span>{d.channel}</span><small>Изменить</small></button>)}</div>
    </>}
    {tab === 'audit' && <><p className="modal-description">Входы, операции с аккаунтами и документами. Пароли и тексты сообщений сюда не записываются.</p><button className="secondary-button" disabled={busy} onClick={() => run(() => loadAudit())}>Обновить журнал</button><div className="audit-list">{entries.map(a => <article key={a.id}><strong>{actions[a.action] ?? a.action}</strong><time>{new Date(a.time).toLocaleString('ru-RU')}</time><p>{a.nickname ?? 'Неавторизован'} · {a.ip}</p><code>{a.subject}</code></article>)}</div>{!busy && !entries.length && <p>Журнал пока пуст.</p>}{before && <button className="secondary-button" disabled={busy} onClick={() => run(() => loadAudit(before))}>Более ранние события</button>}</>}
    {busy && <p role="status">Выполняем запрос…</p>}
  </Modal>;
}
