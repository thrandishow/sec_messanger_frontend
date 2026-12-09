"""A second, normally authenticated client of the private Windows smoke fixture."""
import argparse
import asyncio
import os
import ssl
from contextlib import asynccontextmanager
from pathlib import Path
from urllib.parse import quote

import aiohttp


@asynccontextmanager
async def session(root, nickname, *, expect_revoked=False):
    port = int((root / 'shifr-test-port').read_text(encoding='ascii'))
    base = f'https://127.0.0.1:{port}'
    ca = ssl.create_default_context(cafile=str(root / 'shifr-test-ca.crt'))
    async with aiohttp.ClientSession(connector=aiohttp.TCPConnector(ssl=ca),
                                     headers={'Origin': base}) as client:
        async with client.post(base + '/api/auth/login', json={
                'nickname': nickname, 'password': 'fixture-password'}) as login:
            login.raise_for_status()
            assert (await login.json())['user']['nickname'] == nickname
            client.headers['Cookie'] = 'shifr_session=' + login.cookies['shifr_session'].value
        try:
            yield client, base
        finally:
            if not expect_revoked:
                async with client.post(base + '/api/auth/logout', json={}) as logout:
                    logout.raise_for_status()
            async with client.get(base + '/api/auth/me') as signed_out:
                assert signed_out.status == 401


async def hold(root, expect_revoked):
    async with session(root, 'qa_member', expect_revoked=expect_revoked) as (client, base):
        async with client.ws_connect(base + '/ws') as socket:
            assert (await socket.receive_json(timeout=3))['nickname'] == 'qa_member'
            (root / 'peer-ready').touch()
            if expect_revoked:
                assert (await socket.receive(timeout=120)).type == aiohttp.WSMsgType.CLOSE
                return  # session() independently requires GET /api/auth/me to return 401.
            for _ in range(1200):
                if (root / 'release-peer').exists():
                    break
                await asyncio.sleep(.1)
            else:
                raise TimeoutError('no release from the GUI smoke')
            await socket.send_json({'type':'ping'})
            assert (await socket.receive_json(timeout=3))['type'] == 'pong', 'first device lost WSS'


async def participant(root):
    async with session(root, 'colleague') as (client, base):
        async with client.ws_connect(base + '/ws') as socket:
            assert (await socket.receive_json(timeout=3))['nickname'] == 'colleague'
            await socket.send_json({'type':'join','channel':'#general'})
            async def delivered():
                async for msg in socket:
                    frame = msg.json()
                    if frame['type'] == 'message':
                        assert (frame['from'], frame['target'], frame['text']) == (
                            'qa_member', 'colleague', 'Member to online colleague')
                        return
                raise RuntimeError('socket closed before the selected employee received the DM')
            await asyncio.wait_for(delivered(), 60)


async def publish_example(root):
    """Publish through the normal admin API before the employee signs in."""
    async with session(root, 'qa_user') as (client, base):
        async with client.get(base + '/api/resources') as res:
            res.raise_for_status()
            catalog = await res.json()
        shelf, = [f for f in catalog['folders'] if f['name'] == 'Справочник' and f['department'] is None]
        async with client.post(base + '/api/resources/folders', json={
                'name': 'Только для смены', 'department': '#ops', 'position': 1}) as res:
            res.raise_for_status()
        async with client.post(base + '/api/files', params={'scope':'resource-draft','name':'employee.bin'},
                               data=b'employee-file\x00\xff') as res:
            res.raise_for_status()
            draft = (await res.json())['file']
        async with client.post(base + '/api/resources/items', json={
                'title':'Файл для сотрудников','description':'Для всех сотрудников','type':'Документ',
                'tags':[], 'position':0, 'fileId':draft['id'],'folderId':shelf['id'],
                'expectedFolderRevision':shelf['revision']}) as res:
            res.raise_for_status()


async def edit(root, action):
    async with session(root, 'qa_user') as (client, base):
        async def get(path):
            async with client.get(base + path) as res:
                res.raise_for_status()
                return await res.json()

        if action == 'restrict-account':
            roster = await get('/api/admin/users')
            edited, = [u for u in roster['users'] if u['nickname'] == 'qa_new']
            assert edited['role'] == 'moderator' and edited['active']
            path = '/api/admin/users/' + quote(edited['id'], safe='')
            body = {'role':'member', 'active':False}
        elif action in ('grant', 'revoke'):
            roster = await get('/api/admin/users')
            member, = [u for u in roster['users'] if u['nickname'] == 'qa_member']
            path = '/api/admin/users/' + quote(member['id'], safe='')
            old = member['departments']
            assert old == ([] if action == 'grant' else ['#ops'])
            body = {'departments': ['#ops'] if action == 'grant' else [], 'expectedDepartments': old}
        else:
            lib = await get('/api/resources')
            item, = [it for it in lib['items'] if it['title'] in ('Памятка', 'Памятка — обновлена')]
            parent, = [f for f in lib['folders'] if f['id'] == item['folderId']]
            path = '/api/resources/items/' + quote(item['id'], safe='')
            body = {k: item[k] for k in ('folderId', 'title', 'description', 'tags', 'type', 'position')}
            body.update(expectedRevision=item['revision'], expectedFolderRevision=parent['revision'])
            if item.get('file'):
                body['fileId'] = item['file']['id']
            else:
                body['url'] = item['url']
            if action == 'rename':
                body['title'] = 'Памятка — обновлена'
            elif action == 'change-link':
                port = int((root / 'browser-port').read_text(encoding='ascii'))
                assert body['url'] == f'http://127.0.0.1:{port}/guide-v1'
                body['url'] = f'http://127.0.0.1:{port}/guide-v2'
            else:
                body['description'] = 'Новая редакция документа'
        async with client.post(base + path, json=body) as res:
            res.raise_for_status()


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('action', nargs='?', default='hold',
                        choices=('hold', 'hold-until-revoked', 'participant', 'publish-example', 'restrict-account',
                                 'grant', 'revoke', 'rename', 'change-link', 'revise'))
    action = parser.parse_args().action
    root = Path(os.environ['SHIFR_FIXTURE_DIR'])
    if action in ('hold', 'hold-until-revoked'):
        asyncio.run(hold(root, action == 'hold-until-revoked'))
    elif action == 'participant':
        asyncio.run(participant(root))
    elif action == 'publish-example':
        asyncio.run(publish_example(root))
    else:
        asyncio.run(edit(root, action))
