import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shifr_client/api.dart';

import 'resource_concurrency_test.dart' show showCatalog, folder, item;

Future<void> requestDelete(WidgetTester tester, String title) async {
  await tester.tap(
    find.descendant(
      of: find.widgetWithText(ListTile, title),
      matching: find.byTooltip('Управление'),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.widgetWithText(PopupMenuItem<String>, 'Удалить'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'an open management menu is discarded when its catalog rows change',
    (tester) async {
      var current = 'Before';
      final (:api, :chat) = await showCatalog(
        tester,
        () => {
          'folders': [folder('a', current, 4)],
          'items': [],
        },
      );
      await tester.tap(find.byTooltip('Управление'));
      await tester.pumpAndSettle();
      expect(find.text('Удалить'), findsOneWidget);
      current = 'After';
      await chat.refreshDirectory();
      await tester.pumpAndSettle();
      expect(find.text('Удалить'), findsNothing);
      expect(find.text('After'), findsOneWidget);
      expect(api.posts, isEmpty);
    },
  );

  testWidgets(
    'a delete confirmation cannot act after the row leaves the visible catalog',
    (tester) async {
      var visible = true;
      final (:api, :chat) = await showCatalog(
        tester,
        () => {
          'folders': [if (visible) folder('a', 'Internal', 4)],
          'items': [],
        },
      );
      await requestDelete(tester, 'Internal');
      visible = false;
      await chat.refreshDirectory();
      await tester.pumpAndSettle();
      final yes = find.widgetWithText(FilledButton, 'Удалить');
      if (yes.evaluate().isNotEmpty) {
        await tester.tap(yes);
        await tester.pumpAndSettle();
      }
      expect(api.posts, isEmpty);
      expect(find.byType(AlertDialog), findsNothing);
    },
  );

  for (final (status, code, advice) in [
    (403, 'FORBIDDEN', 'Недостаточно прав'),
    (404, 'NOT_FOUND', 'обновление сервера'),
    (405, 'METHOD_NOT_ALLOWED', 'обновление сервера'),
    (501, 'NOT_IMPLEMENTED', 'обновление сервера'),
    (409, 'STALE_RESOURCE', 'перед повторным удалением'),
    (409, 'FOLDER_NOT_EMPTY', 'перенесите'),
  ]) {
    testWidgets(
      'delete refusal $code reloads for review, explains the next step, and never retries',
      (tester) async {
        var reads = 0;
        final (:api, chat: _) = await showCatalog(
          tester,
          () => {
            'folders': [
              folder('a', ++reads == 1 ? 'Initial' : 'Current', reads),
            ],
            'items': [],
          },
        );
        api.onPost = (p, b) =>
            throw ClientError('Запрос отклонён.', status, code);
        await requestDelete(tester, 'Initial');
        await tester.tap(find.widgetWithText(FilledButton, 'Удалить'));
        await tester.pumpAndSettle();
        expect(find.textContaining(advice), findsOneWidget);
        expect(find.text('Current'), findsOneWidget);
        expect(
          api.posts.single.path,
          '/api/resources/folders/a/delete-if-current',
        );
        expect(api.posts.single.body, {'expectedRevision': 1});
      },
    );
  }

  testWidgets(
    'a flat legacy document remains read-only beside structured rows',
    (tester) async {
      final (:api, chat: _) = await showCatalog(
        tester,
        () => {
          'folders': [folder('a', 'Internal', 4)],
          'items': [],
          'files': [
            {'id': 'flat', 'name': 'flat.txt', 'size': 1},
          ],
        },
      );
      final flat = find.widgetWithText(ListTile, 'flat.txt');
      expect(flat, findsOneWidget);
      expect(
        find.descendant(of: flat, matching: find.byTooltip('Удалить документ')),
        findsNothing,
      );
      expect(api.posts, isEmpty);
    },
  );

  testWidgets(
    'a row without a revision cannot be deleted until reviewed from an updated catalog',
    (tester) async {
      final row = folder('a', 'Internal', 4)..remove('revision');
      final (:api, chat: _) = await showCatalog(
        tester,
        () => {
          'folders': [row],
          'items': [],
        },
      );
      await requestDelete(tester, 'Internal');
      expect(find.textContaining('Обновите каталог'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, 'Удалить'), findsNothing);
      expect(api.posts, isEmpty);
    },
  );

  for (final isFolder in [false, true]) {
    final collection = isFolder ? 'folders' : 'items';
    testWidgets(
      'confirmed $collection delete sends only the displayed row revision to the safe route',
      (tester) async {
        final parent = folder('a', 'Internal', 4);
        final doc = item(8, url: 'https://example.invalid/guide')
          ..['id'] = 'm/1';
        final row = isFolder ? parent : doc;
        final (:api, chat: _) = await showCatalog(
          tester,
          () => {
            'folders': [parent],
            'items': [if (!isFolder) doc],
          },
        );
        if (!isFolder) {
          await tester.tap(find.text('Internal'));
          await tester.pumpAndSettle();
        }
        await requestDelete(tester, isFolder ? 'Internal' : 'Инструкция');
        expect(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.textContaining('Internal · Общее пространство'),
          ),
          findsOneWidget,
        );
        row['revision'] = 99;
        expect(api.posts, isEmpty);
        await tester.tap(find.widgetWithText(FilledButton, 'Удалить'));
        await tester.pumpAndSettle();
        expect(
          api.posts.single.path,
          '/api/resources/$collection/${isFolder ? 'a' : 'm%2F1'}/delete-if-current',
        );
        expect(api.posts.single.body, {'expectedRevision': isFolder ? 4 : 8});
      },
    );
  }
}
