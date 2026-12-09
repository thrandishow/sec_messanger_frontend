import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shifr_client/api.dart';
import 'package:shifr_client/design.dart';
import 'package:shifr_client/organization.dart';

import 'workspace_fixture.dart';

void main() {
  testWidgets(
    'roster identifies department names and reports when an account must sign in again',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser('admin');
      addTearDown(chat.dispose);
      api.onGet = (p, _) => p == '/api/directory'
          ? api.directory
          : {
              'users': [
                {
                  'id': 'employee/test',
                  'nickname': 'bob',
                  'role': 'member',
                  'active': 0,
                  'departments': ['#ops'],
                },
              ],
              'departments': api.directory['departments'],
            };
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Organization(chat: chat),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Сотрудник · Операции · Заблокирован'), findsOneWidget);
      await tester.tap(find.text('bob'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byType(TextFormField),
        'new-fixture-passphrase',
      );
      await tester.pump();
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(api.posts.single.path, '/api/admin/users/employee%2Ftest');
      expect(api.posts.single.body, {'password': 'new-fixture-passphrase'});
      expect(find.textContaining('войти заново'), findsOneWidget);
    },
  );

  testWidgets(
    'same-name departments have distinct addresses; reverting a change sends nothing',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser('admin');
      addTearDown(chat.dispose);
      api.onGet = (p, _) => p == '/api/directory'
          ? api.directory
          : {
              'users': [
                {
                  'id': 'u2',
                  'nickname': 'bob',
                  'role': 'member',
                  'active': 1,
                  'departments': ['#east'],
                },
              ],
              'departments': [
                {'channel': '#east', 'name': 'Операции'},
                {'channel': '#west', 'name': 'Операции'},
              ],
            };
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Organization(chat: chat),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('bob'));
      await tester.pumpAndSettle();
      final east = find.widgetWithText(CheckboxListTile, '#east');
      final west = find.widgetWithText(CheckboxListTile, '#west');
      expect(east, findsOneWidget);
      expect(tester.widget<CheckboxListTile>(east).value, isTrue);
      expect(tester.widget<CheckboxListTile>(west).value, isFalse);
      final save = find.widgetWithText(FilledButton, 'Сохранить');
      expect(tester.widget<FilledButton>(save).onPressed, isNull);
      await tester.ensureVisible(west);
      await tester.tap(west);
      await tester.pump();
      expect(tester.widget<FilledButton>(save).onPressed, isNotNull);
      await tester.tap(west);
      await tester.pump();
      expect(tester.widget<FilledButton>(save).onPressed, isNull);
      expect(api.posts, isEmpty);
      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
      expect(api.posts, isEmpty);
    },
  );

  testWidgets(
    'a revoked session cannot leave an audit page visible or apply a late response',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser('admin');
      addTearDown(chat.dispose);
      final pending = Completer<Json>();
      var pages = 0;
      api.onGet = (p, _) => p == '/api/admin/users'
          ? {'users': [], 'departments': []}
          : ++pages == 1
          ? {
              'entries': [
                {
                  'id': 2,
                  'nickname': 'admin',
                  'subject': 'Первый',
                  'ip': 'local',
                  'action': 'auth.logout',
                  'time': '2026-01-02T03:04:05Z',
                },
              ],
              'nextBefore': 2,
            }
          : pending.future;
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Organization(chat: chat),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Аудит'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Более ранние события'));
      await tester.pump();
      api.onUnauthorized!();
      await tester.pump();
      expect(find.textContaining('Первый'), findsNothing);
      pending.complete({
        'entries': [
          {
            'id': 1,
            'nickname': 'admin',
            'subject': 'Поздний',
            'ip': 'local',
            'action': 'auth.login',
            'time': '2026-01-02T03:04:05Z',
          },
        ],
        'nextBefore': null,
      });
      await tester.pumpAndSettle();
      expect(find.textContaining('Поздний'), findsNothing);
      expect(find.text('Аудит'), findsNothing);
    },
  );

  testWidgets(
    'audit exposes readable actions, older cursor and refreshed empty state',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser('admin');
      addTearDown(chat.dispose);
      var refreshed = false;
      api.onGet = (path, q) {
        if (path == '/api/admin/users') return {'users': [], 'departments': []};
        expect(path, '/api/admin/audit');
        final older = q?['before'] != null;
        if (older) expect(q!['before'], '18');
        return {
          'entries': [
            if (!refreshed)
              {
                'id': older ? 17 : 18,
                'time': '2026-01-02T03:04:05Z',
                'action': older ? 'room.create' : 'auth.login_failed',
                'nickname': null,
                'ip': 'local',
                'subject': 'alice',
              },
          ],
          'nextBefore': !older && !refreshed ? 18 : null,
        };
      };
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Organization(chat: chat),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Аудит'));
      await tester.pumpAndSettle();
      expect(find.text('Неудачный вход'), findsOneWidget);
      expect(find.textContaining('Неавторизован'), findsOneWidget);
      await tester.tap(find.text('Более ранние события'));
      await tester.pumpAndSettle();
      expect(find.text('Создание комнаты'), findsOneWidget);
      expect(find.text('Неудачный вход'), findsOneWidget);
      refreshed = true;
      await tester.tap(find.byTooltip('Обновить'));
      await tester.pumpAndSettle();
      expect(find.text('Журнал пока пуст.'), findsOneWidget);
      expect(find.text('Неудачный вход'), findsNothing);
    },
  );

  testWidgets(
    'a conflicting membership update reloads the roster before another edit',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser('admin');
      addTearDown(chat.dispose);
      var reads = 0;
      api.onGet = (_, _) => {
        'users': [
          {
            'id': 'u2',
            'nickname': 'bob',
            'role': 'member',
            'active': 1,
            'departments': ++reads == 1 ? ['#ops'] : [],
          },
        ],
        'departments': [
          {'channel': '#ops', 'name': 'Операции'},
        ],
      };
      api.onPost = (_, _) =>
          throw const ClientError('Состав изменился.', 409, 'STALE_MEMBERSHIP');
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Organization(chat: chat),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('bob'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(CheckboxListTile, 'Операции'));
      await tester.pump();
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(reads, 2);
      expect(api.posts.length, 1);
      await tester.tap(find.text('bob'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<CheckboxListTile>(
              find.widgetWithText(CheckboxListTile, 'Операции'),
            )
            .value,
        isFalse,
      );
    },
  );

  testWidgets('renaming a department leaves a concurrent roster edit intact', (
    tester,
  ) async {
    final api = WorkspaceFixture(), chat = api.asUser('admin');
    addTearDown(chat.dispose);
    var currentName = 'Операции';
    final currentMembers = <String>{};
    api.onGet = (p, _) => p == '/api/directory'
        ? api.directory
        : {
            'users': [
              {
                'id': 'employee/2',
                'nickname': 'bob',
                'role': 'member',
                'active': 1,
                'departments': [
                  if (currentMembers.contains('employee/2')) '#ops',
                ],
              },
            ],
            'departments': [
              {'channel': '#ops', 'name': currentName},
            ],
          };
    api.onPost = (_, body) {
      if (body.containsKey('name')) currentName = body['name'] as String;
      if (body.containsKey('members')) {
        currentMembers
          ..clear()
          ..addAll((body['members'] as List).cast<String>());
      }
      return {};
    };
    await tester.pumpWidget(
      MaterialApp(
        theme: appTheme(),
        home: Organization(chat: chat),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Отделы').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text(currentName));
    await tester.pumpAndSettle();
    final save = find.widgetWithText(FilledButton, 'Сохранить');
    final field = find.widgetWithText(TextFormField, 'Название');
    expect(tester.widget<FilledButton>(save).onPressed, isNull);
    await tester.enterText(field, 'Новое название');
    await tester.pump();
    await tester.enterText(field, 'Операции');
    await tester.pump();
    expect(tester.widget<FilledButton>(save).onPressed, isNull);
    currentMembers.add('employee/2'); // Another admin changed only membership.
    await tester.enterText(field, 'Архив');
    await tester.pump();
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(api.posts.single.body, {'name': 'Архив'});
    expect(currentName, 'Архив');
    expect(currentMembers, {'employee/2'});
  });

  testWidgets(
    'admin edits complete membership from both sides with encoded dept address',
    (tester) async {
      final api = WorkspaceFixture(), chat = api.asUser('admin');
      addTearDown(chat.dispose);
      api.onGet = (path, _) => path == '/api/directory'
          ? api.directory
          : {
              'users': [
                {
                  'id': 'u1',
                  'nickname': 'alice',
                  'role': 'admin',
                  'active': 1,
                  'departments': ['#ops'],
                },
                {
                  'id': 'u2',
                  'nickname': 'bob',
                  'role': 'member',
                  'active': 1,
                  'departments': ['#tech'],
                },
              ],
              'departments': [
                {'channel': '#ops', 'name': 'Операции'},
                {'channel': '#tech', 'name': 'Технологии'},
              ],
            };
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Organization(chat: chat),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('bob'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(CheckboxListTile, 'Операции'));
      await tester.pump();
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(api.posts.first.path, '/api/admin/users/u2');
      expect(api.posts.first.body, {
        'departments': unorderedEquals(['#tech', '#ops']),
        'expectedDepartments': ['#tech'],
      });
      await tester.tap(find.text('Отделы').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Операции').last);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<CheckboxListTile>(
              find.widgetWithText(CheckboxListTile, 'alice'),
            )
            .value,
        isTrue,
      );
      await tester.tap(find.widgetWithText(CheckboxListTile, 'bob'));
      await tester.pump();
      final saveDepartment = find.widgetWithText(FilledButton, 'Сохранить');
      expect(tester.widget<FilledButton>(saveDepartment).onPressed, isNotNull);
      await tester.tap(saveDepartment);
      await tester.pumpAndSettle();
      expect(api.posts.last.path, '/api/admin/departments/%23ops');
      expect(
        api.server.replace(path: api.posts.last.path).pathSegments.last,
        '#ops',
      );
      expect(api.posts.last.body, {
        'members': unorderedEquals(['u1', 'u2']),
        'expectedMembers': ['u1'],
      });
    },
  );
}
