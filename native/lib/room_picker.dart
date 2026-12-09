import 'package:material_ui/material_ui.dart';

import 'api.dart';
import 'chat.dart';
import 'workspace.dart';

// Channel addresses are the identifiers; add them only to ambiguous labels.
Map<String, String> departmentLabels(Map<String, String> names) {
  // These labels are also choices or confirmations, not department IDs.
  final seen = {'общее пространство', 'вся организация', 'все доступные'},
      duplicates = <String>{};
  String key(String name) => name.trim().toLowerCase();
  for (final name in names.values) {
    if (!seen.add(key(name))) duplicates.add(key(name));
  }
  return {
    for (final e in names.entries)
      e.key: duplicates.contains(key(e.value))
          ? '${e.value} (${e.key})'
          : e.value,
  };
}

class RoomPicker extends StatefulWidget {
  final Chat chat;
  const RoomPicker({super.key, required this.chat});
  @override
  State<RoomPicker> createState() => _RoomPickerState();
}

class _RoomPickerState extends State<RoomPicker> {
  String query = '';
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.chat,
    builder: (context, _) {
      final chat = widget.chat;
      bool matches(String s) =>
          s.toLowerCase().contains(query.trim().toLowerCase());
      final entries = <Widget>[];
      void heading(String name) => entries.add(
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 14, 8, 2),
          child: Text(name, style: Theme.of(context).textTheme.titleSmall),
        ),
      );
      for (final scope in <String?, String>{
        null: 'Общее пространство',
        ...departmentLabels(chat.departments),
      }.entries) {
        final rooms = chat.rooms.values
            .where(
              (r) =>
                  r.department == scope.key &&
                  matches('${r.channel} ${r.name} ${scope.value}'),
            )
            .toList();
        if (rooms.isEmpty) continue;
        heading(scope.value);
        for (final r in rooms) {
          entries.add(
            ListTile(
              leading: Icon(
                r.kind == 'channel'
                    ? Icons.campaign_outlined
                    : Icons.forum_outlined,
              ),
              title: Text(r.name),
              subtitle: Text(
                '${r.channel} · ${r.kind == 'channel' ? 'Канал' : 'Чат'}',
              ),
              onTap: () => Navigator.pop(context, r.channel),
            ),
          );
        }
      }
      final people = chat.people.where(matches);
      if (people.isNotEmpty) heading('Личные сообщения');
      for (final n in people) {
        entries.add(
          ListTile(
            leading: const Icon(Icons.person_outline),
            title: Text(n),
            onTap: () => Navigator.pop(context, n),
          ),
        );
      }
      final nick = query.trim().toLowerCase();
      if (peerNickname.hasMatch(nick) &&
          nick != chat.nickname &&
          !chat.people.contains(nick)) {
        entries.add(
          ListTile(
            leading: const Icon(Icons.chat_outlined),
            title: Text('Написать $nick'),
            onTap: () => Navigator.pop(context, nick),
          ),
        );
      }
      return AlertDialog(
        title: const Text('Новый диалог'),
        content: SizedBox(
          width: 390,
          height: 400,
          child: Column(
            children: [
              TextField(
                onChanged: (v) => setState(() => query = v),
                decoration: const InputDecoration(
                  hintText: 'Имя или название',
                  prefixIcon: Icon(Icons.search),
                ),
              ),
              Expanded(
                child: entries.isEmpty
                    ? const Center(child: Text('Ничего не найдено'))
                    : ListView(children: entries),
              ),
            ],
          ),
        ),
        actions: [
          if (chat.moderator)
            TextButton(
              onPressed: () => Navigator.pop(context, ''),
              child: const Text('Создать комнату'),
            ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Закрыть'),
          ),
        ],
      );
    },
  );
}

class ScopeChips extends StatelessWidget {
  final Map<String, String> departments;
  final String? selected;
  final bool hasSelection;
  final ValueChanged<String?>? onSelect;
  const ScopeChips({
    super.key,
    required this.departments,
    required this.selected,
    this.hasSelection = true,
    required this.onSelect,
  });
  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 6,
    children: [
      for (final s in <String?, String>{
        null: 'Общее пространство',
        ...departments,
      }.entries)
        ChoiceChip(
          label: Text(s.value),
          selected: hasSelection && selected == s.key,
          onSelected: onSelect == null ? null : (_) => onSelect!(s.key),
        ),
    ],
  );
}

class RoomEditor extends StatefulWidget {
  final Chat chat;
  const RoomEditor({super.key, required this.chat});
  @override
  State<RoomEditor> createState() => _RoomEditorState();
}

class _RoomEditorState extends State<RoomEditor> {
  final form = GlobalKey<FormState>();
  String name = '', channel = '', kind = 'chat';
  String? department, error;
  ({String name, String channel, String kind, String? department})? created;
  bool busy = false, scopeChosen = false;
  Map<String, String> displayedDepartments = const {};
  Future<void> save() async {
    if (busy) return;
    if (created == null && !form.currentState!.validate()) return;
    if (created == null && !scopeChosen) {
      setState(() => error = 'Выберите отдел или общее пространство.');
      return;
    }
    final submitted =
        created ??
        (
          name: name.trim(),
          channel: channel,
          kind: kind,
          department: department,
        );
    bool allowedScope() =>
        widget.chat.moderator &&
        (submitted.department == null ||
            widget.chat.departments.containsKey(submitted.department));
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final target = submitted.channel;
      if (created == null) {
        await widget.chat.createRoom(
          target,
          submitted.name,
          submitted.kind,
          submitted.department,
        );
        if (!mounted) return;
        setState(() => created = submitted);
      }
      if (!allowedScope()) {
        throw const ClientError('Изменились права доступа к комнате.');
      }
      final found = await widget.chat.discoverCreatedRoom(target);
      if (!mounted ||
          !found ||
          !widget.chat.foreground ||
          ModalRoute.of(context)?.isCurrent != true) {
        return;
      }
      final room = widget.chat.rooms[target];
      if (!allowedScope() ||
          room == null ||
          room.department != submitted.department ||
          room.kind != submitted.kind ||
          room.name != submitted.name) {
        throw const ClientError(
          'Название, тип или условия доступа к комнате изменились. Проверьте её в каталоге.',
        );
      }
      widget.chat.open(target);
      if (widget.chat.active == target) Navigator.pop(context);
    } catch (e) {
      if (mounted) setState(() => error = errorMessage(e));
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
          if (department != null &&
              !widget.chat.departments.containsKey(department)) {
            scopeChosen = false;
          }
        });
      }
    }
  }

  Widget roomForm() {
    // Keep the labels actually displayed at submit, not a later directory's labels.
    if (!busy) displayedDepartments = departmentLabels(widget.chat.departments);
    return SingleChildScrollView(
      child: Form(
        key: form,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextFormField(
              decoration: const InputDecoration(labelText: 'Название'),
              enabled: !busy,
              maxLength: 80,
              onChanged: (s) => name = s,
              validator: (s) =>
                  s == null || s.trim().isEmpty ? 'Введите название' : null,
            ),
            TextFormField(
              decoration: const InputDecoration(
                labelText: 'Адрес комнаты',
                hintText: '#duty',
              ),
              enabled: !busy,
              autocorrect: false,
              onChanged: (s) => channel = s,
              validator: (s) => roomAddress.hasMatch(s ?? '')
                  ? null
                  : 'Нужен # и 1–48 строчных букв, цифр, - или _',
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 6,
              children: [
                for (final e in {'chat': 'Чат', 'channel': 'Канал'}.entries)
                  ChoiceChip(
                    label: Text(e.value),
                    selected: kind == e.key,
                    onSelected: busy
                        ? null
                        : (_) => setState(() => kind = e.key),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              kind == 'channel'
                  ? 'В канале публикуют только автор и уполномоченные.'
                  : 'В чате пишут все участники.',
            ),
            const SizedBox(height: 8),
            const Text('Кому доступно'),
            ScopeChips(
              departments: displayedDepartments,
              selected: department,
              hasSelection: scopeChosen,
              onSelect: busy
                  ? null
                  : (v) => setState(() {
                      scopeChosen = true;
                      department = v;
                      error = null;
                    }),
            ),
            if (scopeChosen)
              Text(
                department == null
                    ? 'Комнату видят все сотрудники организации.'
                    : 'Комнату видят сотрудники выбранного отдела и администраторы.',
              ),
            if (error != null) Text(error!),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    child: AlertDialog(
      title: Text(created == null ? 'Создать комнату' : 'Комната создана'),
      content: created != null
          ? Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Комната ${created!.channel} создана. ${busy ? 'Ищем её в каталоге…' : 'Пока не удалось найти и открыть её в каталоге. Повторите поиск позже.'}',
                ),
                if (error != null) Text(error!),
              ],
            )
          : ListenableBuilder(
              listenable: widget.chat,
              builder: (_, _) => roomForm(),
            ),
      actions: [
        TextButton(
          onPressed: busy ? null : () => Navigator.pop(context),
          child: const Text('Отмена'),
        ),
        FilledButton(
          onPressed: busy ? null : save,
          child: Text(created == null ? 'Создать' : 'Повторить поиск'),
        ),
      ],
    ),
  );
}
