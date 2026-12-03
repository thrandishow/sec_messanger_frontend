import 'dart:typed_data';

import 'api.dart';

const missingResourceRevision =
    'Не удалось проверить версию ресурса или папки. Обновите каталог и откройте форму заново.';

int? resourceRevision(Object? value) =>
    value is int && value > 0 ? value : null;

Uri? resourceLink(String raw) {
  if (RegExp(r'[\s\\]').hasMatch(raw)) return null;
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

class ResourceCatalog {
  final List<Json> folders, items, files;
  final bool structured;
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
  }) async {
    // Validate before staging; never upload an unpublishable file.
    _checkRevisions(id, fields, item: true);
    final body = {...fields};
    String? draft;
    if (picked != null) {
      final f = await api.upload('resource-draft', picked.$1, picked.$2);
      draft = f['id'] as String;
      body.remove('url');
      body['fileId'] = draft;
    }
    try {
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

  Future<Json> remove(String collection, String id) =>
      api.post('${_path(collection, id)}/delete', {});
}
