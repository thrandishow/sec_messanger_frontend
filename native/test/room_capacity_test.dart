import 'package:flutter_test/flutter_test.dart';

import 'stream_test.dart' show SocketFixture;
import 'workspace_fixture.dart';

void main() {
  testWidgets(
    'background subscriptions load sidebar history, room topics remain visible, expired sessions cannot open a typed DM',
    (tester) async {
      final api = SocketFixture(), chat = api.asUser();
      api.history = {
        'messages': [msg(4)],
        'nextBefore': null,
      };
      await chat.start();
      api.socket.receive({'type': 'ready', 'nickname': 'alice'});
      await tester.pump();
      try {
        await tester.pump(const Duration(milliseconds: 350));
        api.socket.receive({
          'type': 'join',
          'nickname': 'alice',
          'channel': '#team',
        });
        await tester.pump();
        expect(chat.threads['#team']!.latest?['id'], 4);
        api.onUnauthorized!();
        chat.open('new_peer');
        expect(chat.active, isNull);
        expect(chat.threads, isEmpty);
      } finally {
        chat.dispose();
      }
    },
  );

  testWidgets(
    'a failed background JOIN cannot cancel a queued message; closed DMs ignore catalog and old echoes',
    (tester) async {
      final api = SocketFixture(), chat = api.asUser();
      api.directory['conversations'] = ['bob'];
      await chat.start();
      api.socket.receive({'type': 'ready', 'nickname': 'alice'});
      await tester.pump();
      Future<void> tick() => tester.pump(const Duration(milliseconds: 350));
      try {
        await tick();
        expect(api.socket.sent.single['type'], 'join');
        chat.open('bob');
        final t = chat.threads['bob']!;
        t.draft = 'Привет';
        chat.send(t, t.draft);
        await tester.pump();
        expect(api.socket.sent, hasLength(1));
        api.socket.receive({'type': 'error', 'code': 'BROKER_ROOM_FULL'});
        await tick();
        expect(api.socket.sent.last['text'], 'Привет');
        expect(chat.busy, isTrue);
        api.socket.receive({
          'type': 'message',
          ...msg(8, target: 'bob', from: 'alice'),
          'text': 'Привет',
        });
        expect(chat.busy, isFalse);
        chat.leave(t);
        await chat.refreshDirectory();
        expect(chat.threads.containsKey('bob'), isFalse);
        api.socket.receive({
          'type': 'message',
          ...msg(8, target: 'bob', from: 'alice'),
          'text': 'Привет',
        });
        api.socket.receive({
          'type': 'message',
          ...msg(7, target: 'alice', from: 'bob'),
        });
        expect(chat.threads.containsKey('bob'), isFalse);
        api.socket.receive({
          'type': 'message',
          ...msg(9, target: 'alice', from: 'bob'),
        });
        expect(chat.threads['bob']!.unread, 1);
      } finally {
        chat.dispose();
      }
    },
  );

  testWidgets(
    'open a visible 21st room without losing other threads or overlapping broker commands',
    (tester) async {
      final api = SocketFixture(), chat = api.asUser();
      final rooms = [
        for (var i = 1; i <= 21; i++)
          {
            'channel': '#room$i',
            'name': 'Комната $i',
            'department': null,
            'kind': 'chat',
            'canWrite': true,
          },
      ];
      api.directory['channels'] = rooms;
      await chat.start();
      api.socket.receive({'type': 'ready', 'nickname': 'alice'});
      await tester.pump();
      try {
        Future<void> tick() => tester.pump(const Duration(milliseconds: 350));
        for (var i = 1; i <= 20; i++) {
          await tick();
          final frames = api.socket.sent;
          expect(frames, hasLength(i));
          expect(frames.last, {'type': 'join', 'channel': '#room$i'});
          // A slow first ACK must not let other JOINs onto this untagged wire.
          if (i == 1) {
            await tick();
            expect(frames, hasLength(1));
          }
          api.socket.receive({
            'type': 'join',
            'channel': '#room$i',
            'nickname': 'alice',
          });
        }
        await tick();
        expect(api.socket.sent, hasLength(20));
        chat.open('#room21');
        await tick();
        expect(api.socket.sent.last['type'], 'part');
        final old = api.socket.sent.last['channel'];
        expect(chat.threads, hasLength(21));
        await tick();
        expect(api.socket.sent, hasLength(21));
        api.socket.receive({
          'type': 'part',
          'channel': old,
          'nickname': 'alice',
        });
        await tick();
        expect(api.socket.sent.last, {'type': 'join', 'channel': '#room21'});
        api.history = {
          'messages': [msg(99, target: '#room21')],
          'nextBefore': null,
        };
        api.socket.receive({
          'type': 'names',
          'channel': '#room21',
          'members': [
            {'nickname': 'alice'},
          ],
        });
        await tester.pump();
        final selected = chat.threads['#room21']!;
        expect(chat.canSend(selected), isTrue);
        expect(selected.messages.single['id'], 99);
        expect(chat.threads[old]!.joined, isFalse);
        chat.send(selected, 'После входа');
        await tick();
        expect(api.socket.sent.last['text'], 'После входа');
        api.socket.receive({
          'type': 'message',
          ...msg(100, target: '#room21', from: 'alice'),
          'text': 'После входа',
        });
        expect(chat.busy, isFalse);
      } finally {
        chat.dispose();
      }
    },
  );
}
