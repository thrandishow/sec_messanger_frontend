"""Exercise the Windows smoke fixture over real, certificate-verified loopback HTTPS."""
import asyncio
import json
import os
from pathlib import Path
import ssl
import sys
import tempfile
import unittest

import aiohttp


class FixtureTest(unittest.IsolatedAsyncioTestCase):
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
            finally:
                child.terminate()
                await child.wait()


if __name__ == '__main__':
    unittest.main()
