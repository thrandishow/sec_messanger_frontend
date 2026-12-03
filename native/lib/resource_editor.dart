import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import 'api.dart';
import 'chat.dart';
import 'files.dart';
import 'resource_data.dart';
import 'room_picker.dart';

enum ResourceEditResult { saved, refresh, stale }

// One scrollable form fits a phone with its keyboard open. Data is only submitted
// on Save; selecting a local document alone does not publish or upload it.
class ResourceEditor extends StatefulWidget {
  final Chat chat;
  final Json? existing;
  final List<Json> folders;
  final String? parent;
  final bool folder;
  const ResourceEditor({
    super.key,
    required this.chat,
    required this.folders,
    required this.folder,
    this.parent,
    this.existing,
  });
  @override
  State<ResourceEditor> createState() => _ResourceEditorState();
}

class _ResourceEditorState extends State<ResourceEditor> {
  final form = GlobalKey<FormState>();
  late final Map<String, String> departments;
  late final Map<String, ({String name, String scope, int? revision})> folders;
  late final String? id, originalFileId, originalFileName;
  late final int? originalRevision;
  late final bool updating;
  late String title, description, tags, url, type, pos;
  String? department, folderId, error;
  late bool file;
  bool busy = false;
  (String, Uint8List)? picked;
  @override
  void initState() {
    super.initState();
    updating = widget.existing != null;
    final old = widget.existing ?? {};
    id = old['id'];
    originalRevision = resourceRevision(old['revision']);
    originalFileId = old['file']?['id'];
    originalFileName = old['file']?['name'];
    final originalDepartment = old['department'] as String?;
    department = originalDepartment;
    departments = Map.of(widget.chat.departments);
    if (originalDepartment != null) {
      departments.putIfAbsent(originalDepartment, () => originalDepartment);
    }
    // Keep each displayed audience together with its revision for this form.
    folders = {
      for (final f in widget.folders)
        f['id'] as String: (
          name: f['name'] as String,
          scope:
              departments[f['department']] ??
              f['department'] as String? ??
              'Общее пространство',
          revision: resourceRevision(f['revision']),
        ),
    };
    title = old[widget.folder ? 'name' : 'title'] ?? '';
    description = old['description'] ?? '';
    tags = (old['tags'] as List? ?? []).join(', ');
    url = old['url'] ?? '';
    type = old['type'] ?? '';
    pos = '${old['position'] ?? 0}';
    folderId = old['folderId'] ?? widget.parent;
    file = old['file'] != null;
  }

  bool get missingRevision =>
      (updating && (id?.isNotEmpty != true || originalRevision == null)) ||
      (!widget.folder &&
          (folderId == null
              ? folders.isEmpty
              : folders[folderId]?.revision == null));

  Future<void> save() async {
    if (busy || missingRevision || !form.currentState!.validate()) return;
    if (!widget.folder && file && picked == null && originalFileId == null) {
      setState(() => error = 'Выберите документ.');
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      if (!widget.chat.moderator) throw const ClientError('Недостаточно прав.');
      final repo = ResourceApi(widget.chat.api);
      if (widget.folder) {
        await repo.saveFolder(id, {
          if (id != null) 'expectedRevision': originalRevision,
          'name': title.trim(),
          'department': department,
          'position': int.parse(pos),
        });
      } else {
        await repo.saveItem(id, {
          if (id != null) 'expectedRevision': originalRevision,
          'folderId': folderId,
          'expectedFolderRevision': folders[folderId]?.revision,
          'title': title.trim(),
          'description': description.trim(),
          'tags': _tags(tags),
          'type': type.trim().isEmpty
              ? (file ? 'Файл' : 'Ссылка')
              : type.trim(),
          'position': int.parse(pos),
          if (!file) 'url': url.trim(),
          if (file && picked == null) 'fileId': originalFileId,
        }, picked: file ? picked : null);
      }
      if (mounted) Navigator.pop(context, ResourceEditResult.saved);
    } catch (e) {
      if (!mounted) return;
      if (e is ClientError && e.status == 409 && e.code == 'STALE_RESOURCE') {
        Navigator.pop(context, ResourceEditResult.stale);
      } else {
        setState(() {
          busy = false;
          error = errorMessage(e);
        });
      }
    }
  }

  List<String> _tags(String value) => value
      .split(',')
      .map((x) => x.trim())
      .where((x) => x.isNotEmpty)
      .toSet()
      .toList();
  Future<void> pick() async {
    try {
      final result = await pickDocument();
      if (mounted && result != null) setState(() => picked = result);
    } catch (e) {
      if (mounted) setState(() => error = errorMessage(e));
    }
  }

  Widget field(
    String label,
    String initial,
    ValueChanged<String> change, {
    int? max,
    String? Function(String?)? validate,
    int lines = 1,
    TextInputType? keyboard,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: TextFormField(
      initialValue: initial,
      decoration: InputDecoration(labelText: label),
      maxLength: max,
      enabled: !busy,
      maxLines: lines,
      keyboardType: keyboard,
      onChanged: change,
      validator: validate,
    ),
  );
  @override
  Widget build(BuildContext context) => PopScope<ResourceEditResult>(
    canPop: !busy,
    child: AlertDialog(
      title: Text(widget.folder ? 'Папка ресурсов' : 'Ресурс'),
      content: SizedBox(
        width: 410,
        child: SingleChildScrollView(
          child: Form(
            key: form,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (missingRevision) const Text(missingResourceRevision),
                field(
                  'Название',
                  title,
                  (v) => title = v,
                  max: widget.folder ? 120 : 180,
                  validate: (v) =>
                      v == null || v.trim().isEmpty ? 'Введите название' : null,
                ),
                if (widget.folder) ...[
                  const Text('Кому доступно'),
                  ScopeChips(
                    departments: departments,
                    selected: department,
                    onSelect: (v) {
                      if (!busy) setState(() => department = v);
                    },
                  ),
                ] else ...[
                  DropdownButtonFormField<String>(
                    initialValue: folders.containsKey(folderId)
                        ? folderId
                        : null,
                    decoration: InputDecoration(
                      labelText: 'Папка',
                      helperText: folders.containsKey(folderId)
                          ? 'Кому доступно: ${folders[folderId]!.scope}'
                          : null,
                      helperMaxLines: 2,
                    ),
                    isExpanded: true,
                    items: [
                      for (final f in folders.entries)
                        DropdownMenuItem(
                          value: f.key,
                          child: Text(
                            '${f.value.name} · ${f.value.scope}',
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: busy
                        ? null
                        : (v) => setState(() => folderId = v),
                    validator: (v) => v == null ? 'Выберите папку' : null,
                  ),
                  Wrap(
                    spacing: 6,
                    children: [
                      for (final choice in [false, true])
                        ChoiceChip(
                          label: Text(choice ? 'Файл' : 'Ссылка'),
                          selected: file == choice,
                          onSelected: busy
                              ? null
                              : (_) => setState(() => file = choice),
                        ),
                    ],
                  ),
                  if (file)
                    OutlinedButton.icon(
                      onPressed: busy ? null : pick,
                      icon: const Icon(Icons.attach_file),
                      label: Text(
                        picked?.$1 ?? originalFileName ?? 'Выбрать документ',
                      ),
                    )
                  else
                    field(
                      'Ссылка',
                      url,
                      (v) => url = v,
                      keyboard: TextInputType.url,
                      max: 2048,
                      validate: (v) => resourceLink((v ?? '').trim()) == null
                          ? 'Нужна ссылка HTTP или HTTPS без логина и пароля'
                          : null,
                    ),
                  field(
                    'Описание',
                    description,
                    (v) => description = v,
                    max: 2000,
                    lines: 2,
                  ),
                  field('Тип ресурса', type, (v) => type = v, max: 60),
                  field(
                    'Теги через запятую',
                    tags,
                    (v) => tags = v,
                    validate: (v) {
                      final list = _tags(v ?? '');
                      return list.length > 12 || list.any((x) => x.length > 40)
                          ? 'До 12 тегов, каждый до 40 символов'
                          : null;
                    },
                  ),
                ],
                field(
                  'Порядок',
                  pos,
                  (v) => pos = v,
                  keyboard: TextInputType.number,
                  validate: (v) {
                    final n = int.tryParse(v ?? '');
                    return n == null || n < 0 || n > 1000000
                        ? 'От 0 до 1 000 000'
                        : null;
                  },
                ),
                if (error != null)
                  Text(
                    error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
      actions: [
        if (missingRevision)
          TextButton(
            onPressed: () => Navigator.pop(context, ResourceEditResult.refresh),
            child: const Text('Обновить каталог'),
          ),
        TextButton(
          onPressed: busy ? null : () => Navigator.pop(context),
          child: const Text('Отмена'),
        ),
        FilledButton(
          onPressed: busy || missingRevision ? null : save,
          child: Text(busy ? 'Сохранение…' : 'Сохранить'),
        ),
      ],
    ),
  );
}
