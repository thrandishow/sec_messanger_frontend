"""Synthetic, stateful workspace routes behind the fixture's HTTPS session check."""
import hashlib
import secrets
from urllib.parse import unquote
from typing import Any
from aiohttp import web


class Workspace:
    def __init__(self):
        # Keep the first roster row editable without changing the admin doing the edit.
        self.users: list[dict[str, Any]] = [
            dict(id=uid, nickname=name, role=role, active=1, departments=[])
            for uid, name, role in [('member-id', 'qa_member', 'member'), ('qa-id', 'qa_user', 'admin'),
                                    ('colleague-id', 'colleague', 'member')]]
        self._credentials = {}  # Private to this process; never part of a public user row or log.
        for user in self.users:
            self.set_password(user['id'], 'fixture-password')
        self.departments = [dict(channel='#ops', name='Смена')]
        self.rooms = [dict(channel='#general', name='Общий чат', kind='chat', department=None, canWrite=True)]
        self.folders: list[dict[str, Any]] = [dict(id='shelf', revision=1, position=0, department=None, name='Справочник')]
        self.items, self.drafts, self.files = [], {}, {}
        self.events = []  # Operation names only, never request bodies, passwords or filesystem paths.

    @staticmethod
    def _verifier(salt, password):
        return hashlib.pbkdf2_hmac('sha256', password.encode('utf-8'), salt, 100_000)

    def set_password(self, uid, password):
        salt = secrets.token_bytes(16)
        self._credentials[uid] = (salt, self._verifier(salt, password))

    def credential_revision(self, uid):
        return self._credentials[uid][0]  # Fresh on each successful password write.

    def accepts_password(self, uid, candidate):
        salt, expected = self._credentials[uid]
        return isinstance(candidate, str) and secrets.compare_digest(expected, self._verifier(salt, candidate))

    async def route(self, req, user):
        reply = web.json_response
        p, method = req.path, req.method
        def visible(department):
            return department is None or user['role'] == 'admin' or department in user['departments']
        parts = [unquote(part) for part in req.rel_url.raw_path.split('/')]
        if p == '/api/directory':
            return reply(dict(channels=[r for r in self.rooms if visible(r['department'])],
                              departments=[d for d in self.departments if visible(d['channel'])],
                              users=[dict(nickname='colleague')]))
        if p == '/api/admin/audit':
            older = req.query.get('before') == '51'
            return reply(dict(entries=[dict(id=50 if older else 51,time='2026-11-19T10:00:00Z',nickname='qa_user',
                action='room.create' if older else 'auth.login',subject='Старое событие' if older else 'Новое событие',ip='127.0.0.1')],nextBefore=None if older else 51))
        if p == '/api/admin/users' and method == 'GET':
            return reply(dict(users=self.users, departments=self.departments))
        if p == '/api/resources' and method == 'GET':
            folders = [f for f in self.folders if visible(f['department'])]
            ids = {f['id'] for f in folders}
            return reply(dict(folders=folders, items=[i for i in self.items if i['folderId'] in ids]))
        if p.startswith('/api/files/') and method == 'GET':
            if len(parts) != 4: raise web.HTTPNotFound()
            fid = parts[3]
            parent_ids = {f['id'] for f in self.folders if visible(f['department'])}
            if fid in self.files and any(i['folderId'] in parent_ids and (i.get('file') or {}).get('id') == fid for i in self.items):
                self.events.append('file.download')
                return web.Response(body=self.files[fid],content_type='application/octet-stream')
            raise web.HTTPNotFound()
        if p == '/api/files' and method == 'POST':
            assert req.query['scope']=='resource-draft' and sorted(req.query.keys()) == ['name', 'scope']
            data = await req.read(); assert data
            fid = 'draft_' + str(len(self.events)) + '.v1'; f=dict(id=fid,name=req.query['name'],size=len(data))
            self.drafts[fid] = (f,data); self.events.append('draft.stage')
            return reply(dict(file=f),status=201)
        if method != 'POST' or not p.startswith(('/api/admin/','/api/resources/', '/api/rooms')):
            return None
        b=await req.json(); id=parts[4] if len(parts)>4 else None
        if p.startswith('/api/resources/drafts/') and p.endswith('/delete'):
            self.drafts.pop(id,None); return web.Response(status=204)
        if p == '/api/rooms':
            assert b['department'] in [None]+[d['channel'] for d in self.departments] and b['kind'] in ('chat','channel')
            self.rooms.append(dict(**b,canWrite=True)); self.events.append('room.create'); return reply({},status=201)
        if p.startswith('/api/admin/departments'):
            if id is None:
                target=dict(channel=b['channel'],name=b['name']); self.departments.append(target)
            else:
                target=next(d for d in self.departments if d['channel']==id)
                if (not b or set(b) - {'name','members','expectedMembers'} or
                        ('members' in b) != ('expectedMembers' in b)):
                    return reply({'error':'INVALID_INPUT'},status=400)
                if 'members' in b:
                    original=[u['id'] for u in self.users if id in u['departments']]
                    if sorted(original)!=sorted(b['expectedMembers']): return reply({'error':'STALE_MEMBERSHIP'},status=409)
                if 'name' in b: target['name']=b['name']
            if 'members' in b:
                channel = target['channel']
                for u in self.users:
                    assigned = u['id'] in b['members']
                    if assigned and channel not in u['departments']:
                        u['departments'].append(channel)
                    elif not assigned and channel in u['departments']:
                        u['departments'] = [d for d in u['departments'] if d != channel]
            self.events.append('department.update' if id else 'department.create'); return reply({})
        if p.startswith('/api/admin/users'):
            if id is None or 'password' in b:
                password = b.get('password')
                if not isinstance(password, str) or not 12 <= len(password.encode('utf-16-le')) // 2 <= 128:
                    return reply({'error':'INVALID_INPUT'}, status=400)
            if id is None:
                # Imported IDs can contain significant whitespace, Unicode and '/'.
                u=dict(id=f' сотрудник/{len(self.users)} ',nickname=b['nickname'],active=1); self.users.append(u)
            else:
                u=next(u for u in self.users if u['id']==id)
                assert ('departments' in b) == ('expectedDepartments' in b)
                if 'departments' in b:
                    current = u['departments']
                    assert isinstance(current, list)
                    if sorted(current) != sorted(b['expectedDepartments']):
                        return reply({'error':'STALE_MEMBERSHIP'},status=409)
                if 'active' in b: u['active'] = int(b['active'])
            for field in ('role', 'departments'):
                if field in b: u[field] = b[field]
            if 'password' in b:
                self.set_password(u['id'], b['password'])
            self.events.append('user.update' if id else 'user.create')
            return reply({'user':u}, status=200 if id else 201)
        if parts[:4] in (['', 'api', 'resources', 'items'], ['', 'api', 'resources', 'folders']):
            is_item=parts[3]=='items'; rows=self.items if is_item else self.folders
            old=next((v for v in rows if v['id']==id),None)
            if id and old is None: raise web.HTTPNotFound()
            if len(parts) > 5:
                # Never accept the unchecked legacy route as proof of this contract.
                if len(parts) != 6 or parts[5] != 'delete-if-current' or old is None:
                    raise web.HTTPNotFound()
                if (set(b) != {'expectedRevision'} or type(b['expectedRevision']) is not int
                        or b['expectedRevision'] <= 0 or b['expectedRevision'] != old['revision']):
                    return reply({'error':'STALE_RESOURCE'},status=409)
                if not is_item and any(i['folderId']==id for i in self.items): return reply({'error':'FOLDER_NOT_EMPTY'},status=409)
                if is_item and old.get('file'): self.files.pop(old['file']['id'], None)
                rows.remove(old);self.events.append(parts[3]+'.delete');return web.Response(status=204)
            if old and b.pop('expectedRevision',None)!=old['revision']: return reply({'error':'STALE_RESOURCE'},status=409)
            if is_item:
                dest=next(v for v in self.folders if v['id']==b['folderId'])
                if b.pop('expectedFolderRevision',None)!=dest['revision']: return reply({'error':'STALE_RESOURCE'},status=409)
                if 'fileId' in b:
                    assert 'url' not in b
                    fid=b.pop('fileId'); existing=old and old.get('file')
                    if fid in self.drafts: b['file'],self.files[fid]=self.drafts.pop(fid)
                    elif existing and existing['id']==fid: b['file']=existing
                    else: raise web.HTTPNotFound()
                b['created_at']=0
            else: assert 'department' in b
            row=dict(**b,id=id or 'row-'+str(len(self.events)),revision=old['revision']+1 if old else 1)
            if old: rows[rows.index(old)]=row
            else: rows.append(row)
            self.events.append(parts[3]+('.edit' if old else '.create'));return reply({},status=200 if old else 201)
        return None
