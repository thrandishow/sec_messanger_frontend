import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shifr_client/api.dart';
import 'package:shifr_client/chat.dart';
import 'package:shifr_client/design.dart';
import 'package:shifr_client/resources.dart';

import 'workspace_fixture.dart';

Json folder(String id, String name, int revision, {String? department}) => {
  'id': id,
  'name': name,
  'revision': revision,
  'department': department,
  'position': 0,
};

Json item(int revision, {String? url, Json? file}) => {
  'id': 'doc',
  'folderId': 'a',
  'title': 'Инструкция',
  'description': '',
  'tags': <String>[],
  'type': file == null ? 'Ссылка' : 'Файл',
  'position': 0,
  'url': url,
  'file': file,
  'revision': revision,
};

Future<({WorkspaceFixture api, Chat chat})> showCatalog(
  WidgetTester tester,
  FutureOr<Json> Function() catalog,
) async {
  final api = WorkspaceFixture(), chat = api.asUser('moderator');
  addTearDown(chat.dispose);
  api.onGet = (path, _) => switch (path) {
    '/api/directory' => api.directory,
    '/api/resources' => catalog(),
    _ => throw StateError('Unexpected GET $path'),
  };
  await chat.refreshDirectory();
  await tester.pumpWidget(
    MaterialApp(
      theme: appTheme(),
      home: Resources(chat: chat),
    ),
  );
  await tester.pumpAndSettle();
  return (api: api, chat: chat);
}

Future<void> editRow(WidgetTester tester, String title) async {
  await tester.tap(
    find.descendant(
      of: find.widgetWithText(ListTile, title),
      matching: find.byTooltip('Управление'),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.text('Изменить'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'a deleted resource closes the stale editor and reloads instead of allowing an obsolete retry',
    (tester) async {
      var removed = false;
      final (:api, chat: _) = await showCatalog(
        tester,
        () => {
          'folders': [if (!removed) folder('a', 'Архив', 5)],
          'items': [],
        },
      );
      await editRow(tester, 'Архив');
      api.onPost = (p, b) {
        removed = true;
        throw const ClientError('Нет доступа', 404, 'NOT_FOUND');
      };
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('Архив'), findsNothing);
      expect(api.posts, hasLength(1));
    },
  );

  testWidgets(
    'publishing a folder requires choosing its audience; scope changes need separate consent',
    (tester) async {
      final (:api, chat: _) = await showCatalog(
        tester,
        () => {
          'folders': [folder('a', 'Архив', 5, department: '#ops')],
          'items': [],
        },
      );
      await tester.tap(find.byTooltip('Новая папка'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Название'),
        'Моя папка',
      );
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(api.posts, isEmpty);
      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
      await editRow(tester, 'Архив');
      await tester.tap(find.widgetWithText(ChoiceChip, 'Общее пространство'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(api.posts, isEmpty);
      expect(find.textContaining('Вся организация'), findsOneWidget);
      await tester.tap(find.text('Не менять'));
      await tester.pumpAndSettle();
      expect(api.posts, isEmpty);
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Подтвердить'));
      await tester.pumpAndSettle();
      expect(api.posts.single.body['department'], isNull);
    },
  );
  testWidgets(
    'folder update keeps the revision of the audience opened in the form',
    (tester) async {
      final original = folder('a', 'Отчёты', 12, department: '#ops');
      final (:api, :chat) = await showCatalog(
        tester,
        () => {
          'folders': [original],
          'items': [],
        },
      );
      await editRow(tester, 'Отчёты');
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Название'),
        'Планы',
      );

      original.addAll({'department': null, 'revision': 13});
      await chat.refreshDirectory();
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, 'Операции'))
            .selected,
        isTrue,
      );
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(api.posts.single.path, '/api/resources/folders/a');
      expect(api.posts.single.body, {
        'name': 'Планы',
        'position': 0,
        'department': '#ops',
        'expectedRevision': 12,
      });
    },
  );

  testWidgets(
    'moving an item publishes only the source and destination audience shown in the editor',
    (tester) async {
      final from = folder('a', 'Архив', 3),
          to = folder('b', 'Справочник', 7, department: '#ops'),
          file = <String, dynamic>{
            'id': 'old',
            'name': 'Исходный.pdf',
            'size': 1,
          },
          original = item(11, file: file);
      final (:api, :chat) = await showCatalog(
        tester,
        () => {
          'folders': [from, to],
          'items': [original],
        },
      );
      await tester.tap(find.text('Архив'));
      await tester.pumpAndSettle();
      await editRow(tester, 'Инструкция');

      // The catalog changes under the open form, including the attachment itself.
      original['revision'] = 12;
      file.addAll({'id': 'new', 'name': 'Замена.pdf'});
      to.addAll({'department': null, 'revision': 8});
      await chat.refreshDirectory();
      await tester.pumpAndSettle();
      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('Справочник').last);
      await tester.pumpAndSettle();
      expect(find.text('Кому доступно: Операции'), findsOneWidget);
      expect(find.text('Исходный.pdf'), findsOneWidget);
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(api.posts, isEmpty);
      expect(
        find.textContaining('Материал станет доступен: Операции'),
        findsOneWidget,
      );
      await tester.tap(find.text('Подтвердить'));
      await tester.pumpAndSettle();
      expect(api.uploads, isEmpty);
      expect(api.posts.single.path, '/api/resources/items/doc');
      expect(api.posts.single.body, {
        'expectedRevision': 11,
        'folderId': 'b',
        'expectedFolderRevision': 7,
        'fileId': 'old',
        'title': 'Инструкция',
        'description': '',
        'tags': [],
        'type': 'Файл',
        'position': 0,
      });
    },
  );

  testWidgets(
    'an unversioned destination cannot be published from an open form, even after refresh',
    (tester) async {
      final target = folder('a', 'Архив', 1)..remove('revision');
      final (:api, :chat) = await showCatalog(
        tester,
        () => {
          'folders': [target],
          'items': [],
        },
      );
      await tester.tap(find.byTooltip('Добавить ресурс'));
      await tester.pumpAndSettle();
      final save = find.widgetWithText(FilledButton, 'Сохранить');
      expect(tester.widget<FilledButton>(save).onPressed, isNull);
      expect(find.textContaining('Обновите каталог'), findsOneWidget);

      target['revision'] = 5;
      await chat.refreshDirectory();
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(save).onPressed, isNull);
      await tester.tap(find.text('Обновить каталог'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(api.gets.where((p) => p == '/api/resources'), hasLength(3));
      expect(api.posts, isEmpty);
      expect(api.uploads, isEmpty);

      await tester.tap(find.byTooltip('Добавить ресурс'));
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(save).onPressed, isNotNull);
      expect(find.textContaining('Обновите каталог'), findsNothing);
    },
  );

  testWidgets(
    '409 STALE_RESOURCE discards the edit and requires reopening the changed audience and source',
    (tester) async {
      final old = {
        'folders': [folder('a', 'Архив', 3, department: '#ops')],
        'items': [item(11, url: 'https://example.invalid/old')],
      };
      final reload = Completer<Json>();
      var reads = 0;
      final (:api, chat: _) = await showCatalog(
        tester,
        () => ++reads == 1 ? old : reload.future,
      );
      api.onPost = (_, _) {
        if (api.posts.length == 1) {
          throw const ClientError('Conflict', 409, 'STALE_RESOURCE');
        }
        return {};
      };
      await tester.tap(find.text('Архив'));
      await tester.pumpAndSettle();
      await editRow(tester, 'Инструкция');
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Название'),
        'Моя правка',
      );
      await tester.tap(find.text('Сохранить'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(reads, 2);
      expect(find.byType(AlertDialog), findsNothing);
      expect(
        find.byTooltip('Управление'),
        findsNothing,
        reason: 'hide old rows during the reload',
      );
      expect(find.textContaining('Откройте форму заново'), findsOneWidget);

      reload.complete({
        'folders': [folder('a', 'Архив', 4)],
        'items': [
          item(
            12,
            file: {'id': 'new-file', 'name': 'Проверить.pdf', 'size': 1},
          ),
        ],
      });
      await tester.pumpAndSettle();
      expect(api.posts, hasLength(1));
      expect(find.text('Сохранить'), findsNothing);
      await editRow(tester, 'Инструкция');
      expect(find.text('Кому доступно: Общее пространство'), findsOneWidget);
      expect(find.text('Проверить.pdf'), findsOneWidget);
      expect(find.text('Моя правка'), findsNothing);
      expect(
        api.posts,
        hasLength(1),
        reason: 'opening for review is not consent to publish',
      );
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(api.posts, hasLength(2));
      expect(api.posts.last.body['expectedRevision'], 12);
      expect(api.posts.last.body['expectedFolderRevision'], 4);
      expect(api.posts.last.body['fileId'], 'new-file');
      expect(api.posts.last.body.containsKey('url'), isFalse);
    },
  );

  testWidgets(
    'back during a pending folder save cannot lose a stale conflict or reopen the old form',
    (tester) async {
      final response = Completer<Json>();
      var reads = 0;
      final (:api, chat: _) = await showCatalog(
        tester,
        () => {
          'folders': [
            folder(
              'a',
              'Отчёты',
              ++reads,
              department: reads == 1 ? '#ops' : '#legal',
            ),
          ],
          'items': [],
        },
      );
      api.onPost = (_, _) => response.future;
      await editRow(tester, 'Отчёты');
      await tester.tap(find.text('Сохранить'));
      await tester.pump();
      await tester.tap(find.widgetWithText(ChoiceChip, 'Общее пространство'));
      await tester.pump();
      expect(
        tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, 'Операции'))
            .selected,
        isTrue,
        reason: 'do not change the displayed audience of an in-flight save',
      );
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);

      response.completeError(
        const ClientError('Conflict', 409, 'STALE_RESOURCE'),
      );
      await tester.pumpAndSettle();
      expect(reads, 2);
      expect(api.posts, hasLength(1));
      expect(find.byType(AlertDialog), findsNothing);
      await editRow(tester, 'Отчёты');
      // A changed audience still has to be identified if it has no directory label.
      expect(
        tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '#legal'))
            .selected,
        isTrue,
      );
      expect(api.posts, hasLength(1));
    },
  );
}
