import 'api.dart';

class Room {
  final String channel, name, kind;
  final String? department;
  final bool canWrite;
  Room.fromJson(Json row)
    : channel = row['channel'] as String,
      name = row['name'] as String,
      kind = row['kind'] as String,
      department = row['department'] as String?,
      canWrite = row['canWrite'] == true;
}

class Directory {
  final Map<String, Room> rooms;
  final Map<String, String> departments;
  final List<String> people, conversations;
  Directory.fromJson(Json data)
    : rooms = {
        for (final row in rows(data, 'channels').map(Room.fromJson))
          row.channel: row,
      },
      departments = {
        for (final d in rows(data, 'departments'))
          d['channel'] as String: d['name'] as String,
      },
      people = [for (final u in rows(data, 'users')) u['nickname'] as String],
      conversations = (data['conversations'] as List).cast<String>();
}

List<Json> rows(Json data, String key) => (data[key] as List).cast<Json>();
final peerNickname = RegExp(r'^[a-z][a-z0-9_]{2,23}$');
final roomAddress = RegExp(r'^#[a-z0-9][a-z0-9_-]{0,47}$');

const reactionPalette = [
  '👍',
  '❤️',
  '😂',
  '🎉',
  '😮',
  '😢',
  '🙏',
  '👎',
  '🔥',
  '👀',
  '✅',
  '🤔',
];
typedef ReactionCount = ({String emoji, int count, bool mine});

class MessageActivity {
  final int readCount;
  final bool readByMe;
  final List<ReactionCount> reactions;
  MessageActivity.fromJson(Json data)
    : readCount = data['readCount'] as int,
      readByMe = data['readByMe'] as bool,
      reactions = [
        for (final r in rows(data, 'reactions'))
          (
            emoji: r['emoji'] as String,
            count: r['count'] as int,
            mine: r['mine'] as bool,
          ),
      ];
}

Set<String> memberships(Json account) =>
    (account['departments'] as List?)?.cast<String>().toSet() ??
    {if (account['department'] is String) account['department'] as String};
