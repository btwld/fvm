import 'dart:convert';
import 'dart:io';

/// cli_pkg reads licenses from the running isolate's package config, which
/// belongs to the nested release tool. Include the CLI's resolved runtime
/// dependencies through the license entry it reads for this tool.
Future<void> withCliNotices(
  Directory root,
  Directory tool,
  Future<void> Function() package,
) async {
  final notices = _cliNotices(root);
  final file = File.fromUri(tool.uri.resolve('LICENSE'));
  file.createSync(exclusive: true);
  try {
    file.writeAsStringSync(notices);
    await package();
  } finally {
    file.deleteSync();
  }
}

String _cliNotices(Directory root) {
  final config = root.uri.resolve('.dart_tool/package_config.json');
  List<Map<String, dynamic>> packages(Uri file) {
    final data = jsonDecode(File.fromUri(file).readAsStringSync()) as Map;
    return (data['packages'] as List).cast<Map<String, dynamic>>();
  }

  final locations = {
    for (final entry in packages(config))
      entry['name'] as String: config.resolve(entry['rootUri'] as String),
  };
  final graph = {
    for (final entry in packages(config.resolve('package_graph.json')))
      entry['name'] as String: entry,
  };

  // Pub lists devDependencies separately. Only follow runtime edges.
  final pending = ['fvm'];
  final seen = <String>{};
  while (pending.isNotEmpty) {
    final name = pending.removeLast();
    if (!seen.add(name)) continue;
    final entry = graph[name] ?? (throw StateError('Missing package $name'));
    pending.addAll((entry['dependencies'] as List).cast<String>());
  }
  seen.remove('fvm');

  final grouped = <String, List<String>>{};
  for (final name in seen.toList()..sort()) {
    final uri = locations[name] ?? (throw StateError('Missing path for $name'));
    final dir = Directory.fromUri(uri);
    final file = File.fromUri(dir.uri.resolve('LICENSE'));
    final text = file.existsSync() ? file.readAsStringSync() : '';
    if (text.trim().isEmpty) {
      throw StateError('Missing LICENSE for $name in ${dir.path}');
    }
    grouped.putIfAbsent(text, () => []).add('$name ${graph[name]!['version']}');
  }

  return [
    'FVM CLI dependencies',
    for (final entry in grouped.entries)
      '${entry.value.join(', ')}\n\n${entry.key}',
  ].join('\n\n');
}
