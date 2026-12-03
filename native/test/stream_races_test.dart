import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shifr_client/api.dart';
import 'package:shifr_client/chat.dart';

import 'stream_test.dart' show SocketFixture;
import 'workspace_fixture.dart';

void main() {
  testWidgets(
    'a reconnect refreshes activity even when the visible rows did not change',
    (tester) async {
      final api = SocketFixture(), chat = api.asUser();
      addTearDown(chat.dispose);
      await chat.refreshDirectory();
      chat.open('#team');
      await tester.pump();
      api.history = {
        'messages': [msg(51)],
        'nextBefore': null,
      };
      await chat.start();
      api.socket.receive({'type': 'ready', 'nickname': 'alice'});
      await tester.pump();
      expect(
        api.posts
            .where((c) => c.path == '/api/messages/activity')
            .map((c) => c.body['ids']),
        [
          [51],
        ],
      );
      // Finish the existing paced broker join loop in virtual time.
      await tester.pump(const Duration(milliseconds: 260));
      await tester.pump(const Duration(milliseconds: 260));
    },
  );
  testWidgets(
    'created room lookup follows a newer WS directory request',
    (tester) async {
      final api = SocketFixture(), chat = api.asUser('moderator');
      addTearDown(chat.dispose);
      await chat.start();
      await chat.refreshDirectory();
      final older = Completer<Json>(), newer = Completer<Json>();
      var n = 0;
      api.onGet = (path, _) => path == '/api/history'
          ? api.history
          : ++n == 1
          ? older.future
          : newer.future;
      final target = await chat.createRoom('#duty', 'Duty', 'chat', '#ops');
      final discovered = chat.discoverCreatedRoom(target);
      await tester.pump();
      api.socket.receive({'type': 'directory_changed'});
      await tester.pump();
      older.complete(api.directory);
      await tester.pump();
      (api.directory['channels'] as List).add({
        'channel': '#duty',
        'name': 'Duty',
        'kind': 'chat',
        'department': '#ops',
        'canWrite': true,
      });
      newer.complete(api.directory);
      expect(await discovered, isTrue);
      expect(chat.rooms.containsKey(target), isTrue);
    },
  );
  testWidgets('late summary cannot mark a hidden or switched thread as read', (
    tester,
  ) async {
    final api = WorkspaceFixture(), chat = api.asUser();
    addTearDown(chat.dispose);
    await chat.refreshDirectory();
    chat.connected = true;
    chat.open('#team');
    final t = chat.threads['#team']!;
    t.merge(msg(42));
    await tester.pump();
    final slow = Completer<Json>();
    api.onPost = (_, _) => slow.future;
    final visible = chat.showViewport(t, {42});
    chat.open('#news');
    chat.open('#team');
    await tester.pump();
    slow.complete({
      'messages': [
        {'id': 42, 'readByMe': false, 'readCount': 0, 'reactions': []},
      ],
    });
    await visible;
    expect(t.activity, isEmpty);
    expect(api.posts.where((c) => c.path.endsWith('/read')), isEmpty);
  });
}
