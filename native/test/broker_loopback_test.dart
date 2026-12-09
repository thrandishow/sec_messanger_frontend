import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shifr_client/api.dart';

import 'workspace_fixture.dart';

class Loopback extends WorkspaceFixture {
  final Uri endpoint;
  Loopback(this.endpoint);
  @override
  Future<WebSocket> connect() => WebSocket.connect(endpoint.toString());
}

// A real local WebSocket with scripted broker acknowledgements, not a deployed backend.
void main() {
  test('the native client releases a real wire slot before subscribing and sending in room 21', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final connected = Completer<WebSocket>();
    server.listen((r) async {
      connected.complete(await WebSocketTransformer.upgrade(r));
    });
    final api = Loopback(Uri.parse('ws://127.0.0.1:${server.port}'));
    api.directory['channels'] = [
      for (var i = 1; i <= 21; i++)
        {
          'channel': '#r$i',
          'name': 'Комната $i',
          'department': null,
          'kind': 'chat',
          'canWrite': true,
        },
    ];
    final chat = api.asUser();
    await chat.start();
    final ws = await connected.future;
    final frames = StreamIterator<dynamic>(ws);
    Future<Json> receive() async {
      expect(
        await frames.moveNext().timeout(const Duration(seconds: 3)),
        isTrue,
      );
      return jsonDecode(frames.current as String) as Json;
    }

    void send(Json event) => ws.add(jsonEncode(event));
    try {
      send({'type': 'ready', 'nickname': 'alice'});
      for (var i = 1; i <= 20; i++) {
        expect(await receive(), {'type': 'join', 'channel': '#r$i'});
        send({'type': 'join', 'channel': '#r$i', 'nickname': 'alice'});
      }
      chat.open('#r21');
      final part = await receive();
      expect(part['type'], 'part');
      expect(part['channel'], isNot('#r21'));
      send({...part, 'nickname': 'alice'});
      expect(await receive(), {'type': 'join', 'channel': '#r21'});
      final t = chat.threads['#r21']!;
      final joined = Completer<void>();
      void check() {
        if (chat.canSend(t) && !joined.isCompleted) joined.complete();
      }

      chat.addListener(check);
      send({
        'type': 'names',
        'channel': '#r21',
        'members': [
          {'nickname': 'alice'},
        ],
      });
      await joined.future.timeout(const Duration(seconds: 3));
      chat.removeListener(check);
      chat.send(t, 'Проверка');
      expect(await receive(), {
        'type': 'message',
        'target': '#r21',
        'text': 'Проверка',
      });
      final done = Completer<void>();
      void ack() {
        if (!chat.busy && !done.isCompleted) done.complete();
      }

      chat.addListener(ack);
      send({
        'type': 'message',
        ...msg(42, target: '#r21', from: 'alice'),
        'text': 'Проверка',
      });
      await done.future.timeout(const Duration(seconds: 3));
      chat.removeListener(ack);
      expect(t.messages.single['id'], 42);
      expect(chat.threads.values.where((t) => t.joined), hasLength(20));
    } finally {
      chat.dispose();
      await frames.cancel();
      await ws.close();
      await server.close(force: true);
    }
  });
}
