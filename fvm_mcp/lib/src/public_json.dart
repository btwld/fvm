import 'dart:convert';

typedef _Json = Map<String, Object?>;

// Validate the fields common to supported CLI versions, preserving formatting
// and additional fields. Never strip warnings to salvage JSON.
String validatedResponse(String name, String text) {
  final value = jsonDecode(text) as _Json;
  final valid = switch (name) {
    'list' => value['versions'] is List && value['size'] is String,
    'releases' => value['versions'] is List && value['channels'] is _Json,
    'cleanup' =>
      value['upgrades'] is List &&
          value['unused'] is List &&
          value['removable'] is List,
    _ => false,
  };
  if (!valid) throw const FormatException('Unexpected FVM response');
  return text;
}

_Json _payload(String text, String key) {
  final value = jsonDecode(text) as _Json;
  return value[key] as _Json;
}

String _encode(String key, _Json data, bool compress) {
  final encoder = compress
      ? const JsonEncoder()
      : const JsonEncoder.withIndent('  ');
  return encoder.convert({key: data});
}

// Older CLIs serialize the entire environment, nested configuration and
// authenticated Git URLs. Only copy known fields with their expected types.
String publicContext(String text, {required bool compress}) {
  final context = _payload(text, 'context');
  final result = <String, Object?>{
    for (final key in const [
      'fvmVersion',
      'workingDirectory',
      'fvmDir',
      'gitCachePath',
      'globalCacheLink',
      'globalCacheBinPath',
      'versionsCachePath',
      'projectsRegistryPath',
      'appConfigPath',
      'logLevel',
    ])
      if (context[key] case final String value when !value.contains('://'))
        key: value,
    for (final key in const [
      'isTest',
      'gitCache',
      'runPubGetOnSdkChanges',
      'updateCheckDisabled',
      'privilegedAccess',
      'isCI',
      'skipInputRequested',
      'skipInput',
      'stdinHasTerminal',
    ])
      if (context[key] case final bool value) key: value,
    if (context['flutterUrl'] == 'https://github.com/flutter/flutter.git')
      'flutterUrl': context['flutterUrl'],
    if (context['lastUpdateCheck'] case final String date
        when DateTime.tryParse(date) != null)
      'lastUpdateCheck': date
    else if (context.containsKey('lastUpdateCheck') &&
        context['lastUpdateCheck'] == null)
      'lastUpdateCheck': null,
  };
  return _encode('context', result, compress);
}

// A project may embed credentials in its custom Flutter remote or any of
// the Git dependencies in its JSON-encoded pubspec. Keep the SDK metadata.
String publicProject(String text, {required bool compress}) {
  final project = _payload(text, 'project');
  final config = project['config'] as _Json?;
  if (config != null) {
    config.remove('flutterUrl');
    for (final name in ['cachePath', 'gitCachePath']) {
      final value = config[name];
      if (value is! String || value.contains('://')) config.remove(name);
    }
  }
  if (project['pubspec'] case final Object value) {
    final pubspec = (value is String ? jsonDecode(value) : value) as _Json;
    final summary = <String, Object?>{
      for (final key in const ['name', 'version', 'environment'])
        if (pubspec.containsKey(key)) key: pubspec[key],
    };
    project['pubspec'] = value is String ? jsonEncode(summary) : summary;
  }
  return _encode('project', project, compress);
}
