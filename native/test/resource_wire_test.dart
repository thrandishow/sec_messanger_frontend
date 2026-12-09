import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shifr_client/api.dart';
import 'package:shifr_client/resource_data.dart';

import 'workspace_fixture.dart';

void main() {
  test(
    'saving a picked document stages privately and publishes only its file id',
    () async {
      final api = WorkspaceFixture();
      addTearDown(api.close);
      await ResourceApi(api).saveItem(
        null,
        {
          'folderId': 'folder',
          'expectedFolderRevision': 9,
          'title': 'Руководство',
          'description': '',
          'type': 'Файл',
          'tags': [],
          'position': 2,
        },
        picked: ('guide.pdf', Uint8List.fromList([42])),
      );
      expect(api.uploads, ['resource-draft']);
      expect(api.posts.single.path, '/api/resources/items');
      expect(api.posts.single.body, {
        'folderId': 'folder',
        'expectedFolderRevision': 9,
        'title': 'Руководство',
        'description': '',
        'type': 'Файл',
        'tags': [],
        'position': 2,
        'fileId': 'draft-id',
      });
    },
  );
  test(
    'missing or malformed preconditions block every publication before staging',
    () async {
      final api = WorkspaceFixture(), repo = ResourceApi(api);
      addTearDown(api.close);
      final picked = ('guide.pdf', Uint8List.fromList([42]));
      final refreshRequired = throwsA(
        isA<ClientError>().having(
          (e) => e.message,
          'refresh prompt',
          contains('Обновите каталог'),
        ),
      );
      for (final bad in [null, 0, -1, 1.0, '1', true]) {
        final original = {'expectedRevision': ?bad};
        final destination = {'expectedFolderRevision': ?bad};
        await expectLater(repo.saveFolder('folder', original), refreshRequired);
        await expectLater(
          repo.saveItem('doc', {
            'folderId': 'folder',
            'expectedFolderRevision': 8,
            ...original,
          }, picked: picked),
          refreshRequired,
        );
        for (final id in [null, 'doc']) {
          await expectLater(
            repo.saveItem(id, {
              'folderId': 'folder',
              if (id != null) 'expectedRevision': 12,
              ...destination,
            }, picked: picked),
            refreshRequired,
          );
        }
      }
      await expectLater(
        repo.saveItem(null, {'expectedFolderRevision': 8}, picked: picked),
        refreshRequired,
      );
      expect(api.uploads, isEmpty);
      expect(api.posts, isEmpty);
      expect(
        api.gets,
        isEmpty,
        reason: 'never fetch a replacement precondition',
      );
    },
  );

  test('a stale file replacement cleans only its private draft and propagates the original conflict', () async {
    final api = WorkspaceFixture();
    addTearDown(api.close);
    const stale = ClientError('Conflict', 409, 'STALE_RESOURCE');
    api.onPost = (path, _) {
      if (path == '/api/resources/items/doc') throw stale;
      throw const ClientError('Draft cleanup unavailable', 503);
    };
    await expectLater(
      ResourceApi(api).saveItem(
        'doc',
        {
          'folderId': 'dest',
          'expectedRevision': 2,
          'expectedFolderRevision': 3,
          'url': 'https://example.invalid/previous',
        },
        picked: ('replacement.pdf', Uint8List.fromList([42])),
      ),
      throwsA(same(stale)),
    );
    expect(api.uploads, ['resource-draft']);
    expect(api.posts.map((call) => call.path), [
      '/api/resources/items/doc',
      '/api/resources/drafts/draft-id/delete',
    ]);
    expect(api.posts.first.body, {
      'folderId': 'dest',
      'expectedRevision': 2,
      'expectedFolderRevision': 3,
      'fileId': 'draft-id',
    });
    expect(api.posts.last.body, isEmpty);
  });

  test('rejects unsafe resource links even when provided by a catalog', () {
    for (final url in [
      'javascript:alert(1)',
      'file:///Users/example',
      'https://person@example.invalid/',
      'https://foo\\@example.invalid',
      'https://',
      'https://%61.example.invalid/',
      'https://example.invalid/a\u0001b',
      'https://example.invalid/${'a' * 2048}',
    ]) {
      expect(resourceLink(url), isNull, reason: url);
    }
    expect(
      resourceLink('http://intranet.invalid/guide')?.host,
      'intranet.invalid',
    );
  });
}
