part of 'editor_screen.dart';

T? _atIndex<T>(List<T> items, int index) => index >= 0 && index < items.length ? items[index] : null;

Map<String, Object?> _workspaceSnapshot(List<_Folder> folders, _Folder? selected) => {
  'selected': selected == null ? -1 : folders.indexOf(selected),
  'folders': [
    for (final folder in folders)
      {
        'root': folder.project.root,
        'chat': folder.chatHistory.snapshot(),
        if (folder.project case final SshProject remote) 'host': hostToJson(remote.host),
        'tree': folder.showTree,
        'expanded': folder.expanded.toList(),
        'active': folder.active == null ? -1 : folder.documents.indexOf(folder.active!),
        'documents': [
          for (final doc in folder.documents)
            {
              'root': doc.files.root,
              'remote': doc.files is SshProject,
              'path': doc.source.path,
              if (doc.readOnly) 'viewSize': doc.viewSize,
              if (doc.pendingCreation) 'new': true,
              if (doc.aiDraft) 'aiDraft': true,
              // Keep the exact baseline for conflict checks, BOM and line endings.
              'original': base64Encode(doc.source.bytes),
              if (doc.controller.text != doc.saved) 'draft': doc.controller.text,
              'base': doc.controller.selection.baseOffset,
              'extent': doc.controller.selection.extentOffset,
              'preview': doc.markdownPreview,
              if (doc.manualSave) 'manualSave': true,
              if (doc.versions.isNotEmpty)
                'versions': [
                  for (final v in doc.versions)
                    {'at': v.at.millisecondsSinceEpoch, 'data': base64Encode(v.box.concatenation())},
                ],
            },
        ],
      },
  ],
};

Iterable<_Folder> _restoreFolders(Map<String, dynamic> state, WidgetRef ref) sync* {
  for (final json in (state['folders'] as List).cast<Map<String, dynamic>>()) {
    final root = json['root'] as String;
    final host = json['host'] as Map<String, dynamic>?;
    final project = host == null
        ? LocalProjectFiles(root)
        : SshProject.resume(
            root,
            hostFromJson(host),
            ref.read(sftpServiceProvider),
            ref.read(sftpBrowserServiceProvider),
          );
    final folder = _Folder(project)
      ..showTree = json['tree'] as bool
      ..expanded.addAll((json['expanded'] as List).cast<String>());
    if (json['chat'] case final Map<String, dynamic> history) folder.chatHistory.restore(history);
    for (final entry in (json['documents'] as List).cast<Map<String, dynamic>>()) {
      final origin = entry['root'] as String;
      final remote = entry['remote'] as bool;
      final files = remote == (project is SshProject) && origin == root
          ? project
          : remote
          ? (project as SshProject).at(origin)
          : LocalProjectFiles(origin);
      final source = ProjectText.decode(entry['path'] as String, base64Decode(entry['original'] as String));
      final draft = entry['draft'] as String?;
      final doc = _Document(files, source, viewSize: entry['viewSize'] as int?)
        ..markdownPreview = entry['preview'] as bool
        ..pendingCreation = entry['new'] == true
        ..aiDraft = entry['aiDraft'] == true
        ..dirty = draft != null || entry['new'] == true;
      doc.manualSave = entry['manualSave'] == true;
      for (final v in (entry['versions'] as List? ?? const []).cast<Map<String, dynamic>>()) {
        doc.versions.add((
          at: DateTime.fromMillisecondsSinceEpoch(v['at'] as int),
          box: SecretBox.fromConcatenation(base64Decode(v['data'] as String), nonceLength: 12, macLength: 16),
        ));
      }
      doc.controller.value = TextEditingValue(
        text: draft ?? source.text,
        selection: TextSelection(baseOffset: entry['base'] as int, extentOffset: entry['extent'] as int),
      );
      folder.documents.add(doc);
    }
    folder.active = _atIndex(folder.documents, json['active'] as int);
    yield folder;
  }
}
