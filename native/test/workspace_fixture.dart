import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:shifr_client/api.dart';
import 'package:shifr_client/chat.dart';

typedef Call = ({String path, Json body});

class WorkspaceFixture extends ChatApi {
  WorkspaceFixture() : super(Uri.parse('https://localhost'));
  final posts = <Call>[];
  final gets = <String>[];
  final uploads = <String>[];
  FutureOr<Json> Function(String, Map<String, String>?)? onGet;
  FutureOr<Json> Function(String, Json)? onPost;
  Json directory = {
    'channels': [
      {
        'channel': '#team',
        'name': 'Команда',
        'kind': 'chat',
        'department': '#ops',
        'canWrite': true,
      },
      {
        'channel': '#news',
        'name': 'Новости',
        'kind': 'channel',
        'department': null,
        'canWrite': false,
      },
    ],
    'departments': [
      {'channel': '#ops', 'name': 'Операции'},
    ],
    'users': [
      {'nickname': 'alice'},
      {'nickname': 'bob'},
    ],
    'conversations': <String>[],
  };
  Json history = {'messages': <Json>[], 'nextBefore': null};
  @override
  Future<Json> get(String path, [Map<String, String>? query]) async {
    gets.add(path);
    if (onGet != null) return onGet!(path, query);
    if (path == '/api/directory') return directory;
    if (path == '/api/history') return history;
    throw StateError('Unexpected fixture GET $path');
  }

  @override
  Future<Json> post(String path, Json body) async {
    posts.add((path: path, body: body));
    if (onPost != null) return onPost!(path, body);
    if (path == '/api/messages/activity') return {'messages': <Json>[]};
    return {};
  }

  @override
  Future<Json> upload(
    String scope,
    String name,
    Uint8List bytes, {
    String? target,
  }) async {
    uploads.add(scope);
    return {'id': 'draft-id', 'name': name, 'size': bytes.length};
  }

  @override
  Future<WebSocket> connect() async =>
      throw StateError('No socket configured for fixture');
  @override
  Future<Uint8List> download(String id) async =>
      throw StateError('No binary fixture configured');
  Chat asUser([String role = 'member', void Function()? expired]) =>
      Chat(this, {
        'id': 'fixture-user',
        'nickname': 'alice',
        'role': role,
        'departments': ['#ops'],
      }, expired ?? () {});
}

Json msg(int id, {String target = '#team', String from = 'bob'}) => {
  'id': id,
  'from': from,
  'target': target,
  'text': 'Сообщение $id',
  'time': '2026-01-02T03:04:00Z',
};
