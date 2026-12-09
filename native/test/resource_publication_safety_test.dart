import 'dart:async';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shifr_client/api.dart';
import 'package:shifr_client/chat.dart';
import 'package:shifr_client/design.dart';
import 'package:shifr_client/resources.dart';

import 'resource_concurrency_test.dart' show editRow, folder, item;
import 'workspace_fixture.dart';

final class SelectedFile extends PlatformFile {
  @override
  final String name;
  final chunks = StreamController<Uint8List>();
  final int? reportedLength;
  SelectedFile(this.name, {this.reportedLength});
  @override
  Future<int?> length() async => reportedLength;
  @override
  Stream<Uint8List> readAsByteStream() => chunks.stream;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class ControlledPicker extends FilePickerPlatform {
  final requests = <Completer<PlatformFile?>>[];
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
    final request = Completer<PlatformFile?>();
    requests.add(request);
    return request.future;
  }
}

class PublicationFixture extends WorkspaceFixture {
  final staged = <({String name, List<int> bytes})>[];
  Completer<Json>? uploadGate;
  final library = <String, dynamic>{
    'folders': [
      folder('a', 'Internal', 2, department: '#ops'),
      folder('b', 'Public', 3),
    ],
    'items': [
      item(7, file: {'id': 'old-internal', 'name': 'internal.txt', 'size': 1}),
    ],
  };
  @override
  Future<Json> upload(
    String scope,
    String name,
    Uint8List bytes, {
    String? target,
  }) async {
    staged.add((name: name, bytes: List.of(bytes)));
    uploads.add(scope);
    return uploadGate?.future ?? {'id': 'selected-draft'};
  }
}

Future<({Chat chat, ControlledPicker picker})> editFile(
  WidgetTester tester,
  PublicationFixture api,
) async {
  final original = FilePickerPlatform.instance;
  final picker = ControlledPicker();
  FilePickerPlatform.instance = picker;
  addTearDown(() => FilePickerPlatform.instance = original);
  final chat = api.asUser('moderator');
  addTearDown(chat.dispose);
  api.onGet = (p, _) => p == '/api/resources' ? api.library : api.directory;
  await chat.refreshDirectory();
  await tester.pumpWidget(
    MaterialApp(
      theme: appTheme(),
      home: Resources(chat: chat),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.text('Internal'));
  await tester.pumpAndSettle();
  await editRow(tester, 'Инструкция');
  await tester.tap(find.byType(DropdownButtonFormField<String>));
  await tester.pumpAndSettle();
  await tester.tap(find.textContaining('Public ·').last);
  await tester.pumpAndSettle();
  return (chat: chat, picker: picker);
}

Finder get saveButton => find.widgetWithText(FilledButton, 'Сохранить');

Future<void> chooseFile(
  WidgetTester tester,
  ControlledPicker picker,
  String button,
  String name,
  List<int> bytes,
) async {
  await tester.tap(find.text(button));
  await tester.pump();
  final selected = SelectedFile(name);
  picker.requests.last.complete(selected);
  await tester.pump();
  selected.chunks.add(Uint8List.fromList(bytes));
  await selected.chunks.close();
  await tester.pumpAndSettle();
}

void main() {
  for (final change in ['quiet rename', 'unrelated refresh']) {
    testWidgets(
      'a staged document rechecks its audience at attachment ($change)',
      (tester) async {
        final api = PublicationFixture();
        final (:picker, :chat) = await editFile(tester, api);
        api.uploadGate = Completer<Json>();
        await chooseFile(tester, picker, 'internal.txt', 'replacement.txt', [
          11,
        ]);
        await tester.tap(saveButton);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Подтвердить'));
        await tester.pump();
        expect(api.staged.single.bytes, [11]);
        final catalog = Completer<Json>();
        if (change == 'quiet rename') {
          api.directory['departments'] = [
            {'channel': '#ops', 'name': 'Переименован'},
          ];
        } else {
          api.onGet = (p, _) =>
              p == '/api/resources' ? catalog.future : api.directory;
          await chat.refreshDirectory();
        }
        api.uploadGate!.complete({'id': 'mine'});
        await tester.pump();
        if (change == 'unrelated refresh') {
          expect(
            api.posts,
            isEmpty,
            reason:
                'wait for this read, do not discard the reviewed replacement',
          );
          catalog.complete(api.library);
        }
        await tester.pumpAndSettle();
        if (change == 'quiet rename') {
          expect(api.posts.map((p) => p.path), [
            '/api/resources/drafts/mine/delete',
          ]);
          expect(find.textContaining('Откройте форму заново'), findsOneWidget);
        } else {
          expect(api.posts.single.body['fileId'], 'mine');
          expect(api.posts.single.body['expectedFolderRevision'], 3);
        }
      },
    );
  }
  testWidgets(
    'a canceled document replacement cannot restore a previous link',
    (tester) async {
      const old = 'https://example.invalid/obsolete';
      final api = PublicationFixture()..library['items'] = [item(7, url: old)];
      final (:picker, chat: _) = await editFile(tester, api);
      await tester.tap(find.widgetWithText(ChoiceChip, 'Файл'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Выбрать документ'));
      await tester.pump();
      picker.requests.single.complete(null);
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(saveButton).onPressed, isNull);
      await tester.tap(find.widgetWithText(ChoiceChip, 'Ссылка'));
      await tester.pumpAndSettle();
      expect(
        find.text(old),
        findsNothing,
        reason: 'enter a link explicitly after an abandoned replacement',
      );
      await tester.tap(saveButton);
      await tester.pumpAndSettle();
      expect(find.text('Подтвердить'), findsNothing);
      expect(api.posts, isEmpty);
      expect(api.uploads, isEmpty);
    },
  );

  for (final loss in ['folder', 'source', 'authorization']) {
    testWidgets(
      'a picker losing $loss requires explicit review, never the prior source',
      (tester) async {
        final api = PublicationFixture();
        final (:picker, :chat) = await editFile(tester, api);
        await tester.tap(find.text('internal.txt'));
        await tester.pump();
        if (loss == 'folder') {
          (api.library['folders'] as List).removeLast();
        } else if (loss == 'source') {
          api.library['items'] = [
            item(7, url: 'https://example.invalid/replaced'),
          ];
        } else {
          api.onGet = (p, _) => p == '/api/resources'
              ? throw const ClientError('Недостаточно прав.', 403)
              : api.directory;
        }
        await chat.refreshDirectory();
        await tester.pumpAndSettle();
        final file = SelectedFile('attempted.txt');
        picker.requests.single.complete(file);
        await tester.pump();
        file.chunks.add(Uint8List.fromList([22]));
        await file.chunks.close();
        await tester.pumpAndSettle();
        final review = find.byType(AlertDialog);
        expect(
          review,
          findsOneWidget,
          reason: 'do not silently close a returning picker',
        );
        expect(
          find.descendant(
            of: review,
            matching: find.textContaining('Откройте форму заново'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: review,
            matching: find.textContaining('документ'),
          ),
          findsWidgets,
        );
        expect(saveButton, findsNothing);
        expect(find.text('Подтвердить'), findsNothing);
        await tester.tap(find.text('Обновить каталог'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(api.posts, isEmpty);
        expect(api.uploads, isEmpty);
      },
    );
  }
  for (final step in ['pick', 'save']) {
    testWidgets(
      'starting $step during a refresh preserves the editor and replacement',
      (tester) async {
        final api = PublicationFixture();
        final (:picker, :chat) = await editFile(tester, api);
        if (step == 'save') {
          await chooseFile(tester, picker, 'internal.txt', 'replacement.txt', [
            11,
          ]);
        }
        final read = Completer<Json>();
        api.onGet = (p, _) =>
            p == '/api/resources' ? read.future : api.directory;
        await chat.refreshDirectory();
        await tester.pump();
        await tester.tap(
          step == 'pick' ? find.text('internal.txt') : saveButton,
        );
        await tester.pump();
        expect(api.staged, isEmpty);
        expect(api.posts, isEmpty);
        read.complete(api.library);
        await tester.pumpAndSettle();
        if (step == 'pick') {
          expect(
            picker.requests,
            hasLength(1),
            reason: 'a pending catalog is not a denial',
          );
          final file = SelectedFile('replacement.txt');
          picker.requests.single.complete(file);
          await tester.pump();
          file.chunks.add(Uint8List.fromList([11]));
          await file.chunks.close();
          await tester.pumpAndSettle();
          await tester.tap(saveButton);
          await tester.pumpAndSettle();
        }
        expect(find.textContaining('Файл: replacement.txt'), findsOneWidget);
        expect(api.staged, isEmpty);
        await tester.tap(find.text('Подтвердить'));
        await tester.pumpAndSettle();
        expect(api.staged.single.bytes, [11]);
        expect(api.posts.single.body['fileId'], 'selected-draft');
      },
    );
  }
  for (final timing in ['before resume', 'during first read']) {
    testWidgets(
      'picker completion $timing follows the latest authorized refresh',
      (tester) async {
        final api = PublicationFixture();
        final (:picker, :chat) = await editFile(tester, api);
        // Keep the original, private folder rather than accepting a global default.
        await tester.tap(find.byType(DropdownButtonFormField<String>));
        await tester.pumpAndSettle();
        await tester.tap(find.textContaining('Internal ·').last);
        await tester.pumpAndSettle();
        await tester.tap(find.text('internal.txt'));
        await tester.pump();
        final directory = Completer<Json>(),
            first = Completer<Json>(),
            latest = Completer<Json>();
        var reads = 0;
        api.onGet = (p, _) => p == '/api/directory'
            ? directory.future
            : switch (++reads) {
                1 => first.future,
                2 => latest.future,
                _ => api.library,
              };
        chat.setForeground(false);
        chat.connected = true;
        if (timing == 'during first read') chat.setForeground(true);
        final selected = SelectedFile('signed.txt');
        picker.requests.single.complete(selected);
        await tester.pump();
        selected.chunks.add(Uint8List.fromList([7, 42]));
        await selected.chunks.close();
        await tester.pump();
        if (timing == 'before resume') chat.setForeground(true);
        directory.complete(api.directory); // supersedes the first catalog GET
        await tester.pump();
        expect(reads, 2);
        latest.complete(api.library);
        await tester.pumpAndSettle();
        expect(
          find.text('signed.txt'),
          findsOneWidget,
          reason:
              'do not lose a safe picker result or wait for an obsolete GET',
        );
        expect(find.text('Кому доступно: Операции'), findsOneWidget);
        expect(api.staged, isEmpty);
        expect(api.posts, isEmpty);
        first.complete({'folders': [], 'items': []});
        await tester.pumpAndSettle();
        await tester.tap(saveButton);
        await tester.pumpAndSettle();
        expect(find.textContaining('Файл: signed.txt'), findsOneWidget);
        await tester.tap(find.text('Подтвердить'));
        await tester.pumpAndSettle();
        expect(api.staged.single.name, 'signed.txt');
        expect(api.staged.single.bytes, [7, 42]);
        expect(api.posts.single.body['folderId'], 'a');
        expect(api.posts.single.body['expectedFolderRevision'], 2);
        expect(api.posts.single.body['expectedRevision'], 7);
        expect(api.posts.single.body['fileId'], 'selected-draft');
        expect(api.posts.single.body.containsKey('url'), isFalse);
      },
    );
  }
  testWidgets('a truncated replacement stream cannot enable publication', (
    tester,
  ) async {
    final api = PublicationFixture();
    final (:picker, chat: _) = await editFile(tester, api);
    await tester.tap(find.text('internal.txt'));
    await tester.pump();
    final file = SelectedFile('reviewed.txt', reportedLength: 3);
    picker.requests.single.complete(file);
    await tester.pump();
    file.chunks.add(Uint8List.fromList([7]));
    await file.chunks.close();
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(saveButton).onPressed, isNull);
    expect(find.textContaining('Выберите документ'), findsOneWidget);
    expect(api.uploads, isEmpty);
    expect(api.posts, isEmpty);
  });
  for (final mismatch in ['name', 'size']) {
    testWidgets(
      'a private upload acknowledging the wrong $mismatch cannot be published',
      (tester) async {
        final api = PublicationFixture();
        final (:picker, chat: _) = await editFile(tester, api);
        api.uploadGate = Completer<Json>()
          ..complete({
            'id': 'different-draft',
            'name': mismatch == 'name' ? 'different.txt' : 'reviewed.txt',
            'size': mismatch == 'size' ? 2 : 1,
          });
        await chooseFile(tester, picker, 'internal.txt', 'reviewed.txt', [42]);
        await tester.tap(saveButton);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Подтвердить'));
        await tester.pumpAndSettle();
        expect(api.posts.map((p) => p.path), [
          '/api/resources/drafts/different-draft/delete',
        ]);
        expect(find.textContaining('не совпадают'), findsOneWidget);
      },
    );
  }
  testWidgets(
    'a failed private upload leaves the replacement for explicit review, never the old file',
    (tester) async {
      final api = PublicationFixture();
      final (:picker, chat: _) = await editFile(tester, api);
      final response = Completer<Json>();
      api.uploadGate = response;
      await chooseFile(tester, picker, 'internal.txt', 'reviewed.txt', [42]);
      await tester.tap(saveButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Подтвердить'));
      await tester.pump();
      response.completeError(const ClientError('Нет связи.', 503));
      await tester.pumpAndSettle();
      expect(api.posts, isEmpty);
      expect(find.text('reviewed.txt'), findsOneWidget);
      expect(find.text('internal.txt'), findsNothing);
      api.uploadGate = null;
      await tester.tap(saveButton);
      await tester.pumpAndSettle();
      expect(api.staged, hasLength(1));
      await tester.tap(find.text('Подтвердить'));
      await tester.pumpAndSettle();
      expect(api.staged.last.bytes, [42]);
      expect(api.posts.single.body['fileId'], 'selected-draft');
    },
  );
  testWidgets(
    'a native picker returning to an unchanged audience waits for its foreground reload',
    (tester) async {
      final api = PublicationFixture();
      final (:picker, :chat) = await editFile(tester, api);
      await tester.tap(find.text('internal.txt'));
      await tester.pump();
      final fresh = Completer<Json>();
      api.onGet = (p, _) =>
          p == '/api/resources' ? fresh.future : api.directory;
      chat.setForeground(false);
      chat.connected = true;
      chat.setForeground(true);
      await tester.pump();
      final chosen = SelectedFile('reviewed.txt');
      picker.requests.single.complete(chosen);
      await tester.pump();
      chosen.chunks.add(Uint8List.fromList([42]));
      await chosen.chunks.close();
      await tester.pump();
      expect(api.uploads, isEmpty);
      fresh.complete(api.library);
      await tester.pumpAndSettle();
      expect(find.text('reviewed.txt'), findsOneWidget);
      await tester.tap(saveButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Подтвердить'));
      await tester.pumpAndSettle();
      expect(api.staged.single.bytes, [42]);
      expect(api.posts.single.body['expectedFolderRevision'], 3);
    },
  );
  testWidgets(
    'a destination reassigned after picking cannot stage or publish the reviewed bytes',
    (tester) async {
      final api = PublicationFixture();
      final (:picker, :chat) = await editFile(tester, api);
      await chooseFile(tester, picker, 'internal.txt', 'reviewed.txt', [42]);
      (api.library['folders'] as List)[1] = folder(
        'b',
        'Reassigned',
        4,
        department: '#ops',
      );
      await chat.refreshDirectory();
      await tester.pumpAndSettle();
      await tester.tap(saveButton);
      await tester.pumpAndSettle();
      if (find.text('Подтвердить').evaluate().isNotEmpty) {
        await tester.tap(find.text('Подтвердить'));
        await tester.pumpAndSettle();
      }
      expect(api.uploads, isEmpty);
      expect(api.posts, isEmpty);
      expect(find.textContaining('Откройте форму заново'), findsOneWidget);
    },
  );
  testWidgets(
    'a file stream may reuse a chunk: publish the bytes read at each delivery',
    (tester) async {
      final api = PublicationFixture();
      final (:picker, chat: _) = await editFile(tester, api);
      await tester.tap(find.text('internal.txt'));
      await tester.pump();
      final file = SelectedFile('reviewed.txt'),
          buffer = Uint8List.fromList([10, 11]);
      picker.requests.single.complete(file);
      await tester.pump();
      file.chunks.add(buffer);
      await tester.pump();
      buffer.setAll(0, [20, 21]);
      file.chunks.add(buffer);
      await tester.pump();
      await file.chunks.close();
      await tester.pumpAndSettle();
      await tester.tap(saveButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Подтвердить'));
      await tester.pumpAndSettle();
      expect(api.staged.single.bytes, [10, 11, 20, 21]);
      expect(api.posts.single.body['fileId'], 'selected-draft');
    },
  );
  testWidgets(
    'a removed department is not used to create a folder from an open form',
    (tester) async {
      final api = PublicationFixture();
      final (:chat, picker: _) = await editFile(tester, api);
      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Новая папка'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Название'),
        'Draft',
      );
      await tester.tap(find.widgetWithText(ChoiceChip, 'Операции'));
      api.directory['departments'] = [];
      await chat.refreshDirectory();
      await tester.pumpAndSettle();
      await tester.tap(saveButton);
      await tester.pumpAndSettle();
      expect(api.posts, isEmpty);
      expect(find.textContaining('Откройте форму заново'), findsOneWidget);
    },
  );

  testWidgets(
    'a public destination cannot publish a source department that is no longer available',
    (tester) async {
      final api = PublicationFixture();
      final (:chat, picker: _) = await editFile(tester, api);
      api.directory['departments'] = [];
      await chat.refreshDirectory();
      await tester.pumpAndSettle();
      await tester.tap(saveButton);
      await tester.pumpAndSettle();
      final yes = find.text('Подтвердить');
      if (yes.evaluate().isNotEmpty) {
        await tester.tap(yes);
        await tester.pumpAndSettle();
      }
      expect(api.posts, isEmpty);
      expect(find.textContaining('Откройте форму заново'), findsOneWidget);
    },
  );

  testWidgets('an empty replacement cannot become a publishable source', (
    tester,
  ) async {
    final api = PublicationFixture();
    final (:picker, chat: _) = await editFile(tester, api);
    await chooseFile(tester, picker, 'internal.txt', 'empty.txt', []);
    expect(tester.widget<FilledButton>(saveButton).onPressed, isNull);
    expect(find.textContaining('Выберите документ'), findsOneWidget);
    expect(api.staged, isEmpty);
    expect(api.posts, isEmpty);
  });

  for (final stage in ['picker', 'confirmation', 'staging']) {
    testWidgets(
      'a changed catalog during $stage cannot publish under the previous audience',
      (tester) async {
        final api = PublicationFixture();
        final (:picker, :chat) = await editFile(tester, api);
        final response = Completer<Json>();
        api.uploadGate = response;
        if (stage == 'picker') {
          await tester.tap(find.text('internal.txt'));
          await tester.pump();
        } else {
          await chooseFile(tester, picker, 'internal.txt', 'reviewed.txt', [
            42,
          ]);
          await tester.tap(saveButton);
          await tester.pumpAndSettle();
          if (stage == 'staging') {
            await tester.tap(find.text('Подтвердить'));
            await tester.pump();
            expect(api.uploads, ['resource-draft']);
          }
        }
        (api.library['folders'] as List)[1] = folder(
          'b',
          'Reassigned',
          4,
          department: '#ops',
        );
        await chat.refreshDirectory();
        await tester.pumpAndSettle();
        if (stage == 'picker') {
          final file = SelectedFile('reviewed.txt');
          picker.requests.single.complete(file);
          await tester.pump();
          file.chunks.add(Uint8List.fromList([42]));
          await file.chunks.close();
        } else if (stage == 'confirmation' &&
            find.text('Подтвердить').evaluate().isNotEmpty) {
          await tester.tap(find.text('Подтвердить'));
        }
        response.complete({'id': 'scope-draft'});
        await tester.pumpAndSettle();
        expect(
          api.posts.map((p) => p.path),
          stage == 'staging'
              ? ['/api/resources/drafts/scope-draft/delete']
              : isEmpty,
        );
        expect(api.uploads, stage == 'staging' ? ['resource-draft'] : isEmpty);
        expect(find.textContaining('Откройте форму заново'), findsOneWidget);
      },
    );
  }

  testWidgets(
    'loss of moderation while staging discards only the private draft',
    (tester) async {
      final api = PublicationFixture();
      final (:picker, :chat) = await editFile(tester, api);
      final response = Completer<Json>();
      api.uploadGate = response;
      await chooseFile(tester, picker, 'internal.txt', 'reviewed.txt', [42]);
      await tester.tap(saveButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Подтвердить'));
      await tester.pump();
      expect(api.uploads, ['resource-draft']);
      chat.user['role'] = 'member';
      chat.changed();
      response.complete({'id': 'my-draft'});
      await tester.pumpAndSettle();
      expect(api.posts.map((p) => p.path), [
        '/api/resources/drafts/my-draft/delete',
      ]);
      expect(api.posts.single.body, isEmpty);
      expect(find.text('Сохранить'), findsNothing);
    },
  );

  for (final move in [true, false]) {
    testWidgets(
      'file confirmation binds exact name, bytes, folder and audience (move: $move)',
      (tester) async {
        final api = PublicationFixture();
        final (:picker, chat: _) = await editFile(tester, api);
        if (!move) {
          await tester.tap(find.byType(DropdownButtonFormField<String>));
          await tester.pumpAndSettle();
          await tester.tap(find.textContaining('Internal ·').last);
          await tester.pumpAndSettle();
        }
        await tester.tap(find.text('internal.txt'));
        await tester.pump();
        final selected = SelectedFile('signed-off.txt'),
            bytes = Uint8List.fromList([17, 29]);
        picker.requests.single.complete(selected);
        await tester.pump();
        selected.chunks.add(bytes);
        await selected.chunks.close();
        await tester.pumpAndSettle();
        bytes[0] = 0; // the platform may reuse its chunk after the stream ends
        await tester.tap(saveButton);
        await tester.pumpAndSettle();
        final confirm = find.widgetWithText(AlertDialog, 'Подтвердить');
        for (final text in [
          'signed-off.txt',
          '2 Б',
          move ? 'Public' : 'Internal',
          move ? 'Вся организация' : 'Операции',
        ]) {
          expect(
            find.descendant(of: confirm, matching: find.textContaining(text)),
            findsOneWidget,
            reason: 'confirmation identifies $text',
          );
        }
        expect(api.staged, isEmpty);
        await tester.tap(find.text('Не менять'));
        await tester.pumpAndSettle();
        expect(api.posts, isEmpty);
        await tester.tap(saveButton);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Подтвердить'));
        await tester.pumpAndSettle();
        expect(api.staged.single.name, 'signed-off.txt');
        expect(api.staged.single.bytes, [17, 29]);
        expect(api.posts.single.body['fileId'], 'selected-draft');
        expect(api.posts.single.body['folderId'], move ? 'b' : 'a');
        expect(api.posts.single.body['expectedFolderRevision'], move ? 3 : 2);
        expect(api.posts.single.body['expectedRevision'], 7);
      },
    );
  }

  for (final outcome in ['cancel', 'read error', 'picker error']) {
    testWidgets(
      'replacement $outcome clears previous documents until an explicit new selection',
      (tester) async {
        final api = PublicationFixture();
        final (:picker, chat: _) = await editFile(tester, api);
        if (outcome != 'cancel') {
          await chooseFile(tester, picker, 'internal.txt', 'previous.txt', [1]);
        }
        await tester.tap(
          find.text(outcome == 'cancel' ? 'internal.txt' : 'previous.txt'),
        );
        await tester.pump();
        if (outcome == 'cancel') {
          picker.requests.last.complete(null);
        } else if (outcome == 'picker error') {
          picker.requests.last.completeError(
            const ClientError('Не удалось выбрать документ.'),
          );
        } else {
          final failed = SelectedFile('unreadable.txt');
          picker.requests.last.complete(failed);
          await tester.pump();
          failed.chunks.addError(
            const ClientError('Не удалось прочитать документ.'),
          );
          await failed.chunks.close();
        }
        await tester.pumpAndSettle();
        expect(tester.widget<FilledButton>(saveButton).onPressed, isNull);
        expect(find.text('Выбрать документ'), findsOneWidget);
        expect(find.textContaining('Выберите документ'), findsOneWidget);
        if (outcome == 'read error') {
          expect(find.textContaining('прочитать'), findsOneWidget);
        }
        expect(api.posts, isEmpty);
        expect(api.uploads, isEmpty);
        await chooseFile(tester, picker, 'Выбрать документ', 'retry.txt', [9]);
        await tester.tap(saveButton);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Подтвердить'));
        await tester.pumpAndSettle();
        expect(api.staged.single.name, 'retry.txt');
        expect(api.posts.single.body['fileId'], 'selected-draft');
      },
    );
  }

  testWidgets(
    'Save waits for both the replacement picker and its complete byte stream',
    (tester) async {
      final api = PublicationFixture();
      final (:picker, chat: _) = await editFile(tester, api);
      final replacement = SelectedFile('approved.txt');
      await tester.tap(find.text('internal.txt'));
      await tester.pump();
      expect(
        tester.widget<FilledButton>(saveButton).onPressed,
        isNull,
        reason: 'picker has not returned',
      );
      picker.requests.single.complete(replacement);
      await tester.pump();
      expect(replacement.chunks.hasListener, isTrue);
      replacement.chunks.add(Uint8List.fromList([7]));
      await tester.pump();
      expect(
        tester.widget<FilledButton>(saveButton).onPressed,
        isNull,
        reason: 'file is not fully read',
      );
      await tester.tap(saveButton);
      await tester.pump();
      expect(find.text('Подтвердить'), findsNothing);
      expect(api.posts, isEmpty);
      expect(api.uploads, isEmpty);
      replacement.chunks.add(Uint8List.fromList([3, 5]));
      await replacement.chunks.close();
      await tester.pumpAndSettle();
      expect(find.text('approved.txt'), findsOneWidget);
      expect(tester.widget<FilledButton>(saveButton).onPressed, isNotNull);
      await tester.tap(saveButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Подтвердить'));
      await tester.pumpAndSettle();
      expect(api.uploads, ['resource-draft']);
      expect(api.staged.single.name, 'approved.txt');
      expect(api.staged.single.bytes, [7, 3, 5]);
      expect(api.posts.single.body['fileId'], 'selected-draft');
      expect(api.posts.single.body['folderId'], 'b');
      expect(api.posts.single.body['expectedFolderRevision'], 3);
    },
  );
}
