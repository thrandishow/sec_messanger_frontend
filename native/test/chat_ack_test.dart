import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shifr_client/api.dart';

import 'stream_test.dart' show FixtureSocket, SocketFixture;
import 'workspace_fixture.dart';

class RefusingSocket extends FixtureSocket {
  @override
  void add(dynamic data) => throw StateError('Fixture socket is closing');
}

void main() {
  testWidgets(
    'the full ACK budget starts only after the queued message reaches the wire',
    (tester) async {
      final api = SocketFixture(), chat = api.asUser();
      try {
        await chat.start();
        api.socket.receive({'type': 'ready', 'nickname': 'alice'});
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        final join = api.socket.sent.single;
        expect(join['type'], 'join');
        chat.open('bob');
        final t = chat.threads['bob']!..draft = 'Queued text';
        chat.send(t, t.draft);
        await tester.pump(const Duration(seconds: 10));
        expect(api.socket.sent, [join]);
        api.socket.receive({...join, 'nickname': 'alice'});
        await tester.pump(const Duration(milliseconds: 350));
        expect(api.socket.sent.last, {
          'type': 'message',
          'target': 'bob',
          'text': 'Queued text',
        });
        await tester.pump(const Duration(seconds: 9));
        expect(chat.busy, isTrue);
        expect(chat.connected, isTrue);
        api.socket.receive({
          'type': 'message',
          ...msg(1, target: 'bob', from: 'alice'),
          'text': 'Queued text',
        });
        expect(t.draft, isEmpty);
        expect(chat.busy, isFalse);
      } finally {
        chat.dispose();
      }
    },
  );

  testWidgets('a socket that cannot accept the frame reports not sent', (
    tester,
  ) async {
    final api = SocketFixture(RefusingSocket.new), chat = api.asUser();
    try {
      await chat.start();
      api.socket.receive({'type': 'ready', 'nickname': 'alice'});
      await tester.pump();
      chat.open('bob');
      final t = chat.threads['bob']!..draft = 'Keep draft';
      chat.send(t, t.draft);
      await tester.pump();
      expect(t.draft, 'Keep draft');
      expect(api.socket.sent, isEmpty);
      expect(chat.busy, isFalse);
      expect(chat.notice, contains('не отправлен'));
    } finally {
      chat.dispose();
    }
  });

  testWidgets(
    'no echo fences the old wire before another send and preserves the uncertain draft',
    (tester) async {
      final api = SocketFixture(), chat = api.asUser();
      try {
        await chat.start();
        api.socket.receive({'type': 'ready', 'nickname': 'alice'});
        await tester.pump();
        chat.open('bob');
        final t = chat.threads['bob']!..draft = 'Unknown delivery';
        chat.send(t, t.draft);
        await tester.pump(const Duration(seconds: 12));
        expect(chat.canSend(t), isFalse);
        expect(chat.notice, codes['MESSAGE_TIMEOUT']);
        expect(t.draft, 'Unknown delivery');
        expect(api.socket.frames.isClosed, isTrue);
        await chat.start();
        api.socket.receive({'type': 'ready', 'nickname': 'alice'});
        await tester.pump();
        expect(api.socket.sent, isEmpty);
      } finally {
        chat.dispose();
      }
    },
  );

  testWidgets(
    'an old echo cannot confirm identical new text; its new echo still confirms after history arrives',
    (tester) async {
      final api = SocketFixture(), chat = api.asUser();
      try {
        api.directory['channels'] = [];
        await chat.start();
        api.socket.receive({'type': 'ready', 'nickname': 'alice'});
        await tester.pump();
        chat.open('bob');
        await tester.pump();
        final t = chat.threads['bob']!;
        Json own(int id) => {
          ...msg(id, target: 'bob', from: 'alice'),
          'text': 'OK',
        };
        t.draft = 'OK';
        chat.send(t, t.draft);
        api.socket.receive({'type': 'message', ...own(41)});
        expect(t.draft, isEmpty);
        t.draft = 'OK';
        chat.send(t, t.draft);
        api.socket.receive({'type': 'message', ...own(41)});
        expect(chat.busy, isTrue);
        expect(t.draft, 'OK');
        api.history = {
          'messages': [own(41), own(42)],
          'nextBefore': null,
        };
        await chat.history(t, force: true);
        expect(chat.busy, isTrue);
        api.socket.receive({'type': 'message', ...own(42)});
        expect(chat.busy, isFalse);
        expect(t.draft, isEmpty);
        expect(t.messages.map((m) => m['id']), [41, 42]);
        expect(api.socket.sent, hasLength(2));
      } finally {
        chat.dispose();
      }
    },
  );

  for (final closeFirst in [false, true]) {
    testWidgets(
      'reopening a DM before history returns only acknowledges a newer echo (close before ACK: $closeFirst)',
      (tester) async {
        final api = SocketFixture(), chat = api.asUser();
        final head = Completer<Json>();
        Json echo(int id) => {
          'type': 'message',
          ...msg(id, target: 'bob', from: 'alice'),
          'text': 'OK',
        };
        try {
          api.directory['channels'] = [];
          await chat.start();
          api.socket.receive({'type': 'ready', 'nickname': 'alice'});
          await tester.pump();
          chat.open('bob');
          await tester.pump();
          final first = chat.threads['bob']!..draft = 'OK';
          chat.send(first, first.draft);
          if (closeFirst) chat.leave(first);
          api.socket.receive(echo(41));
          if (!closeFirst) {
            expect(first.draft, isEmpty);
            chat.leave(first);
          }
          expect(chat.busy, isFalse);
          expect(chat.threads.containsKey('bob'), isFalse);
          expect(chat.active, isNull);
          // A replay older than the send must not lower the closed ID.
          api.socket.receive(echo(39));

          api.onGet = (_, _) => head.future;
          chat.open('bob');
          final reopened = chat.threads['bob']!..draft = 'OK';
          expect(reopened.loading, isTrue);
          expect(reopened.messages, isEmpty);
          chat.send(reopened, reopened.draft);
          const command = {'type': 'message', 'target': 'bob', 'text': 'OK'};
          expect(api.socket.sent, [command, command]);
          api.socket.receive(echo(41));
          expect(reopened.draft, 'OK', reason: 'duplicate from the closed DM');
          expect(chat.busy, isTrue);
          api.socket.receive(echo(42));
          expect(reopened.draft, isEmpty);
          expect(chat.busy, isFalse);

          head.complete({
            'messages': [echo(41), echo(42)],
            'nextBefore': 41,
          });
          await tester.pump();
          expect(reopened.before, 41);
          expect(chat.active, 'bob');
        } finally {
          chat.dispose();
        }
      },
    );
  }

  testWidgets(
    'late own echo does not hide an unread DM or acknowledge its next reply',
    (tester) async {
      final api = SocketFixture(), chat = api.asUser();
      addTearDown(chat.dispose);
      api.directory['channels'] = [];
      await chat.start();
      api.socket.receive({'type': 'ready', 'nickname': 'alice'});
      await tester.pump();
      chat.open('bob');
      await tester.pump();
      final first = chat.threads['bob']!..draft = 'OK';
      chat.send(first, first.draft);
      chat.leave(first);
      Json own(int id) => {
        'type': 'message',
        ...msg(id, target: 'bob', from: 'alice'),
        'text': 'OK',
      };
      api.socket.receive(own(41));
      expect(chat.threads.containsKey('bob'), isFalse);
      api.socket.receive({'type': 'message', ...msg(40, target: 'alice')});
      expect(
        chat.threads['bob']?.unread,
        1,
        reason: 'a delayed incoming DM is not the closed conversation history',
      );
      chat.open('bob');
      final reopened = chat.threads['bob']!..draft = 'OK';
      chat.send(reopened, reopened.draft);
      api.socket.receive(own(41));
      expect(reopened.draft, 'OK');
      expect(chat.busy, isTrue);
      api.socket.receive(own(42));
      expect(chat.busy, isFalse);
      expect(reopened.draft, isEmpty);
    },
  );

  for (final replayOwnWhileOpen in [false, true]) {
    testWidgets(
      'temporary reopen preserves both closed DM cutoffs (echo replay: $replayOwnWhileOpen)',
      (tester) async {
        final api = SocketFixture(), chat = api.asUser();
        final head = Completer<Json>();
        Json incoming(int id) => {
          'type': 'message',
          ...msg(id, target: 'alice'),
        };
        Json own(int id) => {
          'type': 'message',
          ...msg(id, target: 'bob', from: 'alice'),
          'text': 'OK',
        };
        try {
          api.directory['channels'] = [];
          api.history = {
            'messages': [incoming(10)],
            'nextBefore': null,
          };
          await chat.start();
          api.socket.receive({'type': 'ready', 'nickname': 'alice'});
          await tester.pump();
          chat.open('bob');
          await tester.pump();
          final first = chat.threads['bob']!..draft = 'OK';
          expect(first.latest?['id'], 10);
          chat.send(first, first.draft);
          chat.leave(first);
          api.socket.receive(own(41));
          api.onGet = (path, _) =>
              path == '/api/history' ? head.future : api.directory;
          for (var i = 0; i < 2; i++) {
            chat.open('bob');
            final empty = chat.threads['bob']!;
            expect(empty.loading, isTrue);
            expect(empty.messages, isEmpty);
            if (replayOwnWhileOpen) api.socket.receive(own(41));
            chat.leave(empty);
          }
          api.socket.receive(incoming(10));
          expect(
            chat.threads['bob'],
            isNull,
            reason: 'a seen row must stay closed',
          );
          api.socket.receive(incoming(40));
          expect(
            chat.threads['bob']?.unread,
            1,
            reason:
                'a previously unseen incoming DM must reopen the conversation',
          );
          expect(chat.active, isNull);
          expect(chat.threads['bob']!.messages.map((m) => m['id']), [40]);
          api.socket.receive(incoming(40));
          expect(chat.threads['bob']!.unread, 1);
          chat.open('bob');
          final again = chat.threads['bob']!..draft = 'OK';
          chat.send(again, again.draft);
          api.socket.receive(own(41));
          expect(again.draft, 'OK');
          expect(chat.busy, isTrue);
          api.socket.receive(own(42));
          expect(again.draft, isEmpty);
          expect(chat.busy, isFalse);
        } finally {
          head.complete({'messages': [], 'nextBefore': null});
          await tester.pump();
          chat.dispose();
        }
      },
    );
  }

  for (final onWire in [true, false]) {
    testWidgets(
      'socket loss reports ${onWire ? "unknown delivery" : "not sent"} and never replays',
      (tester) async {
        final api = SocketFixture(), chat = api.asUser();
        try {
          await chat.start();
          api.socket.receive({'type': 'ready', 'nickname': 'alice'});
          await tester.pump();
          if (!onWire) await tester.pump(const Duration(milliseconds: 350));
          chat.open('bob');
          final t = chat.threads['bob']!..draft = 'Keep draft';
          chat.send(t, t.draft);
          expect(
            api.socket.sent.where((x) => x['type'] == 'message'),
            hasLength(onWire ? 1 : 0),
          );
          await api.socket.close();
          await tester.pump();
          expect(chat.busy, isFalse);
          expect(t.draft, 'Keep draft');
          expect(
            chat.notice,
            onWire
                ? equals(codes['MESSAGE_TIMEOUT'])
                : contains('не отправлен'),
          );
          await chat.start();
          api.socket.receive({'type': 'ready', 'nickname': 'alice'});
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          expect(api.socket.sent.where((x) => x['type'] == 'message'), isEmpty);
        } finally {
          chat.dispose();
        }
      },
    );
  }
}
