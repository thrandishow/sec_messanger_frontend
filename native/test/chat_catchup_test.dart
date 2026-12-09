import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:shifr_client/api.dart';

import 'stream_test.dart' show SocketFixture;
import 'workspace_fixture.dart';

Json page(String target, int firstId, int lastId, int? before) {
  final stop = before ?? lastId + 1, start = math.max(firstId, stop - 50);
  return {
    'messages': [for (var id = start; id < stop; id++) msg(id, target: target)],
    'nextBefore': stop - start == 50 ? start : null,
  };
}

void main() {
  testWidgets(
    'the first history load bridges earlier live DM rows instead of leaving a hole before the newest page',
    (tester) async {
      final api = SocketFixture(), chat = api.asUser();
      try {
        api.directory['channels'] = [];
        await chat.start();
        api.socket.receive({'type': 'ready', 'nickname': 'alice'});
        await tester.pump();
        for (final id in [90, 260]) {
          api.socket.receive({'type': 'message', ...msg(id, target: 'alice')});
        }
        expect(chat.threads['bob']?.messages.map((m) => m['id']), [90, 260]);
        final cursors = <int?>[];
        api.onGet = (path, query) {
          if (path != '/api/history' || query?['target'] != 'bob') {
            throw StateError('unexpected fixture history request');
          }
          final before = int.tryParse(query?['before'] ?? '');
          cursors.add(before);
          return page('alice', 1, 260, before);
        };
        chat.open('bob');
        await tester.pump();
        final t = chat.threads['bob']!;
        expect(chat.notice, isNull);
        expect(t.loading, isFalse);
        expect(cursors, [null, 211, 161, 111]);
        expect(t.before, 61);
        expect(t.messages.map((m) => m['id']), [
          for (var i = 61; i <= 260; i++) i,
        ]);
        await chat.history(t, older: true);
        expect(cursors.last, 61);
        expect(t.before, 11);
        expect(api.posts, isEmpty);
      } finally {
        chat.dispose();
      }
    },
  );

  testWidgets(
    'a 6100-message gap resumes the exact 429 cursor in bounded bursts without rewinding older history',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser();
      try {
        await chat.refreshDirectory();
        chat.connected = true;
        final t = chat.threads['#team']!;
        var high = 150, limited = true;
        final attempts = <int?>[];
        api.onGet = (p, q) {
          if (p != '/api/history') {
            throw StateError('unexpected fixture route $p');
          }
          final before = int.tryParse(q?['before'] ?? '');
          attempts.add(before);
          if (high > 150 && limited && attempts.length >= 3) {
            throw const ClientError('Wait', 429);
          }
          return page(t.target, 1, high, before);
        };
        await chat.history(t);
        await chat.history(t, older: true);
        final older = t.before;
        expect(older, 51);
        attempts.clear();
        high += 6100;
        await chat.history(t, force: true);
        expect(attempts, hasLength(3));
        final interrupted = attempts.last;
        expect(interrupted, isNotNull);
        await chat.history(t, force: true);
        await tester.pump(const Duration(seconds: 59));
        expect(
          attempts,
          hasLength(3),
          reason: 'further hints must not restart the throttled head',
        );
        limited = false;
        high++; // A message arriving while the older gap was being filled.
        await tester.pump(const Duration(seconds: 1));
        expect(attempts[3], interrupted);
        expect(
          attempts.length - 3,
          inInclusiveRange(1, 10),
          reason: 'yield before draining an entire backlog',
        );
        await tester.pump(const Duration(minutes: 4));
        expect(t.before, older);
        expect(t.messages.map((m) => m['id']), [
          for (var id = 51; id <= high; id++) id,
        ]);
        final successful = [
          ...attempts.take(2),
          ...attempts.skip(3),
        ].whereType<int>().toList();
        expect(
          successful.toSet(),
          hasLength(successful.length),
          reason: 'no successful page of the interrupted gap is reread',
        );
        await chat.history(t, older: true);
        expect(attempts.last, older);
        expect(t.messages.first['id'], 1);
      } finally {
        chat.dispose();
      }
    },
  );

  testWidgets(
    'a background DM resumes its throttled head after the retry window elapsed offline, even without a new room catalog',
    (tester) async {
      final api = SocketFixture(), chat = api.asUser();
      api.directory['channels'] = [];
      api.directory['conversations'] = ['bob', 'cara'];
      final oldStatus = Completer<Json>();
      var phase = 0;
      final attempts = <int>[];
      api.onGet = (path, query) {
        if (path == '/api/chat/status') return oldStatus.future;
        if (path == '/api/directory') {
          if (phase == 2) throw const ClientError('Wait', 429);
          return api.directory;
        }
        if (path != '/api/history') return {};
        if (query?['target'] != 'cara') return api.history;
        attempts.add(phase);
        if (phase == 1) throw const ClientError('Wait', 429);
        return {
          'messages': [
            msg(1, target: 'alice', from: 'cara'),
            if (phase == 2) msg(2, target: 'alice', from: 'cara'),
          ],
          'nextBefore': null,
        };
      };
      try {
        await chat.start();
        api.socket.receive({'type': 'ready', 'nickname': 'alice'});
        await tester.pump();
        chat.open('cara');
        await tester.pump();
        final cara = chat.threads['cara']!;
        phase = 1;
        await chat.history(cara, force: true);
        chat.open('bob');
        await api.socket.close();
        await tester.pump(const Duration(seconds: 61));
        expect(attempts, [0, 1]);
        phase = 2;
        await chat.start();
        api.socket.receive({'type': 'ready', 'nickname': 'alice'});
        oldStatus.complete({'connected': false});
        await tester.pump();
        await tester.pump(const Duration(seconds: 5));
        expect(chat.active, 'bob');
        expect(attempts, [0, 1, 2]);
        expect(cara.messages.map((m) => m['id']), [1, 2]);
      } finally {
        chat.dispose();
      }
    },
  );

  testWidgets(
    'reconnect resumes independent stream checkpoints and discards late pages of the old socket generation',
    (tester) async {
      final api = SocketFixture(), chat = api.asUser();
      api.directory['channels'] = [];
      api.directory['conversations'] = ['bob', 'cara'];
      final base = {'bob': 1, 'cara': 10001};
      final pending = <String, Completer<Json>>{};
      final interrupted = <String, int>{}, resumed = <String, int?>{};
      var phase = 0;
      try {
        api.onGet = (p, q) {
          if (p == '/api/directory') return api.directory;
          if (p != '/api/history') return {'connected': false};
          final name = q!['target']!, before = int.tryParse(q['before'] ?? '');
          final lo = base[name]!;
          if (phase == 0) return page(name, lo, lo, before);
          if (phase == 1 && before != null) {
            interrupted[name] = before;
            return (pending[name] = Completer<Json>()).future;
          }
          if (phase == 2) resumed.putIfAbsent(name, () => before);
          return page(name, lo, lo + (phase == 1 ? 250 : 251), before);
        };
        await chat.start();
        api.socket.receive({'type': 'ready', 'nickname': 'alice'});
        await tester.pump();
        chat.open('bob');
        final bob = chat.threads['bob']!, cara = chat.threads['cara']!;
        await chat.history(cara);
        await tester.pump();
        phase = 1;
        final old = [
          chat.history(bob, force: true),
          chat.history(cara, force: true),
        ];
        await tester.pump();
        expect(interrupted.keys, unorderedEquals(base.keys));
        await api.socket.close();
        await chat.start();
        phase = 2;
        api.socket.receive({'type': 'ready', 'nickname': 'alice'});
        await tester.pump();
        await tester.pump(
          const Duration(seconds: 5),
        ); // Other incomplete streams resume without opening them.
        expect(resumed, interrupted);
        for (final held in pending.values) {
          held.complete({
            'messages': [msg(99999)],
            'nextBefore': null,
          });
        }
        await Future.wait(old);
        await tester.pump(const Duration(seconds: 10));
        for (final t in [bob, cara]) {
          final lo = base[t.target]!;
          expect(t.messages.map((m) => m['id']), [
            for (var id = lo; id <= lo + 251; id++) id,
          ]);
          expect(t.before, isNull);
        }
      } finally {
        chat.dispose();
      }
    },
  );
}
