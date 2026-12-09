import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shifr_client/api.dart';
import 'package:shifr_client/chat.dart';
import 'package:shifr_client/design.dart';
import 'package:shifr_client/resources.dart';

import 'resource_concurrency_test.dart' show showCatalog, folder, item;
import 'stream_test.dart' show SocketFixture;
import 'workspace_fixture.dart';

class DownloadFixture extends WorkspaceFixture {
  var next = Completer<Uint8List>();
  final requested = <String>[];
  @override
  Future<Uint8List> download(String id) {
    requested.add(id);
    return next.future;
  }
}

class SavePicker extends FilePickerPlatform {
  final names = <String>[];
  @override
  Future<Uri?> saveFile({
    required String fileName,
    required Uint8List bytes,
    required String mimeType,
    String? dialogTitle,
    String? initialDirectory,
    Function(FilePickerStatus)? onFileSaving,
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    names.add(fileName);
    return null;
  }
}

({List<String> launched, List<String> copied}) observePlatform(
  WidgetTester tester,
) {
  final messenger = tester.binding.defaultBinaryMessenger;
  const launcher = MethodChannel('plugins.flutter.io/url_launcher');
  final launched = <String>[], copied = <String>[];
  messenger.setMockMethodCallHandler(launcher, (call) async {
    if (call.method == 'launch') launched.add(call.arguments['url']);
    return true;
  });
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') copied.add(call.arguments['text']);
    return null;
  });
  addTearDown(() {
    messenger.setMockMethodCallHandler(launcher, null);
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
  });
  return (launched: launched, copied: copied);
}

void main() {
  for (final outcome in [
    'same folder',
    'same names',
    'denied',
    'revoked',
    'cancel',
  ]) {
    testWidgets(
      'a changed link needs a precise, independently authorized second choice ($outcome)',
      (tester) async {
        const old = 'https://example.invalid/guide?doc=one#intro',
            replacement = 'https://example.invalid/guide?doc=two#appendix';
        var changed = false, denied = false, reads = 0;
        final (:api, :chat) = await showCatalog(tester, () {
          reads++;
          if (denied) throw const ClientError('Нет доступа.', 403);
          final moved = changed && outcome == 'same names';
          final fid = moved ? 'folder-west' : 'folder-east';
          return {
            'folders': [
              folder(fid, 'Планы', 4, department: moved ? '#west' : '#east'),
            ],
            'items': [
              {
                ...item(changed ? 8 : 7, url: changed ? replacement : old),
                'folderId': fid,
              },
            ],
          };
        });
        api.directory['departments'] = [
          {'channel': '#east', 'name': 'Отдел'},
          {'channel': '#west', 'name': 'Отдел'},
        ];
        await chat.refreshDirectory();
        await tester.pumpAndSettle();
        final (:launched, :copied) = observePlatform(tester);
        await tester.tap(find.text('Планы'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Инструкция'));
        await tester.pumpAndSettle();
        changed = true; // no notification: the authorized re-read discovers it
        await tester.tap(find.text('Открыть в браузере'));
        await tester.pumpAndSettle();
        final dialog = find.byType(AlertDialog);
        expect(
          dialog,
          findsOneWidget,
          reason: 'identical title and audience are not approval of a different URL',
        );
        for (final text in [
          old,
          replacement,
          'folder-east',
          '#east',
          if (outcome == 'same names') ...['folder-west', '#west'],
        ]) {
          expect(
            find.descendant(of: dialog, matching: find.textContaining(text)),
            findsWidgets,
            reason: 'show $text before any external action',
          );
        }
        expect(launched, isEmpty);
        expect(copied, isEmpty);
        final before = reads;
        if (outcome == 'revoked') {
          api.onUnauthorized!();
        } else if (outcome == 'cancel') {
          await tester.tap(find.text('Отмена'));
        } else {
          denied = outcome == 'denied';
          await tester.tap(
            find.text('Копировать'),
          ); // the old open action cannot be reused
        }
        await tester.pumpAndSettle();
        expect(launched, isEmpty);
        expect(
          copied,
          ['same folder', 'same names'].contains(outcome)
              ? [replacement]
              : isEmpty,
        );
        expect(find.text('Открыть в браузере'), findsNothing);
        if (outcome == 'denied') {
          expect(find.text('Нет доступа.'), findsOneWidget);
        }
        expect(
          reads,
          before + (outcome == 'cancel' || outcome == 'revoked' ? 0 : 1),
        );
      },
    );
  }
  for (final structured in [true, false]) {
    testWidgets(
      'a downloaded file removed without a hint is not handed to the OS (structured: $structured)',
      (tester) async {
        final original = FilePickerPlatform.instance, picker = SavePicker();
        FilePickerPlatform.instance = picker;
        addTearDown(() => FilePickerPlatform.instance = original);
        final api = DownloadFixture(), chat = api.asUser();
        addTearDown(chat.dispose);
        final file = {'id': 'doc-file', 'name': 'old.txt', 'size': 1};
        var visible = true;
        api.onGet = (p, _) => structured
            ? {
                'folders': [folder('a', 'Internal', 4)],
                'items': [if (visible) item(8, file: file)],
              }
            : {
                'files': [if (visible) file],
              };
        await tester.pumpWidget(
          MaterialApp(
            theme: appTheme(),
            home: Resources(chat: chat),
          ),
        );
        await tester.pumpAndSettle();
        if (structured) {
          await tester.tap(find.text('Internal'));
          await tester.pumpAndSettle();
        }
        await tester.tap(find.text(structured ? 'Инструкция' : 'old.txt'));
        await tester.pump();
        expect(api.requested, ['doc-file']);
        visible = false;
        api.next.complete(Uint8List.fromList([7]));
        await tester.pumpAndSettle();
        expect(picker.names, isEmpty);
        expect(api.gets, ['/api/resources', '/api/resources']);
        expect(
          find.textContaining('Проверьте обновлённый каталог'),
          findsOneWidget,
        );
        visible = true;
        await tester.tap(find.byTooltip('Обновить'));
        await tester.pumpAndSettle();
        api.next = Completer<Uint8List>()..complete(Uint8List.fromList([7]));
        await tester.tap(find.text(structured ? 'Инструкция' : 'old.txt'));
        await tester.pumpAndSettle();
        expect(picker.names, ['old.txt']);
      },
    );
  }
  testWidgets(
    'a role change invalidates a link even when both roles can manage resources',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser('admin');
      addTearDown(chat.dispose);
      api.onGet = (p, _) => {
        'folders': [if (chat.admin) folder('a', 'Internal', 4)],
        'items': [
          if (chat.admin) item(8, url: 'https://example.invalid/guide'),
        ],
      };
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Resources(chat: chat),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Internal'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Инструкция'));
      await tester.pumpAndSettle();
      chat.user['role'] = 'moderator';
      chat.changed();
      await tester.pumpAndSettle();
      expect(find.text('Открыть в браузере'), findsNothing);
      expect(find.text('Internal'), findsNothing);
    },
  );
  testWidgets(
    'manual refresh invalidates old rows and downloads before the new catalog arrives',
    (tester) async {
      final original = FilePickerPlatform.instance, picker = SavePicker();
      FilePickerPlatform.instance = picker;
      addTearDown(() => FilePickerPlatform.instance = original);
      final api = DownloadFixture(), chat = api.asUser();
      addTearDown(chat.dispose);
      final reload = Completer<Json>();
      var reads = 0;
      api.onGet = (p, _) => ++reads == 1
          ? {
              'files': [
                {'id': 'old', 'name': 'old.txt', 'size': 1},
              ],
            }
          : reload.future;
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Resources(chat: chat),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('old.txt'));
      await tester.tap(find.byTooltip('Обновить'));
      await tester.pump();
      expect(find.text('old.txt'), findsNothing);
      api.next.complete(Uint8List.fromList([1]));
      await tester.pump();
      expect(picker.names, isEmpty);
      reload.complete({'files': []});
      await tester.pumpAndSettle();
    },
  );
  for (final signal in ['resources_changed', 'background', 'logout']) {
    testWidgets(
      '$signal invalidates an already confirmed link while its final read is pending',
      (tester) async {
        const link = 'https://example.invalid/guide';
        final old = {
          'folders': [folder('a', 'Internal', 4)],
          'items': [item(8, url: link)],
        };
        final api = SocketFixture(), chat = api.asUser();
        addTearDown(chat.dispose);
        final verify = Completer<Json>();
        var reads = 0;
        api.onGet = (p, _) => p == '/api/directory'
            ? api.directory
            : switch (++reads) {
                1 => old,
                2 => verify.future,
                _ => {'folders': [], 'items': []},
              };
        await chat.start();
        await chat.refreshDirectory();
        await tester.pumpWidget(
          MaterialApp(
            theme: appTheme(),
            home: Resources(chat: chat),
          ),
        );
        await tester.pumpAndSettle();
        final (:launched, :copied) = observePlatform(tester);
        await tester.tap(find.text('Internal'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Инструкция'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Открыть в браузере'));
        await tester.pump();
        expect(reads, 2);
        switch (signal) {
          case 'resources_changed':
            api.socket.receive({'type': 'resources_changed'});
          case 'background':
            chat.setForeground(false);
          case 'logout':
            api.onUnauthorized!();
        }
        verify.complete(old);
        await tester.pumpAndSettle();
        expect(launched, isEmpty);
        expect(copied, isEmpty);
        expect(find.text('Internal'), findsNothing);
        if (signal == 'resources_changed') expect(reads, 3);
      },
    );
  }

  testWidgets(
    'a link prompt and its catalog disappear on focus loss; foreground fetches a new catalog',
    (tester) async {
      var title = 'Before';
      final (:chat, api: _) = await showCatalog(
        tester,
        () => {
          'folders': [folder('a', title, 4)],
          'items': [item(8, url: 'https://example.invalid/guide')],
        },
      );
      await tester.tap(find.text('Before'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Инструкция'));
      await tester.pumpAndSettle();
      chat.setForeground(false);
      await tester.pumpAndSettle();
      expect(find.text('Открыть в браузере'), findsNothing);
      expect(find.text('Before'), findsNothing);
      title = 'Fresh';
      chat.connected = true;
      chat.setForeground(true);
      await tester.pumpAndSettle();
      expect(find.text('Fresh'), findsOneWidget);
    },
  );
  for (final (change, copy) in [
    ('unchanged', false),
    ('unchanged', true),
    ('url', false),
    ('removed', true),
    ('folder', false),
    ('role scope', true),
    ('item revision', false),
    ('file', true),
    ('offline', false),
  ]) {
    testWidgets(
      'without a hint, ${copy ? 'copy' : 'open'} waits for the current authorized link ($change)',
      (tester) async {
        const link = 'https://example.invalid/guide';
        final old = {
          'folders': [folder('a', 'Internal', 4)],
          'items': [item(8, url: link)],
        };
        final lastRead = Completer<Json>();
        var reads = 0;
        await showCatalog(tester, () => ++reads == 1 ? old : lastRead.future);
        final (:launched, :copied) = observePlatform(tester);
        await tester.tap(find.text('Internal'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Инструкция'));
        await tester.pumpAndSettle();
        await tester.tap(find.text(copy ? 'Копировать' : 'Открыть в браузере'));
        await tester.pump();
        expect(
          reads,
          2,
          reason: 'cached metadata is not authority to leave the app',
        );
        expect(launched, isEmpty);
        expect(copied, isEmpty);
        if (change == 'offline') {
          lastRead.completeError(const ClientError('Нет связи.', 503));
        } else {
          final destination = change == 'folder' ? 'b' : 'a';
          lastRead.complete({
            'folders': [
              folder(
                destination,
                'Internal',
                4,
                department: change == 'role scope' ? '#ops' : null,
              ),
            ],
            'items': [
              if (change != 'removed')
                {
                  ...item(
                    change == 'item revision' ? 9 : 8,
                    url: change == 'url'
                        ? 'https://example.invalid/updated'
                        : link,
                    file: change == 'file'
                        ? {'id': 'new', 'name': 'new.txt', 'size': 1}
                        : null,
                  ),
                  'folderId': destination,
                },
            ],
          });
        }
        await tester.pumpAndSettle();
        expect(launched, change == 'unchanged' && !copy ? [link] : isEmpty);
        expect(copied, change == 'unchanged' && copy ? [link] : isEmpty);
        if (change == 'offline') {
          expect(find.text('Internal'), findsNothing);
          expect(find.text('Нет связи.'), findsOneWidget);
        }
        if (change != 'unchanged' && change != 'offline') {
          expect(
            find.textContaining('Проверьте обновлённый каталог'),
            findsOneWidget,
          );
        }
      },
    );
  }
  for (final copy in [false, true]) {
    testWidgets(
      'catalog invalidation dismisses the old link and prevents ${copy ? 'copy' : 'launch'}',
      (tester) async {
        var link = 'https://example.invalid/old';
        final (:chat, api: _) = await showCatalog(
          tester,
          () => {
            'folders': [folder('a', 'Internal', 4)],
            'items': [item(8, url: link)],
          },
        );
        final (:launched, :copied) = observePlatform(tester);
        await tester.tap(find.text('Internal'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Инструкция'));
        await tester.pumpAndSettle();
        expect(find.text(link), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(SelectableText),
          ),
          findsNothing,
          reason: 'link copies go through the checked action, not an unchecked selection menu',
        );
        link = 'https://example.invalid/new';
        await chat.refreshDirectory(); // the existing invalidation signal
        await tester.pumpAndSettle();
        final action = find.text(copy ? 'Копировать' : 'Открыть в браузере');
        if (action.evaluate().isNotEmpty) {
          await tester.tap(action);
          await tester.pumpAndSettle();
        }
        expect(launched, isEmpty);
        expect(copied, isEmpty);
        expect(find.text('https://example.invalid/old'), findsNothing);
        await tester.tap(find.text('Инструкция'));
        await tester.pumpAndSettle();
        expect(find.text(link), findsOneWidget);
        await tester.tap(action);
        await tester.pumpAndSettle();
        expect(copy ? copied : launched, [link]);
      },
    );
  }

  testWidgets(
    'invalidation during download never passes stale bytes to the save dialog',
    (tester) async {
      final original = FilePickerPlatform.instance, picker = SavePicker();
      FilePickerPlatform.instance = picker;
      addTearDown(() => FilePickerPlatform.instance = original);
      final api = DownloadFixture(), chat = api.asUser();
      addTearDown(chat.dispose);
      var id = 'first';
      api.onGet = (p, _) => p == '/api/directory'
          ? api.directory
          : {
              'files': [
                {'id': id, 'name': '$id.txt', 'size': 1},
              ],
            };
      await chat.refreshDirectory();
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Resources(chat: chat),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('first.txt'));
      await tester.pump();
      expect(api.requested, ['first']);
      id = 'second';
      await chat.refreshDirectory();
      api.next.complete(Uint8List.fromList([1]));
      await tester.pumpAndSettle();
      expect(picker.names, isEmpty);
      api.next = Completer<Uint8List>()..complete(Uint8List.fromList([2]));
      await tester.tap(find.text('second.txt'));
      await tester.pumpAndSettle();
      expect(api.requested, ['first', 'second']);
      expect(picker.names, ['second.txt']);
    },
  );
}
