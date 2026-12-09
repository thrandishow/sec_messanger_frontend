import 'dart:async';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shifr_client/api.dart';
import 'package:shifr_client/chat.dart';
import 'package:shifr_client/messenger.dart';

import 'stream_test.dart' show SocketFixture;
import 'workspace_fixture.dart';

const tick = Duration(milliseconds: 350);
const fileId = 'c0d0e000-0000-4000-8000-000000000001';

class HeldPicker extends FilePickerPlatform {
  final selection = Completer<PlatformFile?>();
  int calls = 0;
  @override
  Future<PlatformFile?> pickFile({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) {
    calls++;
    return selection.future;
  }
}

final class FixtureDocument extends PlatformFile {
  @override
  String get name => 'note.txt';
  @override
  Future<int?> length() async => 1;
  @override
  Stream<Uint8List> readAsByteStream() => Stream.value(Uint8List.fromList([1]));
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class UploadFixture extends SocketFixture {
  final held = Completer<Json>();
  @override
  Future<Json> upload(
    String scope,
    String name,
    Uint8List bytes, {
    String? target,
  }) {
    uploads.add('$scope:$target');
    return held.future;
  }
}

void ack(SocketFixture api) =>
    api.socket.receive({...api.socket.sent.last, 'nickname': 'alice'});
Iterable<Json> messages(SocketFixture api) =>
    api.socket.sent.where((x) => x['type'] == 'message');
Future<Thread> joinLast(
  WidgetTester tester,
  SocketFixture api,
  Chat chat,
) async {
  api.directory['channels'] = [
    for (var i = 1; i <= 21; i++)
      {'channel': '#r$i', 'name': 'Room $i', 'kind': 'chat', 'canWrite': true},
  ];
  await chat.start();
  api.socket.receive({'type': 'ready', 'nickname': 'alice'});
  await tester.pump();
  chat.open('#r21');
  await tester.pump(tick);
  expect(api.socket.sent.last, {'type': 'join', 'channel': '#r21'});
  ack(api);
  await tester.pump();
  return chat.threads['#r21']!;
}

void main() {
  for (final attachment in [false, true]) {
    testWidgets(
      'with all 20 slots occupied, a pending PART cannot lose or reroute the ${attachment ? 'attachment' : 'draft'}',
      (tester) async {
        final api = UploadFixture(), chat = api.asUser();
        try {
          final t = await joinLast(tester, api, chat);
          for (var i = 1; i <= 19; i++) {
            await tester.pump(tick);
            expect(api.socket.sent.last, {'type': 'join', 'channel': '#r$i'});
            ack(api);
          }
          int joined() => chat.threads.values.where((t) => t.joined).length;
          expect(joined(), 20);
          chat.open('#r20');
          await tester.pump(tick);
          expect(api.socket.sent.last, {'type': 'part', 'channel': '#r21'});
          chat.open('#r21'); // The original room is still joined until the ACK.
          t.draft = 'Original text';
          if (attachment) {
            final stage = chat.attach(t, 'note.txt', Uint8List.fromList([1]));
            api.held.complete({'id': fileId});
            await stage;
            expect(api.uploads, ['chat:#r21']);
          } else {
            chat.send(t, t.draft);
          }
          chat.open('#r20');
          expect(messages(api), isEmpty);
          ack(api);
          expect(t.joined, isFalse);
          for (var i = 0; i < 5; i++) {
            final count = api.socket.sent.length;
            await tester.pump(tick);
            expect(api.socket.sent, hasLength(count + 1));
            final cmd = api.socket.sent.last;
            if (cmd['type'] == 'message') break;
            if (cmd['type'] == 'join') expect(joined(), lessThan(20));
            ack(api);
          }
          final text = attachment ? 'Документ' : 'Original text';
          expect(t.joined, isTrue);
          expect(messages(api).single, {
            'type': 'message',
            'target': '#r21',
            'text': text,
            if (attachment) 'attachmentId': fileId,
          });
          api.socket.receive({
            'type': 'message',
            ...msg(42, target: '#r21', from: 'alice'),
            'text': text,
            if (attachment) 'attachment': {'id': fileId},
          });
          await tester.pump(tick);
          expect(chat.busy, isFalse);
          expect(t.draft, attachment ? 'Original text' : '');
          expect(messages(api), hasLength(1));
        } finally {
          chat.dispose();
        }
      },
    );
  }

  testWidgets(
    'a queued send pins its authorized room outside the first 20 until its own echo',
    (tester) async {
      final api = SocketFixture(), chat = api.asUser();
      try {
        final t = await joinLast(tester, api, chat);
        await tester.pump(tick);
        expect(api.socket.sent.last, {'type': 'join', 'channel': '#r1'});
        t.draft = 'Original draft';
        chat.send(t, t.draft);
        chat.open('#r1');
        ack(api);
        await tester.pump(tick);
        expect(messages(api), [
          {'type': 'message', 'target': '#r21', 'text': 'Original draft'},
        ]);
        expect(t.joined, isTrue);
        api.socket.receive({
          'type': 'message',
          ...msg(1, target: '#r21'),
          'text': 'Original draft',
        });
        expect(chat.busy, isTrue);
        t.draft = 'New edit';
        api.socket.receive({
          'type': 'message',
          ...msg(2, target: '#r21', from: 'alice'),
          'text': 'Original draft',
        });
        expect(t.draft, 'New edit');
        expect(chat.busy, isFalse);
        await tester.pump(tick);
        expect(api.socket.sent.last, {'type': 'part', 'channel': '#r21'});
      } finally {
        chat.dispose();
      }
    },
  );

  testWidgets(
    'closing and reopening the same address cannot publish the old queued draft',
    (tester) async {
      final api = SocketFixture(), chat = api.asUser();
      try {
        await chat.start();
        api.socket.receive({'type': 'ready', 'nickname': 'alice'});
        await tester.pump(tick);
        await tester.pump(tick);
        chat.open('bob');
        final t = chat.threads['bob']!..draft = 'Original draft';
        chat.send(t, t.draft);
        chat.leave(t);
        chat.open('bob');
        ack(api);
        await tester.pump(tick);
        expect(messages(api), isEmpty);
        expect(chat.busy, isFalse);
        expect(chat.notice, contains('не отправлен'));
      } finally {
        chat.dispose();
      }
    },
  );

  testWidgets(
    'staged attachment stays pinned to its chosen room across navigation, not its new selection',
    (tester) async {
      final api = UploadFixture(), chat = api.asUser();
      try {
        final t = await joinLast(tester, api, chat);
        final upload = chat.attach(t, 'note.txt', Uint8List.fromList([1]));
        expect(api.uploads, ['chat:#r21']);
        chat.open('#r1');
        await tester.pump(tick);
        expect(api.socket.sent.last, {'type': 'join', 'channel': '#r1'});
        api.held.complete({'id': fileId});
        await upload;
        expect(messages(api), isEmpty, reason: 'untagged JOIN is outstanding');
        ack(api);
        await tester.pump(tick);
        expect(messages(api).single, {
          'type': 'message',
          'target': '#r21',
          'text': 'Документ',
          'attachmentId': fileId,
        });
        api.socket.receive({
          'type': 'message',
          ...msg(3, target: '#r21', from: 'alice'),
          'text': 'Документ',
        });
        expect(
          chat.busy,
          isTrue,
          reason: 'a text-only echo cannot acknowledge an attachment',
        );
        api.socket.receive({
          'type': 'message',
          ...msg(4, target: '#r21', from: 'alice'),
          'text': 'Документ',
          'attachment': {'id': fileId},
        });
        expect(chat.busy, isFalse);
      } finally {
        chat.dispose();
      }
    },
  );

  testWidgets(
    'a file chosen after switching conversations still publishes once to the room where the picker opened',
    (tester) async {
      final api = UploadFixture(), chat = api.asUser();
      final original = FilePickerPlatform.instance, picker = HeldPicker();
      FilePickerPlatform.instance = picker;
      try {
        await joinLast(tester, api, chat);
        await tester.pumpWidget(
          MaterialApp(
            home: Messenger(chat: chat, logout: () async {}),
          ),
        );
        await tester.tap(find.byTooltip('Прикрепить документ'));
        expect(picker.calls, 1);
        chat.open('#r1');
        await tester.pump(tick);
        picker.selection.complete(FixtureDocument());
        await tester.pump();
        expect(api.uploads, ['chat:#r21']);
        expect(api.socket.sent.last, {'type': 'join', 'channel': '#r1'});
        api.held.complete({'id': fileId});
        await tester.pump();
        expect(messages(api), isEmpty);
        ack(api);
        await tester.pump(tick);
        expect(messages(api).single, {
          'type': 'message',
          'target': '#r21',
          'text': 'Документ',
          'attachmentId': fileId,
        });
      } finally {
        FilePickerPlatform.instance = original;
        await tester.pumpWidget(const SizedBox.shrink());
        chat.dispose();
      }
    },
  );

  testWidgets(
    'cancelling the picker releases its slot; closing and reopening the address cannot stage a stale selection',
    (tester) async {
      final api = UploadFixture(), chat = api.asUser();
      final original = FilePickerPlatform.instance;
      final cancel = HeldPicker(), pick = HeldPicker();
      FilePickerPlatform.instance = cancel;
      try {
        final t = await joinLast(tester, api, chat);
        await tester.pumpWidget(
          MaterialApp(
            home: Messenger(chat: chat, logout: () async {}),
          ),
        );
        await tester.tap(find.byTooltip('Прикрепить документ'));
        expect(chat.busy, isTrue);
        cancel.selection.complete(null);
        await tester.pump();
        expect(chat.busy, isFalse);
        expect(find.byType(SnackBar), findsNothing);
        FilePickerPlatform.instance = pick;
        await tester.tap(find.byTooltip('Прикрепить документ'));
        chat.leave(t);
        await tester.pump();
        chat.open(t.target);
        await tester.pump();
        pick.selection.complete(FixtureDocument());
        await tester.pump();
        await tester.pump(tick);
        expect(find.textContaining('не отправлен'), findsOneWidget);
        expect(chat.busy, isFalse);
        expect(api.uploads, isEmpty);
        expect(messages(api), isEmpty);
      } finally {
        FilePickerPlatform.instance = original;
        await tester.pumpWidget(const SizedBox.shrink());
        chat.dispose();
      }
    },
  );

  testWidgets(
    'an upload whose write permission changed explicitly reports not sent',
    (tester) async {
      final api = UploadFixture(), chat = api.asUser();
      try {
        final t = await joinLast(tester, api, chat);
        final upload = chat.attach(t, 'note.txt', Uint8List.fromList([1]));
        (api.directory['channels'] as List).last['canWrite'] = false;
        await chat.refreshDirectory();
        api.held.complete({'id': fileId});
        await upload;
        expect(messages(api), isEmpty);
        expect(chat.busy, isFalse);
        expect(chat.notice, contains('не отправлен'));
      } finally {
        chat.dispose();
      }
    },
  );
}
