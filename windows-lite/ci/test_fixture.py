"""Exercise the Windows smoke fixture over real, certificate-verified loopback HTTPS."""
import asyncio
import json
import os
from pathlib import Path
import ssl
import sys
import tempfile
import unittest
from urllib.parse import quote

import aiohttp


class FixtureTest(unittest.IsolatedAsyncioTestCase):
    async def test_two_devices_and_self_membership_require_real_sessions(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            child = await asyncio.create_subprocess_exec(
                sys.executable, str(Path(__file__).with_name('fixture.py')),
                env=dict(os.environ, SHIFR_FIXTURE_DIR=tmp))
            try:
                for _ in range(150):
                    if (root / 'shifr-test-port').exists():
                        break
                    await asyncio.sleep(.05)
                base = 'https://127.0.0.1:' + (root / 'shifr-test-port').read_text()
                ca = ssl.create_default_context(cafile=str(root / 'shifr-test-ca.crt'))
                async with aiohttp.ClientSession(connector=aiohttp.TCPConnector(ssl=ca),
                        headers={'Origin': base}) as client:
                    async def login(name):
                        async with client.post(base + '/api/auth/login', json={
                                'nickname': name, 'password': 'fixture-password'}) as resp:
                            self.assertEqual(resp.status, 200, 'a real fixture principal must sign in')
                            self.assertEqual((await resp.json())['user']['nickname'], name)
                            return {'Cookie': 'shifr_session=' + resp.cookies['shifr_session'].value}
                    member = await login('qa_member')
                    me = await client.get(base + '/api/auth/me', headers=member)
                    self.assertEqual((await me.json())['user']['role'], 'member')
                    self.assertEqual((await client.get(base + '/api/admin/users', headers=member)).status, 403)
                    async with client.ws_connect(base + '/ws', headers=member) as first:
                        self.assertEqual((await first.receive_json())['nickname'], 'qa_member')
                        # A directory row alone does not make an employee online. Use
                        # an independent, ordinary account for real JOIN/PART/DM frames.
                        async def send(ws, kind, **fields):
                            await ws.send_json(dict(type=kind, **fields))
                        async def recv(ws, kind):
                            msg = await ws.receive_json(timeout=2)
                            self.assertEqual(msg['type'], kind)
                            return msg
                        await send(first, 'join', channel='#general')
                        await recv(first, 'join')
                        self.assertEqual([u['nickname'] for u in (await recv(first, 'names'))['members']], ['qa_member'])
                        colleague = await login('colleague')
                        async with client.ws_connect(base + '/ws', headers=colleague) as peer:
                            await recv(peer, 'ready')
                            await send(peer, 'join', channel='#general')
                            self.assertEqual((await recv(first, 'join'))['nickname'], 'colleague')
                            await recv(peer, 'join')
                            self.assertEqual(sorted(u['nickname'] for u in (await recv(peer, 'names'))['members']), ['colleague','qa_member'])
                            await send(peer, 'part', channel='#general')
                            self.assertEqual((await recv(first, 'part'))['nickname'], 'colleague')
                            await recv(peer, 'part')
                            await send(peer, 'join', channel='#general')
                            await recv(first, 'join'); await recv(peer, 'join'); await recv(peer, 'names')
                            await send(first, 'message', target='colleague', text='Synthetic direct note')
                            direct = await recv(peer, 'message')
                            self.assertEqual((direct['from'], direct['target'], direct['text']), ('qa_member','colleague','Synthetic direct note'))
                            self.assertEqual(await recv(first, 'message'), direct)
                        self.assertEqual((await recv(first, 'quit'))['nickname'], 'colleague')
                        # The exact hosted helper succeeds only when its own WSS
                        # receives the DM, not when the sender sees a local echo.
                        helper = await asyncio.create_subprocess_exec(sys.executable,
                            str(Path(__file__).with_name('session_peer.py')), 'participant',
                            env=dict(os.environ, SHIFR_FIXTURE_DIR=tmp))
                        try:
                            self.assertEqual((await recv(first, 'join'))['nickname'], 'colleague')
                            await send(first, 'message', target='colleague', text='Member to online colleague')
                            await recv(first, 'message')
                            self.assertEqual(await asyncio.wait_for(helper.wait(), 5), 0)
                            self.assertEqual((await recv(first, 'quit'))['nickname'], 'colleague')
                        finally:
                            if helper.returncode is None:
                                helper.kill()
                                await helper.wait()
                        second = await login('qa_member')
                        self.assertNotEqual(second, member)
                        with self.assertRaises(aiohttp.WSServerHandshakeError) as duplicate:
                            await client.ws_connect(base + '/ws', headers=second)
                        self.assertEqual(duplicate.exception.status, 409)
                        self.assertEqual((await client.get(base + '/api/resources', headers=second)).status, 200)
                        self.assertEqual((await client.post(base + '/api/auth/logout', headers=second)).status, 200)
                        self.assertEqual((await client.get(base + '/api/auth/me', headers=second)).status, 401)
                        await first.send_json({'type':'ping'})
                        self.assertEqual((await first.receive_json(timeout=1))['type'], 'pong')
                        second = await login('qa_member')
                        admin = await login('qa_user')
                        # Observe and acknowledge the WSS close while the independent
                        # membership POST is pending, before TLS teardown.
                        async with client.ws_connect(base + '/ws', headers=admin, autoclose=False) as writer:
                            self.assertEqual((await writer.receive_json())['nickname'], 'qa_user')
                            (root/'hold-self-edit-ack').touch()
                            edit=asyncio.create_task(client.post(base + '/api/admin/departments', headers=admin,
                                json={'name':'Проект','channel':'#project','members':['qa-id']}))
                            try:
                                self.assertEqual((await writer.receive(timeout=2)).type, aiohttp.WSMsgType.CLOSE)
                                await writer.close()
                                self.assertEqual((await client.get(base + '/api/auth/me', headers=admin)).status,401)
                                # Determine ordering, rather than assuming a short HTTP delay
                                # is evidence the writer was revoked before its save reply.
                                self.assertFalse(edit.done(), 'ack arrived before the revoked writer released it')
                                self.assertTrue((root/'self-edit-committed').exists(), 'committed self-edit must be observable before HTTP acknowledgement')
                            finally:
                                (root/'release-self-edit-ack').touch()
                                response=await asyncio.wait_for(edit,3)
                            self.assertEqual(response.status, 200)
                        self.assertEqual((await client.get(base + '/api/auth/me', headers=admin)).status, 401)
                        fresh = await login('qa_user')
                        self.assertNotEqual(fresh, admin)
                        roster = await client.get(base + '/api/admin/users', headers=fresh)
                        user = next(u for u in (await roster.json())['users'] if u['nickname'] == 'qa_user')
                        self.assertEqual(user['departments'], ['#project'])
                        self.assertEqual((await client.get(base + '/api/auth/me', headers=second)).status, 200)
                        mode = root / 'room-directory-mode'
                        mode.write_text('omit', encoding='ascii')
                        room = {'name':'Обсуждения','channel':'#discuss','kind':'chat','department':'#project'}
                        self.assertEqual((await client.post(base + '/api/rooms', headers=fresh, json=room)).status, 201)
                        async def directory():
                            return await client.get(base + '/api/directory', headers=fresh)
                        self.assertNotIn('#discuss', [r['channel'] for r in (await (await directory()).json())['channels']])
                        mode.write_text('error', encoding='ascii')
                        self.assertEqual((await directory()).status, 503)
                        mode.unlink()
                        self.assertIn('#discuss', [r['channel'] for r in (await (await directory()).json())['channels']])
                        self.assertEqual(json.loads((root / 'workspace-ops.json').read_text()).count('room.create'), 1)
                    # Keep an actual first-device socket until the membership change
                    # closes it. The independently signed-in GUI cannot own WSS here.
                    holder = await asyncio.create_subprocess_exec(sys.executable,
                        str(Path(__file__).with_name('session_peer.py')), 'hold-until-revoked',
                        env=dict(os.environ, SHIFR_FIXTURE_DIR=tmp))
                    try:
                        for _ in range(100):
                            if (root/'peer-ready').exists() or holder.returncode is not None: break
                            await asyncio.sleep(.03)
                        self.assertTrue((root/'peer-ready').exists(), 'first device must stay online until revoked')
                        with self.assertRaises(aiohttp.WSServerHandshakeError) as occupied:
                            await client.ws_connect(base+'/ws',headers=second)
                        self.assertEqual(occupied.exception.status,409)
                        self.assertEqual((await client.get(base+'/api/resources',headers=second)).status,200)
                        self.assertEqual((await client.post(base+'/api/admin/users/member-id',headers=fresh,
                            json={'departments':['#ops'],'expectedDepartments':[]})).status,200)
                        self.assertEqual(await asyncio.wait_for(holder.wait(),5), 0)
                        self.assertEqual((await client.get(base+'/api/auth/me',headers=second)).status,401)
                    finally:
                        if holder.returncode is None:
                            holder.kill()
                            await holder.wait()
            finally:
                child.terminate()
                await child.wait()

    async def test_gated_history_and_exact_receipt_log(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env = dict(os.environ, SHIFR_FIXTURE_DIR=tmp, RUNNER_TEMP=tmp)
            child = await asyncio.create_subprocess_exec(
                sys.executable, str(Path(__file__).with_name('fixture.py')), env=env)
            try:
                for _ in range(150):
                    if (root / 'shifr-test-port').exists():
                        break
                    await asyncio.sleep(.05)
                base = 'https://127.0.0.1:' + (root / 'shifr-test-port').read_text()
                ca = ssl.create_default_context(cafile=str(root / 'shifr-test-ca.crt'))
                async with aiohttp.ClientSession(connector=aiohttp.TCPConnector(ssl=ca),
                        headers={'Origin': base}) as client:
                    response = await client.post(base + '/api/messages/read', json={'ids': [42]})
                    self.assertEqual(response.status, 401)
                    response = await client.post(base + '/api/auth/login', json={
                        'nickname': 'qa_user', 'password': 'fixture-password'})
                    self.assertEqual(response.status, 200)
                    client.headers['Cookie'] = 'shifr_session=' + response.cookies['shifr_session'].value
                    catalog = await client.get(base + '/api/resources')
                    self.assertEqual(catalog.status, 200)
                    self.assertEqual((await catalog.json())['folders'][0]['revision'], 1)
                    # A dropped resource hint simulates a disconnected observer; the edit still commits.
                    async with client.ws_connect(base + '/ws') as observer:
                        await observer.receive_json(timeout=2)
                        gate = root / 'hold-resource-hints'
                        gate.touch()
                        folder = {'name':'Приватная полка','department':'#ops','position':1}
                        self.assertEqual((await client.post(base+'/api/resources/folders',json=folder)).status,201)
                        await observer.send_json({'type':'ping'})
                        self.assertEqual((await observer.receive_json(timeout=1))['type'], 'pong')
                        gate.unlink()
                        private = next(f for f in (await (await client.get(base+'/api/resources')).json())['folders'] if f['department']=='#ops')
                        self.assertEqual((await client.post(base+'/api/resources/folders/'+private['id'],json=dict(folder,expectedRevision=1,name='Приватные инструкции'))).status,200)
                        self.assertEqual(await observer.receive_json(timeout=1), {'type':'resources_changed'})
                        member = await client.post(base + '/api/auth/login',json={'nickname':'qa_member','password':'fixture-password'})
                        employee = {'Cookie':'shifr_session='+member.cookies['shifr_session'].value}
                        member_catalog = await (await client.get(base+'/api/resources',headers=employee)).json()
                        self.assertEqual([f['id'] for f in member_catalog['folders']], ['shelf'])
                        # Discarding an unpublished draft does not change any catalog.
                        staged = await client.post(base+'/api/files',params={'scope':'resource-draft','name':'discard.txt'},data=b'discard')
                        draft_id = (await staged.json())['file']['id']
                        self.assertEqual((await client.post(base+'/api/resources/drafts/'+draft_id+'/delete',json={})).status,204)
                        await observer.send_json({'type':'ping'})
                        self.assertEqual(await observer.receive_json(timeout=2), {'type':'pong'})
                    change = {'folderId': 'shelf', 'expectedFolderRevision': 0, 'title': 'Документ',
                              'type': 'Файл', 'tags': [], 'position': 1, 'description': ''}
                    staged = await client.post(base + '/api/files', params={'scope':'resource-draft','name':'proof.txt'},data=b'native-file-check')
                    file = (await staged.json())['file']; change['fileId'] = file['id']
                    self.assertEqual((await client.get(base+'/api/files/'+file['id'])).status,404)
                    self.assertEqual((await client.post(base+'/api/resources/items',json=change)).status,409)
                    change['expectedFolderRevision'] = 1
                    self.assertEqual((await client.post(base+'/api/resources/items',json=change)).status,201)
                    self.assertEqual(await (await client.get(base+'/api/files/'+file['id'])).read(), b'native-file-check')
                    history = asyncio.create_task(client.get(base + '/api/history?target=%23general'))
                    try:
                        await asyncio.sleep(.15)
                        self.assertFalse(history.done(), 'page must wait until the GUI has been minimized')
                    finally:
                        (root / 'release-history').touch()
                        response = await asyncio.wait_for(history, 2)
                    rows = (await response.json())['messages']
                    self.assertEqual([m['id'] for m in rows if m['from'] != 'qa_user'], [1, 42])
                    self.assertGreater(len(rows), 30)
                    self.assertIn('🙂', rows[-1]['text'])
                    for ids in ([42], [1]):
                        response = await client.post(base + '/api/messages/read', json={'ids': ids})
                        self.assertEqual(response.status, 200)
                    self.assertEqual([json.loads(s) for s in (root / 'receipts.jsonl').read_text().splitlines()],
                                     [{'ids': [42]}, {'ids': [1]}])
                    response = await client.post(base + '/api/messages/activity', json={'ids': [1]})
                    self.assertTrue((await response.json())['messages'][0]['readByMe'])
                    response = await client.get(base + '/api/messages/1/activity')
                    self.assertEqual((await response.json())['readers'][0]['nickname'], 'qa_user')
                    # The ordinary OS browser needs no fixture session or application CA.
                    # Both paths are loopback-only witnesses, one per exact selected URL.
                    link_port = int((root / 'browser-port').read_text(encoding='ascii'))
                    browser = f'http://127.0.0.1:{link_port}'
                    async with aiohttp.ClientSession() as anonymous:
                        for suffix, code in [('not-a-guide', 404), ('guide-v1', 200), ('guide-v2', 200)]:
                            opened = await anonymous.get(browser + '/' + suffix)
                            self.assertEqual(opened.status, code)
                            await opened.read()
                    self.assertEqual((root / 'browser-launches').read_text().splitlines(), ['guide-v1', 'guide-v2'])
                    # Run the same independent editor used by the Win32 smoke, not a
                    # parallel mock implementation. Its only inputs are fixture paths.
                    async def peer(action):
                        child = await asyncio.create_subprocess_exec(sys.executable,
                            str(Path(__file__).with_name('session_peer.py')), action, env=env)
                        try:
                            self.assertEqual(await asyncio.wait_for(child.wait(), 4), 0, action)
                        finally:
                            if child.returncode is None:
                                child.kill()
                                await child.wait()
                    conflict, = (await (await client.get(base + '/api/resources')).json())['items']
                    # A second material has its own optimistic revision and link.
                    guide = dict(folderId='shelf',expectedFolderRevision=1,title='Памятка',
                        description='Исходное описание',type='Инструкция',tags=[],position=1,url=browser+'/guide-v1')
                    self.assertEqual((await client.post(base+'/api/resources/items',json=guide)).status,201)
                    for action, expected in [('rename','Памятка — обновлена'), ('change-link','Памятка — обновлена')]:
                        await peer(action)
                        item = next(i for i in (await (await client.get(base+'/api/resources')).json())['items'] if i['id']!=conflict['id'])
                        self.assertEqual(item['title'], expected)
                    self.assertEqual(item['url'], browser+'/guide-v2')
                    await peer('revise')
                    stale = await client.post(base+'/api/resources/items/'+item['id']+'/delete-if-current',json={'expectedRevision':item['revision']})
                    self.assertEqual(stale.status,409)
                    self.assertEqual((await stale.json())['error'],'STALE_RESOURCE')
                    # Server-observed data for the real employee GUI: access to the
                    # public file is independent of WSS; private folder follows grant.
                    await peer('publish-example')
                    public = await (await client.get(base+'/api/resources',headers=employee)).json()
                    handbook, = [i for i in public['items'] if i['title']=='Файл для сотрудников']
                    self.assertEqual(await (await client.get(base+'/api/files/'+handbook['file']['id'],headers=employee)).read(), b'employee-file\x00\xff')
                    self.assertNotIn('Только для смены', [f['name'] for f in public['folders']])
                    # A second admin edits this existing account while the first
                    # client's membership editor lacks a directory hint.
                    creation_password = 'synthetic-reader-only'
                    created = await client.post(base+'/api/admin/users',json={'nickname':'qa_new',
                        'password':creation_password,'role':'moderator','departments':[]})
                    self.assertEqual(created.status,201)
                    public_fields = {'id', 'nickname', 'active', 'role', 'departments'}
                    self.assertEqual(set((await created.json())['user']), public_fields)
                    async def sign_in(password):
                        return await client.post(base+'/api/auth/login',json={'nickname':'qa_new','password':password})
                    self.assertEqual((await sign_in('fixture-password')).status, 401)
                    created_login = await sign_in(creation_password)
                    self.assertEqual(created_login.status, 200, 'a newly created account must use its own credential')
                    self.assertEqual(set((await created_login.json())['user']), public_fields)
                    created_session = {'Cookie':'shifr_session='+created_login.cookies['shifr_session'].value}
                    before = await (await client.get(base+'/api/admin/users')).json()
                    self.assertTrue(all(set(u) == public_fields for u in before['users']))
                    old_id, = [u['id'] for u in before['users'] if u['nickname']=='qa_new']
                    self.assertTrue(old_id.startswith(' ') and old_id.endswith(' ') and '/' in old_id and not old_id.isascii(),
                                    'fixture account ID must exercise exact opaque segments in the hosted GUI')
                    directory_gate = root/'hold-directory-hints'
                    async with client.ws_connect(base + '/ws') as observer:
                        await observer.receive_json(timeout=2)
                        directory_gate.touch()
                        try: await peer('restrict-account')
                        finally: directory_gate.unlink()
                        await observer.send_json({'type':'ping'})
                        self.assertEqual(await observer.receive_json(timeout=2), {'type':'pong'})
                        updated = next(u for u in (await (await client.get(base+'/api/admin/users')).json())['users'] if u['nickname']=='qa_new')
                        self.assertEqual((updated['role'],updated['active'],updated['departments']), ('member',0,[]))
                        self.assertEqual((await client.post(base+'/api/admin/users/'+quote(updated['id'],safe=''),
                            json={'departments':['#ops'],'expectedDepartments':[]})).status,200)
                        self.assertEqual(await observer.receive_json(timeout=2), {'type':'directory_changed'})
                        persisted = next(u for u in (await (await client.get(base+'/api/admin/users')).json())['users'] if u['nickname']=='qa_new')
                        self.assertEqual((persisted['role'],persisted['active'],persisted['departments']), ('member',0,['#ops']))
                        self.assertEqual((await client.get(base+'/api/auth/me', headers=created_session)).status,401)
                        self.assertEqual((await sign_in(creation_password)).status,401)
                        # Status-only reactivation must retain the current role, departments and original credential.
                        enabled = await client.post(base+'/api/admin/users/'+quote(old_id,safe=''),json={'active':True})
                        self.assertEqual(enabled.status,200)
                        renewed_user = await sign_in(creation_password)
                        self.assertEqual(renewed_user.status,200)
                        row = (await renewed_user.json())['user']
                        self.assertEqual((row['id'],row['role'],row['active'],row['departments']), (old_id,'member',1,['#ops']))
                        self.assertEqual((await sign_in('fixture-password')).status,401)
                    await peer('grant')
                    self.assertEqual((await client.get(base+'/api/auth/me',headers=employee)).status,401)
                    renewed = await client.post(base+'/api/auth/login',json={'nickname':'qa_member','password':'fixture-password'})
                    new_employee = {'Cookie':'shifr_session='+renewed.cookies['shifr_session'].value}
                    fresh_catalog = await (await client.get(base+'/api/resources',headers=new_employee)).json()
                    self.assertIn('Только для смены', [f['name'] for f in fresh_catalog['folders']])
                    await peer('revoke')
            finally:
                child.terminate()
                await child.wait()


if __name__ == '__main__':
    unittest.main()
