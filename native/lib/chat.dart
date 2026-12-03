import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'api.dart';
import 'workspace.dart';

part 'chat_activity.dart';

class Thread {
  final String target;
  String title;
  final Map<int, Json> _messages = {};
  final Set<String> members = {};
  final Map<int, MessageActivity> activity = {};
  final Map<int, int> _activityRequest = {}, activityRevision = {};
  final Set<int> _confirmedReads = {}, _reading = {}, _reacting = {};
  final Set<int> _detailIds = {};
  int _historyRequest = 0;
  String draft = '';
  int unread = 0;
  bool joined = false;
  bool loading = false;
  int? before;
  Thread(this.target, this.title);
  bool get group => target.startsWith('#');
  List<Json> get messages =>
      _messages.values.toList()
        ..sort((a, b) => (a['id'] as int).compareTo(b['id'] as int));
  Json? latest;
  bool merge(Json m) {
    final id = m['id'] as int;
    if (_messages.containsKey(id)) return false;
    _messages[id] = m;
    if (latest == null || id > (latest!['id'] as int)) latest = m;
    return true;
  }
}

class Chat extends ChangeNotifier {
  final ChatApi api;
  Json user;
  final void Function() expired;
  final Map<String, Thread> threads = {};
  List<String> people = [];
  String? active;
  String status = 'Подключение…';
  String? notice;
  bool connected = false;
  bool _closed = false;
  bool _revoked = false, foreground = true;
  int _view = 0, _activitySequence = 0;
  Set<int> _visible = {};
  bool uploading = false;
  int _generation = 0, _attempts = 0;
  int _directoryRequest = 0, catalogRevision = 0;
  late Future<void> _latestDirectory;
  Map<String, Room> rooms = {};
  Map<String, String> departments = {};
  WebSocket? _socket;
  Timer? _retry, _deadline;
  (String, String, String?)? _pending;
  final Set<String> _joining = {};
  final Set<String> _mutedGroups = {};
  Chat(this.api, this.user, this.expired) {
    api.onUnauthorized = _expire;
  }
  String get nickname => user['nickname'] as String;
  bool get busy => _pending != null || uploading;
  bool get sessionActive => !_closed && !_revoked;
  bool get admin => sessionActive && user['role'] == 'admin';
  bool get moderator => sessionActive && (admin || user['role'] == 'moderator');
  bool canWrite(Thread t) =>
      !_closed &&
      identical(threads[t.target], t) &&
      (!t.group || rooms[t.target]?.canWrite == true);
  bool canSend(Thread t) =>
      connected && !busy && (!t.group || t.joined) && canWrite(t);
  bool _valid(int gen) => !_closed && !_revoked && _generation == gen;
  void _expire() {
    if (_closed || _revoked) return;
    _revoked = true;
    _retry?.cancel();
    _reset();
    active = null;
    threads.clear();
    rooms.clear();
    departments.clear();
    people.clear();
    changed();
    expired();
  }

  void changed() {
    if (!_closed) notifyListeners();
  }

  void complain(Object e) {
    if (e is ClientError && e.status == 401) {
      _expire();
      return;
    }
    notice = errorMessage(e);
    changed();
  }

  void consumeNotice() {
    notice = null;
  }

  Future<void> start() async {
    if (_closed || _revoked) return;
    final gen = ++_generation;
    _retry?.cancel();
    _reset();
    unawaited(_socket?.close());
    _socket = null;
    status = 'Подключение…';
    changed();
    try {
      final ws = await api.connect();
      if (!_valid(gen)) {
        await ws.close();
        return;
      }
      _socket = ws;
      ws.listen(
        (frame) {
          if (!_valid(gen)) return;
          try {
            _event(jsonDecode(frame as String) as Json, gen);
          } catch (_) {
            unawaited(ws.close());
          }
        },
        onError: (Object _) {},
        onDone: () {
          if (_valid(gen)) unawaited(_disconnected(gen));
        },
      );
    } catch (_) {
      if (_valid(gen)) await _disconnected(gen);
    }
  }

  void _reset() {
    _changeView();
    connected = false;
    _deadline?.cancel();
    _pending = null;
    _joining.clear();
    for (final t in threads.values) {
      t.joined = false;
      t.members.clear();
    }
  }

  Future<void> _disconnected(int gen) async {
    _reset();
    status = 'Нет связи';
    changed();
    try {
      await api.get('/api/auth/me');
      final presence = await api.get('/api/chat/status');
      if (!_valid(gen)) return;
      if (presence['connected'] == true) {
        status = 'Аккаунт открыт на другом устройстве';
        changed();
        return;
      }
    } on ClientError catch (e) {
      if (e.status == 401 && _valid(gen)) {
        _expire();
        return;
      }
    } catch (_) {}
    if (!_valid(gen)) return;
    _attempts = (_attempts + 1).clamp(1, 5);
    _retry = Timer(Duration(seconds: 1 << (_attempts - 1)), start);
  }

  Future<void> refreshDirectory() =>
      _latestDirectory = _applyDirectory(++_directoryRequest, _generation);
  Future<void> _applyDirectory(int request, int gen) async {
    final d = Directory.fromJson(await api.get('/api/directory'));
    if (!_valid(gen)) return;
    if (request != _directoryRequest) return _latestDirectory;
    rooms = d.rooms;
    departments = d.departments;
    for (final t
        in threads.values
            .where((t) => t.group && !rooms.containsKey(t.target))
            .toList()) {
      if (connected && (t.joined || _joining.contains(t.target))) {
        _command({'type': 'part', 'channel': t.target});
      }
      _joining.remove(t.target);
      _mutedGroups.remove(t.target);
      threads.remove(t.target);
    }
    if (active != null && !threads.containsKey(active)) {
      active = null;
      _changeView();
    }
    for (final room in rooms.values) {
      if (!_mutedGroups.contains(room.channel)) {
        (threads[room.channel] ??= Thread(room.channel, room.name)).title =
            room.name;
      }
    }
    for (final key in d.conversations) {
      threads.putIfAbsent(key, () => Thread(key, key));
    }
    people = d.people.where((n) => n != nickname).toList()..sort();
    catalogRevision++;
    changed();
  }

  Future<String> createRoom(
    String channel,
    String name,
    String kind,
    String? department,
  ) async {
    if (!moderator ||
        department != null && !departments.containsKey(department)) {
      throw const ClientError('Недостаточно прав для этого отдела.');
    }
    if (!roomAddress.hasMatch(channel) ||
        name.trim().isEmpty ||
        name.trim().length > 80 ||
        !{'channel', 'chat'}.contains(kind)) {
      throw const ClientError('Проверьте название и адрес комнаты.');
    }
    await api.post('/api/rooms', {
      'channel': channel,
      'name': name.trim(),
      'kind': kind,
      'department': department,
    });
    return channel;
  }

  Future<bool> discoverCreatedRoom(String channel) async {
    final gen = _generation;
    await refreshDirectory();
    return _valid(gen) && rooms.containsKey(channel);
  }

  Future<void> _ready(int gen) async {
    try {
      await refreshDirectory();
      if (!_valid(gen)) return;
      final activeRoom = threads[active];
      if (activeRoom != null && foreground) {
        if (activeRoom.group) _join(activeRoom);
        await _refreshStream(activeRoom);
      }
      if (!_valid(gen)) return;
      final groups = threads.values.where((t) => t.group).toList();
      for (final t in groups.take(20)) {
        if (!_valid(gen) || !connected) break;
        if (!busy && !_mutedGroups.contains(t.target)) _join(t);
        await Future<void>.delayed(const Duration(milliseconds: 260));
      }
    } catch (e) {
      if (_valid(gen)) complain(e);
    }
  }

  void _join(Thread t) {
    if (!connected ||
        !rooms.containsKey(t.target) ||
        !identical(t, threads[t.target]) ||
        t.joined ||
        _joining.contains(t.target)) {
      return;
    }
    if (_joining.length + threads.values.where((v) => v.joined).length >= 20) {
      return;
    }
    _joining.add(t.target);
    _command({'type': 'join', 'channel': t.target});
  }

  void _event(Json e, int gen) {
    final channel = e['channel'] as String?;
    final t = threads[channel];
    switch (e['type']) {
      case 'ready':
        if (e['nickname'] != nickname) {
          _expire();
          return;
        }
        connected = true;
        status = 'В сети';
        _attempts = 0;
        unawaited(_ready(gen));
      case 'directory_changed':
        unawaited(resynchronize(historyToo: false));
      case 'resync':
        unawaited(resynchronize());
      case 'activity_changed':
        final room = threads[active];
        if (room != null && foreground) {
          unawaited(refreshActivity(room, (e['ids'] as List).whereType<int>()));
        }
      case 'join':
        if (e['nickname'] == nickname) {
          _joining.remove(channel);
          t?.joined = true;
        }
        t?.members.add(e['nickname']);
      case 'part':
        t?.members.remove(e['nickname']);
        if (e['nickname'] == nickname) t?.joined = false;
      case 'names':
        t?.members
          ?..clear()
          ..addAll((e['members'] as List).map((v) => v['nickname'] as String));
      case 'quit':
        for (final room in threads.values) {
          room.members.remove(e['nickname']);
        }
      case 'message':
        final dest = e['target'] as String, from = e['from'] as String;
        final peer = dest.startsWith('#') || from == nickname ? dest : from;
        if (peer.startsWith('#') &&
            (!rooms.containsKey(peer) || _mutedGroups.contains(peer))) {
          return;
        }
        final room = threads.putIfAbsent(
          peer,
          () => Thread(peer, rooms[peer]?.name ?? peer),
        );
        if (room.merge(e) && peer != active && from != nickname) room.unread++;
        if (from == nickname &&
            _pending == (peer, e['text'], e['attachment']?['id'])) {
          if (_pending!.$3 == null && room.draft == e['text']) room.draft = '';
          _deadline?.cancel();
          _pending = null;
        }
      case 'error':
        _joining.clear();
        _deadline?.cancel();
        _pending = null;
        notice = codes[e['code']] ?? 'Сервер отклонил команду (${e['code']}).';
    }
    changed();
  }

  void _command(Json command) {
    _socket?.add(jsonEncode(command));
  }

  void open(String target) {
    if (_closed ||
        (target.startsWith('#')
            ? !rooms.containsKey(target)
            : !people.contains(target) && !threads.containsKey(target))) {
      return;
    }
    _mutedGroups.remove(target);
    final t = threads.putIfAbsent(
      target,
      () => Thread(target, rooms[target]?.name ?? target),
    );
    _changeView();
    t.activity.clear();
    active = target;
    t.unread = 0;
    if (t.group) {
      _join(t);
      if (connected && !t.joined && !_joining.contains(t.target)) {
        notice = 'Открыто 20 групп. Покиньте одну через информацию о чате и выберите эту группу снова.';
      }
    }
    unawaited(history(t));
    changed();
  }

  void back() {
    _changeView();
    active = null;
    changed();
  }

  void leave(Thread t) {
    _changeView();
    if (t.group) {
      _mutedGroups.add(t.target);
      if (t.joined || _joining.contains(t.target)) {
        _command({'type': 'part', 'channel': t.target});
      }
      _joining.remove(t.target);
    }
    threads.remove(t.target);
    active = null;
    changed();
  }

  Future<void> history(
    Thread t, {
    bool older = false,
    bool force = false,
  }) async {
    if (t.loading && !force || older && t.before == null) return;
    final request = ++t._historyRequest, gen = _generation;
    t.loading = true;
    changed();
    try {
      final page = await api.get('/api/history', {
        'target': t.target,
        if (older) 'before': '${t.before}',
      });
      if (!_valid(gen) ||
          !identical(threads[t.target], t) ||
          request != t._historyRequest) {
        return;
      }
      for (final m in (page['messages'] as List).cast<Json>()) {
        t.merge(m);
      }
      // Follow the returned page after reconnect, even if older pages were cached.
      t.before = page['nextBefore'] as int?;
    } catch (e) {
      if (_valid(gen) &&
          identical(threads[t.target], t) &&
          request == t._historyRequest) {
        complain(e);
      }
    } finally {
      if (request == t._historyRequest) {
        t.loading = false;
        changed();
      }
    }
  }

  void send(Thread t, String text, {String? attachment}) {
    if (!canSend(t)) return;
    if (text.trim().isEmpty ||
        utf8.encode(text).length > 350 ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(text)) {
      complain(const ClientError('Введите одну строку до 350 байт.'));
      return;
    }
    _pending = (t.target, text, attachment);
    _deadline = Timer(const Duration(seconds: 12), () {
      _pending = null;
      notice = codes['MESSAGE_TIMEOUT'];
      unawaited(history(t));
      changed();
    });
    _command({
      'type': 'message',
      'target': t.target,
      'text': text,
      'attachmentId': ?attachment,
    });
    changed();
  }

  Future<void> attach(Thread t, String name, Uint8List data) async {
    if (!canSend(t)) return;
    uploading = true;
    changed();
    try {
      final file = await api.upload('chat', name, data, target: t.target);
      uploading = false;
      if (!_closed && canSend(t)) send(t, 'Документ', attachment: file['id']);
    } catch (e) {
      complain(e);
    } finally {
      uploading = false;
      changed();
    }
  }

  @override
  void dispose() {
    _closed = true;
    api.onUnauthorized = null;
    _generation++;
    _retry?.cancel();
    _deadline?.cancel();
    unawaited(_socket?.close());
    api.close();
    super.dispose();
  }
}
