import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shifr_client/api.dart';

import 'workspace_fixture.dart';

void main() {
  test(
    'slow directory cannot restore access after a newer directory refresh',
    () async {
      final api = WorkspaceFixture(), chat = api.asUser();
      addTearDown(chat.dispose);
      final slow = Completer<Json>();
      var calls = 0;
      api.onGet = (_, _) =>
          ++calls == 1 ? slow.future : {...api.directory, 'channels': []};
      final earlier = chat.refreshDirectory();
      await chat.refreshDirectory();
      slow.complete(api.directory);
      await earlier;
      expect(chat.threads, isEmpty);
    },
  );
}
