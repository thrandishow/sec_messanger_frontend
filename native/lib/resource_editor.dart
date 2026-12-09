import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import 'api.dart';
import 'chat.dart';
import 'resource_data.dart';
import 'room_picker.dart';
import 'workspace.dart' show Directory;

enum ResourceEditResult { saved, refresh, stale, denied }

sealed class _Document {
  final String name;
  const _Document(this.name);
}

final class _StoredDocument extends _Document {
  final String id;
  const _StoredDocument(super.name, this.id);
}

final class _LocalDocument extends _Document {
  final Uint8List bytes;
  _LocalDocument._(super.name, this.bytes);

  static Future<_LocalDocument?> pick() async {
    final selected = await FilePicker.pickFile(dialogTitle: 'Выбрать документ');
    if (selected == null) return null;
    final name = selected.name;
    final length = await selected.length();
    const tooLarge = ClientError('Файл слишком большой.');
    if (length != null && length > fileLimit) throw tooLarge;
    // Take ownership as chunks arrive: a native picker may reuse a buffer for
    // the next read. Retaining those views can change bytes after selection.
    final buffer = BytesBuilder(copy: true);
    await for (final chunk in selected.readAsByteStream()) {
      if (buffer.length + chunk.length > fileLimit) throw tooLarge;
      buffer.add(chunk);
    }
    if (name.trim().isEmpty || buffer.isEmpty) {
      throw const ClientError('Файл пуст или не имеет имени.');
    }
    if (length != null && length != buffer.length) {
      throw const ClientError('Размер выбранного файла изменился при чтении.');
    }
    return _LocalDocument._(name, buffer.takeBytes().asUnmodifiableView());
  }
}

// One scrollable form fits a phone with its keyboard open. Data is only submitted
// on Save; selecting a local document alone does not publish or upload it.
class ResourceEditor extends StatefulWidget {
  final Chat chat;
  final Json? existing;
  final ResourceCatalog originalCatalog;
  final ResourceCatalog? Function() currentCatalog;
  final Future<void> Function() waitForCatalog;
  final String? parent;
  final bool folder;
  const ResourceEditor({
    super.key,
    required this.chat,
    required this.originalCatalog,
    required this.currentCatalog,
    required this.waitForCatalog,
    required this.folder,
    this.parent,
    this.existing,
  });
  @override
  State<ResourceEditor> createState() => _ResourceEditorState();
}

class _ResourceEditorState extends State<ResourceEditor> {
  final form = GlobalKey<FormState>();
  late final Map<String, String> directory, departments;
  late final Map<
    String,
    ({String name, String scope, String? department, int? revision})
  >
  folders;
  late final String? id, originalDepartment, originalFolder, originalUrl;
  late final int? originalRevision;
  late final ResourceTarget? originalTarget;
  late final List<String> originalTags;
  late final bool updating, originallyFile;
  late String title, description, tags, url, type, pos;
  String? department, folderId, error;
  late bool file;
  bool busy = false, scopeChosen = false;
  bool picking = false, fileReview = false;
  bool get locked => busy || picking;
  _Document? document;

  bool get current => mounted && ModalRoute.of(context)?.isCurrent == true;
  String? get destinationScope =>
      widget.folder ? department : folders[folderId]?.department;
  String? get originalScope =>
      widget.folder ? originalDepartment : folders[originalFolder]?.department;
  bool get fileTargetCurrent {
    final catalog = widget.currentCatalog();
    if (catalog == null || !catalog.structured) return false;
    for (final fid in {originalFolder, folderId}.nonNulls) {
      final old = folders[fid];
      final row = catalog.folders.where((f) => f['id'] == fid).singleOrNull;
      if (old == null ||
          old.revision == null ||
          row == null ||
          row['revision'] != old.revision ||
          row['department'] != old.department ||
          catalog.folderLabels[fid] != old.name) {
        return false;
      }
    }
    if (!updating) return true;
    return originalRevision != null &&
        originalTarget != null &&
        catalog.target(itemId: id) == originalTarget;
  }

  static const changedAccess = ClientError(
    'Каталог или права доступа изменились.',
    409,
    'STALE_RESOURCE',
  );

  bool reviewedAudience(Map<String, String> live, String? scope) {
    final labels = departmentLabels(live);
    bool reviewed(String? channel) =>
        channel == null ||
        (live.containsKey(channel) &&
            live[channel] == directory[channel] &&
            labels[channel] == departments[channel]);
    return reviewed(scope) && reviewed(originalScope);
  }

  Future<void> checkDirectory(String? scope) async {
    if (scope == null && originalScope == null) return;
    // Department renames do not version folders/items. A missed directory hint
    // must not turn a previous display name into consent for today's audience.
    final live = Directory.fromJson(
      await widget.chat.api.get('/api/directory'),
    );
    if (!current || !widget.chat.moderator) throw changedAccess;
    if (reviewedAudience(live.departments, scope)) return;
    await widget.chat.refreshDirectory();
    throw changedAccess;
  }

  void checkAccess(int revision, String? scope, {bool localFile = false}) {
    if (!current ||
        !widget.chat.moderator ||
        !widget.chat.foreground ||
        (localFile
            ? !fileTargetCurrent
            : widget.chat.catalogRevision != revision) ||
        !reviewedAudience(widget.chat.departments, scope)) {
      throw changedAccess;
    }
  }

  bool stale(Object e) =>
      e is ClientError &&
      (e.status == 404 || e.status == 409 && e.code == 'STALE_RESOURCE');
  @override
  void initState() {
    super.initState();
    updating = widget.existing != null;
    final old = widget.existing ?? {};
    id = old['id'];
    originalTarget = widget.folder
        ? null
        : widget.originalCatalog.target(itemId: id);
    originalRevision = resourceRevision(old['revision']);
    if (old['file'] case {'id': final String id, 'name': final String name}
        when id.isNotEmpty && name.isNotEmpty) {
      document = _StoredDocument(name, id);
    }
    originalDepartment = old['department'] as String?;
    originalFolder = old['folderId'] as String?;
    scopeChosen = updating;
    department = originalDepartment;
    directory = Map.of(widget.chat.departments);
    departments = departmentLabels({
      ?originalDepartment: ?originalDepartment,
      ...directory,
    });
    // Keep each displayed audience together with its revision for this form.
    folders = {
      for (final f in widget.originalCatalog.folders)
        f['id'] as String: (
          name: widget.originalCatalog.folderLabels[f['id']]!,
          department: f['department'] as String?,
          scope:
              departments[f['department']] ??
              f['department'] as String? ??
              'Общее пространство',
          revision: resourceRevision(f['revision']),
        ),
    };
    title = old[widget.folder ? 'name' : 'title'] ?? '';
    description = old['description'] ?? '';
    originalTags = List<String>.unmodifiable(old['tags'] as List? ?? []);
    tags = originalTags.join(', ');
    originalUrl = old['url'] as String?;
    url = originalUrl ?? '';
    type = old['type'] ?? '';
    pos = '${old['position'] ?? 0}';
    folderId = old['folderId'] ?? widget.parent;
    originallyFile = old['file'] != null;
    file = originallyFile;
  }

  bool get missingRevision =>
      (updating && (id?.isNotEmpty != true || originalRevision == null)) ||
      (!widget.folder &&
          (folderId == null
              ? folders.isEmpty
              : folders[folderId]?.revision == null));

  Future<void> save() async {
    if (locked || missingRevision || !form.currentState!.validate()) return;
    if (widget.folder && !scopeChosen) {
      setState(() => error = 'Выберите, кому будет доступна папка.');
      return;
    }
    final source = file ? document : null;
    final revision = widget.chat.catalogRevision;
    final destination = destinationScope,
        waitForCatalog = widget.waitForCatalog;
    void verify() =>
        checkAccess(revision, destination, localFile: source is _LocalDocument);
    Future<void> verifyFresh() async {
      if (!current) throw changedAccess;
      if (source is _LocalDocument) await waitForCatalog();
      verify();
      await checkDirectory(destination);
      if (source is _LocalDocument) await waitForCatalog();
      verify();
    }

    if (!widget.folder && file && source == null) {
      setState(() => error = 'Выберите документ.');
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final targetId = folderId, parent = folders[targetId];
      final audience = resourceAudience(directory, destination);
      final changedAudience = updating && destination != originalScope;
      // Build the request and its confirmation from one selection, before any await.
      final fields = <String, dynamic>{
        if (id != null) 'expectedRevision': originalRevision,
        'position': int.parse(pos),
        if (widget.folder) ...{
          'name': title.trim(),
          'department': destination,
        } else ...{
          'folderId': targetId,
          'expectedFolderRevision': parent?.revision,
          'title': title.trim(),
          'description': description.trim(),
          'tags': _tags(tags),
          'type': type.trim().isEmpty
              ? (file ? 'Файл' : 'Ссылка')
              : type.trim(),
          if (!file) 'url': url.trim(),
          if (source case _StoredDocument(:final id)) 'fileId': id,
        },
      };
      final changedLink =
          originalUrl != null && !file && originalUrl != fields['url'];
      // Use the stored snapshot, not a later local pick or the active mode.
      final replacesFile = originallyFile && !file;
      final oldFile = replacesFile ? originalTarget?.file : null;
      if (replacesFile && oldFile == null) throw changedAccess;
      await verifyFresh();
      if (!mounted || !current) return;
      if (changedAudience ||
          replacesFile ||
          changedLink ||
          source is _LocalDocument ||
          (source != null && targetId != originalFolder)) {
        final origin = switch (source) {
          _LocalDocument(:final name, :final bytes) =>
            'Файл: $name · ${bytes.length} Б',
          _StoredDocument(:final name) => 'Файл: $name',
          null => 'Ссылка: ${fields['url']}',
        };
        String place(String id) {
          final f = folders[id]!;
          return 'Папка: ${f.name}\nID папки: $id\nКому доступно: ${resourceAudience(directory, f.department)}';
        }

        final summary = widget.folder
            ? 'Папка «${fields['name']}» и все её материалы станут доступны: $audience. Продолжить?'
            : oldFile != null
            ? 'Файл «${oldFile.name}» будет удалён.\n${place(originalFolder!)}\n\nНовая ссылка: ${fields['url']}\n${place(targetId!)}'
            : changedLink
            ? 'Было: $originalUrl\n${place(originalFolder!)}\n\nТеперь: ${fields['url']}\n${place(targetId!)}'
            : 'Материал станет доступен: $audience.\nПапка: ${parent!.name}\nID папки: $targetId\n$origin';
        final yes = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            title: Text(
              replacesFile
                  ? 'Замена файла ссылкой'
                  : changedLink
                  ? 'Изменение ссылки'
                  : changedAudience
                  ? 'Изменение доступа'
                  : 'Публикация документа',
            ),
            content: SingleChildScrollView(child: Text(summary)),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('Не менять'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(c, true),
                child: const Text('Подтвердить'),
              ),
            ],
          ),
        );
        if (!current) return;
        if (yes != true) {
          setState(() => busy = false);
          return;
        }
        await verifyFresh();
      }
      verify();
      final repo = ResourceApi(widget.chat.api);
      if (widget.folder) {
        await repo.saveFolder(id, fields);
      } else {
        await repo.saveItem(
          id,
          fields,
          picked: source is _LocalDocument ? (source.name, source.bytes) : null,
          recheckStagedAudience: verifyFresh,
          checkAccess: verify,
        );
      }
      if (mounted && current) Navigator.pop(context, ResourceEditResult.saved);
    } catch (e) {
      if (!mounted || !current) return;
      if (e is ClientError && (e.status == 401 || e.status == 403)) {
        Navigator.pop(context, ResourceEditResult.denied);
      } else if (stale(e)) {
        Navigator.pop(context, ResourceEditResult.stale);
      } else {
        setState(() {
          busy = false;
          error = errorMessage(e);
        });
      }
    }
  }

  List<String> _tags(String value) {
    if (value == originalTags.join(', ')) return originalTags;
    final seen = <String>{};
    return [
      for (final t in value.split(',').map((x) => x.trim()))
        if (t.isNotEmpty && seen.add(t.toLowerCase())) t,
    ];
  }

  Future<void> pick() async {
    if (locked) return;
    final revision = widget.chat.catalogRevision;
    final destination = destinationScope;
    setState(() {
      picking = true;
      document = null;
      url = ''; // an attempted replacement must not fall back to a hidden link
      error = null;
    });
    try {
      await widget.waitForCatalog();
      checkAccess(revision, destination, localFile: true);
      _LocalDocument? result;
      String? failure;
      try {
        result = await _LocalDocument.pick();
      } catch (e) {
        failure = '${errorMessage(e)} Выберите документ заново.';
      }
      if (!current) return;
      // Returning from a system picker can trigger a foreground catalog read.
      // Wait for that read rather than rejecting an unchanged selection or
      // adopting different revisions from the refreshed catalog.
      await widget.waitForCatalog();
      if (!current) return;
      checkAccess(revision, destination, localFile: true);
      document = result;
      error = result == null
          ? failure ?? 'Выбор отменён. Выберите документ заново.'
          : null;
    } catch (e) {
      if (!current) return;
      // Do not reopen an editor prefilled with the obsolete file or link.
      fileReview = true;
    } finally {
      if (current) setState(() => picking = false);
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
      enabled: !locked,
      maxLines: lines,
      keyboardType: keyboard,
      onChanged: change,
      validator: validate,
    ),
  );
  @override
  Widget build(BuildContext context) {
    if (!fileReview) return editorForm(context);
    return AlertDialog(
      title: const Text('Документ не опубликован'),
      content: const Text(
        'Не удалось подтвердить папку, источник или доступ. '
        'Выбор документа сброшен. Откройте форму заново, проверьте доступ и выберите документ.',
      ),
      actions: [
        FilledButton(
          onPressed: () => Navigator.pop(context, ResourceEditResult.stale),
          child: const Text('Обновить каталог'),
        ),
      ],
    );
  }

  Widget editorForm(BuildContext context) => PopScope<ResourceEditResult>(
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
                    hasSelection: scopeChosen,
                    onSelect: locked
                        ? null
                        : (v) => setState(() {
                            department = v;
                            scopeChosen = true;
                            error = null;
                          }),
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
                    onChanged: locked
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
                          onSelected: locked
                              ? null
                              : (_) => setState(() => file = choice),
                        ),
                    ],
                  ),
                  if (file)
                    OutlinedButton.icon(
                      onPressed: locked ? null : pick,
                      icon: const Icon(Icons.attach_file),
                      label: Text(
                        picking
                            ? 'Выбор документа…'
                            : document?.name ?? 'Выбрать документ',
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
          onPressed: locked || missingRevision || (file && document == null)
              ? null
              : save,
          child: Text(busy ? 'Сохранение…' : 'Сохранить'),
        ),
      ],
    ),
  );
}
