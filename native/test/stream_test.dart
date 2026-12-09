import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shifr_client/api.dart';

import 'workspace_fixture.dart';

class FixtureSocket extends Fake implements WebSocket {
  final frames = StreamController<dynamic>.broadcast(sync: true);
  final sent = <Json>[];
  @override
  int get readyState => frames.isClosed ? WebSocket.closed : WebSocket.open;
  @override
  StreamSubscription<dynamic> listen(
    void Function(dynamic)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => frames.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
  @override
  void add(dynamic data) => sent.add(jsonDecode(data as String) as Json);
  @override
  Future<void> close([int? code, String? reason]) => frames.close();
  void receive(Json data) => frames.add(jsonEncode(data));
}

class SocketFixture extends WorkspaceFixture {
  final FixtureSocket Function() _newSocket;
  SocketFixture([this._newSocket = FixtureSocket.new]);
  late FixtureSocket socket = _newSocket();
  @override
  Future<WebSocket> connect() async {
    if (socket.frames.isClosed) socket = _newSocket();
    return socket;
  }
}

void main() {
  testWidgets(
    'hints resync active history and activity, never request unrelated ids',
    (tester) async {
      final api = SocketFixture(), chat = api.asUser();
      addTearDown(chat.dispose);
      await chat.start();
      await chat.refreshDirectory();
      chat.connected = true;
      api.history = {
        'messages': [msg(51)],
        'nextBefore': null,
      };
      chat.open('#team');
      await tester.pump();
      api.gets.clear();
      api.posts.clear();
      api.socket.receive({
        'type': 'activity_changed',
        'ids': [51, 990],
      });
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        api.posts
            .where((c) => c.path == '/api/messages/activity')
            .map((c) => c.body['ids']),
        [
          [51],
        ],
      );
      api.socket.receive({'type': 'resync'});
      await tester.pump();
      expect(api.gets, containsAll(['/api/directory', '/api/history']));
      api.directory['channels'] = [];
      api.socket.receive({'type': 'directory_changed'});
      await tester.pump();
      expect(chat.active, isNull);
      api.socket.receive({'type': 'message', ...msg(52)});
      expect(chat.threads.containsKey('#team'), isFalse);
    },
  );

  testWidgets('an unauthorized refresh terminates the current session', (
    tester,
  ) async {
    var expired = 0;
    final api = SocketFixture(), chat = api.asUser('member', () => expired++);
    addTearDown(chat.dispose);
    await chat.start();
    api.onGet = (_, _) => throw const ClientError('expired', 401);
    api.socket.receive({'type': 'resync'});
    await tester.pump();
    expect(expired, 1);
  });
}
