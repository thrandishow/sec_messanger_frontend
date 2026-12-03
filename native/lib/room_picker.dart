import 'package:material_ui/material_ui.dart';

import 'api.dart';
import 'chat.dart';
import 'workspace.dart';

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
        ...chat.departments,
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
  final ValueChanged<String?> onSelect;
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
          onSelected: (_) => onSelect(s.key),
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
  String? department, error, createdChannel;
  bool busy = false, scopeChosen = false;
  Future<void> save() async {
    if (busy) return;
    if (createdChannel == null && !form.currentState!.validate()) return;
    if (createdChannel == null && !scopeChosen) {
      setState(() => error = 'Выберите отдел или общее пространство.');
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      var target = createdChannel;
      if (target == null) {
        target = await widget.chat.createRoom(channel, name, kind, department);
        if (!mounted) return;
        setState(() => createdChannel = target);
      }
      if (!await widget.chat.discoverCreatedRoom(target) || !mounted) return;
      widget.chat.open(target);
      if (widget.chat.active == target) Navigator.pop(context);
    } catch (e) {
      if (mounted) setState(() => error = errorMessage(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Widget roomForm() => SingleChildScrollView(
    child: Form(
      key: form,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextFormField(
            decoration: const InputDecoration(labelText: 'Название'),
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
                  onSelected: (_) => setState(() => kind = e.key),
                ),
            ],
          ),
          const SizedBox(height: 12),
          const Text('Кому доступно'),
          ScopeChips(
            departments: widget.chat.departments,
            selected: department,
            hasSelection: scopeChosen,
            onSelect: (v) => setState(() {
              scopeChosen = true;
              department = v;
              error = null;
            }),
          ),
          if (error != null) Text(error!),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    child: AlertDialog(
      title: Text(
        createdChannel == null ? 'Создать комнату' : 'Комната создана',
      ),
      content: createdChannel != null
          ? Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Комната $createdChannel создана. ${busy ? 'Ищем её в каталоге…' : 'Пока не удалось найти и открыть её в каталоге. Повторите поиск позже.'}',
                ),
                if (error != null) Text(error!),
              ],
            )
          : roomForm(),
      actions: [
        TextButton(
          onPressed: busy ? null : () => Navigator.pop(context),
          child: const Text('Отмена'),
        ),
        FilledButton(
          onPressed: busy ? null : save,
          child: Text(createdChannel == null ? 'Создать' : 'Повторить поиск'),
        ),
      ],
    ),
  );
}
