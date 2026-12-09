import 'dart:typed_data';

import 'api.dart';

const missingResourceRevision =
    'Не удалось проверить версию ресурса или папки. Обновите каталог и откройте форму заново.';

int? resourceRevision(Object? value) =>
    value is int && value > 0 ? value : null;

// Confirmation can span two catalogs in which the same label names different
// channels. Unlike a picker, always show the immutable address here.
String resourceAudience(Map<String, String> names, String? channel) {
  if (channel == null) return 'Вся организация';
  final name = names[channel];
  return name == null || name == channel ? channel : '$name ($channel)';
}

Uri? resourceLink(String raw) {
  // The server limits UTF-16 code units of the input, not the encoded URI.
  if (raw.length > 2048) return null;
  final authority = RegExp(
    r'^https?://([^/?#]+)',
    caseSensitive: false,
  ).firstMatch(raw)?.group(1);
  if (authority == null ||
      authority.contains(RegExp('[@%]')) ||
      RegExp(r'[\s\\\x00-\x1f\x7f]').hasMatch(raw)) {
    return null;
  }
  final uri = Uri.tryParse(raw);
  if (uri == null ||
      !{'https', 'http'}.contains(uri.scheme) ||
      !uri.hasAuthority ||
      uri.host.isEmpty ||
      uri.authority.contains(RegExp('[@%]'))) {
    return null;
  }
  return uri;
}

typedef ResourceFile = ({String id, String name, int size});
typedef ResourceTarget = ({
  String? itemId,
  String title,
  String? url,
  ResourceFile? file,
  String? folderId,
  String? department,
  int? revision,
  int? folderRevision,
});

class ResourceCatalog {
  final List<Json> folders, items, files;
  final bool structured;
  late final folderLabels = _folderLabels();
  ResourceCatalog.fromJson(Json json)
    : structured = json['folders'] is List && json['items'] is List,
      folders = List<Json>.from(json['folders'] ?? []),
      items = List<Json>.from(json['items'] ?? []),
      files = List<Json>.from(json['files'] ?? []) {
    // `files` is the old flat projection and may contain the same document.
    final listed = {
      for (final item in items)
        if (item['file'] != null) item['file']['id'],
    };
    files.removeWhere((f) => listed.contains(f['id']));
  }

  Map<String, String> _folderLabels() {
    (String?, String) key(Json f) => (
      f['department'] as String?,
      (f['name'] as String).trim().toLowerCase(),
    );
    final seen = <(String?, String)>{}, duplicate = <(String?, String)>{};
    for (final f in folders) {
      if (!seen.add(key(f))) duplicate.add(key(f));
    }
    return {
      for (final f in folders)
        f['id'] as String: duplicate.contains(key(f))
            ? '${f['name']} (${f['id']})'
            : f['name'] as String,
    };
  }

  // Capture values, not mutable JSON maps. On an older read-only catalog the
  // revisions can be absent, but the source, identity and scope must match.
  ResourceTarget? target({String? itemId, String? legacyFileId}) {
    Json? row, parent, binary;
    if (itemId != null && itemId.isNotEmpty && legacyFileId == null) {
      row = items.where((r) => r['id'] == itemId).singleOrNull;
      final folderId = row?['folderId'];
      if (row == null || folderId is! String || folderId.isEmpty) return null;
      parent = folders.where((f) => f['id'] == folderId).singleOrNull;
      if (parent == null) return null;
      binary = row['file'] as Json?;
    } else if (itemId == null &&
        legacyFileId != null &&
        legacyFileId.isNotEmpty) {
      binary = files.where((f) => f['id'] == legacyFileId).singleOrNull;
    } else {
      return null;
    }
    final title = row?['title'] ?? binary?['name'],
        url = row?['url'] as String?;
    if (title is! String || (url == null) == (binary == null)) return null;
    ResourceFile? file;
    if (binary != null) {
      final id = binary['id'], name = binary['name'], size = binary['size'];
      if (id is! String ||
          id.isEmpty ||
          name is! String ||
          name.isEmpty ||
          size is! int ||
          size < 0) {
        return null;
      }
      file = (id: id, name: name, size: size);
    }
    return (
      itemId: itemId,
      title: title,
      url: url,
      file: file,
      folderId: parent?['id'] as String?,
      department: parent?['department'] as String?,
      revision: resourceRevision(row?['revision']),
      folderRevision: resourceRevision(parent?['revision']),
    );
  }
}

class ResourceApi {
  final ChatApi api;
  ResourceApi(this.api);
  Future<ResourceCatalog> fetch() async =>
      ResourceCatalog.fromJson(await api.get('/api/resources'));
  String _path(String collection, String? id) =>
      '/api/resources/$collection${id == null ? '' : '/${Uri.encodeComponent(id)}'}';

  void _checkRevisions(String? id, Json fields, {bool item = false}) {
    bool versioned(Object? id, Object? revision) =>
        id is String && id.isNotEmpty && resourceRevision(revision) != null;
    if ((id != null && !versioned(id, fields['expectedRevision'])) ||
        (item &&
            !versioned(fields['folderId'], fields['expectedFolderRevision']))) {
      throw const ClientError(missingResourceRevision);
    }
  }

  Future<Json> saveFolder(String? id, Json fields) async {
    _checkRevisions(id, fields);
    return api.post(_path('folders', id), fields);
  }

  Future<void> saveItem(
    String? id,
    Json fields, {
    (String, Uint8List)? picked,
    Future<void> Function()? recheckStagedAudience,
    void Function()? checkAccess,
  }) async {
    // Validate before staging; never upload an unpublishable file.
    _checkRevisions(id, fields, item: true);
    final body = {...fields};
    String? draft;
    try {
      if (picked != null) {
        final (name, bytes) = picked;
        final f = await api.upload('resource-draft', name, bytes);
        final fileId = f['id'];
        if (fileId is! String || fileId.isEmpty) {
          throw const ClientError('Сервер не подтвердил загрузку документа.');
        }
        draft = fileId;
        if ((f.containsKey('name') && f['name'] != name) ||
            (f.containsKey('size') && f['size'] != bytes.length)) {
          throw const ClientError(
            'Данные загруженного и выбранного файла не совпадают.',
          );
        }
        body.remove('url');
        body['fileId'] = draft;
        if (recheckStagedAudience != null) await recheckStagedAudience();
      }
      // Staging is private. Recheck the still-open form and current authority
      // before attaching the draft to a visible item, including after upload.
      checkAccess?.call();
      await api.post(_path('items', id), body);
    } catch (_) {
      // Only a private, unassigned draft can be discarded. A committed item is safe
      // even if its POST succeeded on the server but the response was lost.
      if (draft != null) {
        try {
          await api.post('${_path('drafts', draft)}/delete', {});
        } catch (_) {}
      }
      rethrow;
    }
  }

  Future<Json> deleteIfCurrent({
    required bool folder,
    required String id,
    required int expectedRevision,
  }) async {
    final body = {'expectedRevision': expectedRevision};
    _checkRevisions(id, body);
    return api.post(
      '${_path(folder ? 'folders' : 'items', id)}/delete-if-current',
      body,
    );
  }
}
