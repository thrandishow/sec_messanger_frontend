import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shifr_client/api.dart';

import 'resource_concurrency_test.dart' show editRow, folder, item, showCatalog;

void main() {
  for (final denied in [false, true]) {
    testWidgets(
      'replacing a link in the same folder confirms both URLs and its immutable audience (denied: $denied)',
      (tester) async {
        const old = 'https://example.invalid/guide?doc=one',
            replacement = 'https://example.invalid/guide?doc=two';
        final (:api, chat: _) = await showCatalog(
          tester,
          () => {
            'folders': [folder('exact-folder', 'Планы', 4, department: '#ops')],
            'items': [
              {...item(7, url: old), 'folderId': 'exact-folder'},
            ],
          },
        );
        await tester.tap(find.text('Планы'));
        await tester.pumpAndSettle();
        await editRow(tester, 'Инструкция');
        await tester.enterText(
          find.widgetWithText(TextFormField, old),
          replacement,
        );
        await tester.tap(find.text('Сохранить'));
        await tester.pumpAndSettle();
        expect(
          api.posts,
          isEmpty,
          reason: 'unchanged title/folder cannot authorize the new URL',
        );
        final confirm = find.widgetWithText(AlertDialog, 'Подтвердить');
        for (final text in [old, replacement, 'exact-folder', '#ops']) {
          expect(
            find.descendant(of: confirm, matching: find.textContaining(text)),
            findsWidgets,
          );
        }
        await tester.tap(find.text('Не менять'));
        await tester.pumpAndSettle();
        expect(api.posts, isEmpty);
        await tester.tap(find.text('Сохранить'));
        await tester.pumpAndSettle();
        if (denied) {
          final get = api.onGet!;
          api.onGet = (p, q) => p == '/api/directory'
              ? throw const ClientError('Нет доступа.', 403)
              : get(p, q);
        }
        await tester.tap(find.text('Подтвердить'));
        await tester.pumpAndSettle();
        if (denied) {
          expect(api.posts, isEmpty);
          expect(
            find.text('Сохранить'),
            findsNothing,
            reason: 'denied consent cannot be retried from this form',
          );
          expect(find.textContaining('Недостаточно прав'), findsOneWidget);
          return;
        }
        expect(api.posts.single.body['url'], replacement);
        expect(api.posts.single.body['folderId'], 'exact-folder');
        expect(api.posts.single.body['expectedRevision'], 7);
      },
    );
  }
  testWidgets(
    'renaming a stored file preserves the original comma-bearing tags and scope',
    (tester) async {
      const storedTags = ['law, policy', 'Read Me'];
      final (:api, chat: _) = await showCatalog(
        tester,
        () => {
          'folders': [folder('a', 'Internal', 4, department: '#ops')],
          'items': [
            {
              ...item(7, file: {'id': 'stored', 'name': 'old.txt', 'size': 1}),
              'tags': storedTags,
            },
          ],
        },
      );
      await tester.tap(find.text('Internal'));
      await tester.pumpAndSettle();
      await editRow(tester, 'Инструкция');
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Название'),
        'Renamed',
      );
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      final body = api.posts.single.body;
      expect(
        body['tags'],
        storedTags,
        reason: 'untouched tags are not a comma-separated import',
      );
      expect(body['fileId'], 'stored');
      expect(body.containsKey('url'), isFalse);
      expect(body['folderId'], 'a');
      expect(body['expectedFolderRevision'], 4);
      expect(body['expectedRevision'], 7);
      expect(api.uploads, isEmpty);
    },
  );
  for (final announced in [true, false]) {
    for (final kind in ['folder', 'link', 'stored file']) {
      testWidgets(
        'a directory rename before Save requires a fresh $kind audience (hint: $announced)',
        (tester) async {
          final (:api, :chat) = await showCatalog(
            tester,
            () => {
              'folders': [folder('a', 'Internal', 4, department: '#ops')],
              'items': [
                kind == 'stored file'
                    ? item(
                        7,
                        file: {'id': 'stored', 'name': 'old.txt', 'size': 1},
                      )
                    : item(7, url: 'https://example.invalid/a'),
              ],
            },
          );
          if (kind == 'folder') {
            await tester.tap(find.byTooltip('Новая папка'));
            await tester.pumpAndSettle();
            await tester.enterText(
              find.widgetWithText(TextFormField, 'Название'),
              'Draft',
            );
            await tester.tap(find.widgetWithText(ChoiceChip, 'Операции'));
          } else {
            await tester.tap(find.text('Internal'));
            await tester.pumpAndSettle();
            await editRow(tester, 'Инструкция');
            expect(find.text('Кому доступно: Операции'), findsOneWidget);
          }
          // Same folder/item revision and channel. The old label now names another department.
          api.directory['departments'] = [
            {'channel': '#ops', 'name': 'Запад'},
            {'channel': '#twin', 'name': 'Запад'},
            {'channel': '#other', 'name': 'Операции'},
          ];
          if (announced) await chat.refreshDirectory();
          await tester.pumpAndSettle();
          await tester.tap(find.text('Сохранить'));
          await tester.pumpAndSettle();
          expect(
            api.posts,
            isEmpty,
            reason: 'never publish under the old audience label',
          );
          expect(api.uploads, isEmpty);
          expect(find.textContaining('Откройте форму заново'), findsOneWidget);
          if (kind == 'folder') {
            await tester.tap(find.byTooltip('Новая папка'));
            await tester.pumpAndSettle();
            await tester.enterText(
              find.widgetWithText(TextFormField, 'Название'),
              'Reviewed',
            );
            await tester.tap(find.widgetWithText(ChoiceChip, 'Запад (#ops)'));
          } else {
            await editRow(tester, 'Инструкция');
            expect(find.text('Кому доступно: Запад (#ops)'), findsOneWidget);
          }
          await tester.tap(find.text('Сохранить'));
          await tester.pumpAndSettle();
          final body = api.posts.single.body;
          if (kind == 'folder') {
            expect(body['department'], '#ops');
          } else {
            expect(body['folderId'], 'a');
            expect(body['expectedFolderRevision'], 4);
            expect(body['expectedRevision'], 7);
            expect(
              kind == 'link' ? body['url'] : body['fileId'],
              kind == 'link' ? 'https://example.invalid/a' : 'stored',
            );
          }
        },
      );
    }
  }
}
