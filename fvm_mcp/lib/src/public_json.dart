import 'dart:convert';

typedef _Json = Map<String, Object?>;

// Validate the fields common to supported CLI versions, preserving formatting
// and additional fields. Never strip warnings to salvage JSON.
String validatedResponse(String name, String text) {
  _validatedJson(name, text);
  return text;
}

_Json _validatedJson(String name, String text) {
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
  return value;
}

String installedSdk(String text, String target, {required bool legacy}) {
  final response = _validatedJson('list', text);
  var matches = 0;
  for (final sdk in (response['versions'] as List).cast<_Json>()) {
    final name = sdk['name'] as String;
    final fork = sdk['fork'] as String?;
    if (fork == target || name.contains('/') || fork?.contains('/') == true) {
      throw const FormatException();
    }
    if ((fork == null ? name : '$fork/$name') != target) continue;
    // FVM 3 lists every top-level directory, including fork containers.
    if (legacy &&
        (fork != null || (sdk['flutterSdkVersion'] as String).trim().isEmpty)) {
      throw const FormatException();
    }
    matches++;
  }
  if (matches != 1) throw const FormatException();
  return target;
}

_Json _fields(
  _Json data,
  Iterable<String> strings, [
  List<String> flags = const [],
]) => {
  for (final key in strings)
    if (data[key] case final String value when !value.contains('://'))
      key: value,
  for (final key in flags)
    if (data[key] case final bool value) key: value,
};

_Json _payload(String text, String key, String requiredField) {
  final value = jsonDecode(text) as _Json;
  final data = value[key] as _Json;
  final id = data[requiredField];
  if (id is! String || id.trim().isEmpty || id.contains('://')) {
    throw const FormatException();
  }
  return data;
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
  final context = _payload(text, 'context', 'fvmVersion');
  final result = <String, Object?>{
    ..._fields(
      context,
      const [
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
      ],
      const [
        'isTest',
        'gitCache',
        'runPubGetOnSdkChanges',
        'updateCheckDisabled',
        'privilegedAccess',
        'isCI',
        'skipInputRequested',
        'skipInput',
        'stdinHasTerminal',
      ],
    ),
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

_Json _flavors(_Json data) => {
  if (data['flavors'] case final _Json flavors)
    'flavors': _fields(
      flavors,
      flavors.keys.where((name) => !name.contains('://')),
    ),
};

// Older FVM versions encode the pubspec as a JSON string. Keep that shape
// without forwarding dependency URLs or arbitrary manifest fields.
Object _publicPubspec(Object value) {
  final pubspec = (value is String ? jsonDecode(value) : value) as _Json;
  final summary = {
    ..._fields(pubspec, const ['name', 'version']),
    if (pubspec['environment'] case final _Json env)
      'environment': _fields(env, const ['sdk', 'flutter']),
  };
  return value is String ? jsonEncode(summary) : summary;
}

String publicProject(String text, {required bool compress}) {
  final project = _payload(text, 'project', 'path');
  return _encode('project', {
    ..._fields(
      project,
      const [
        'path',
        'name',
        'activeFlavor',
        'dartToolGeneratorVersion',
        'dartToolVersion',
        'localFvmPath',
        'localVersionsCachePath',
        'localVersionSymlinkPath',
        'gitIgnorePath',
        'pubspecPath',
        'configPath',
        'legacyConfigPath',
      ],
      const ['isFlutter', 'hasConfig', 'hasPubspec'],
    ),
    ..._flavors(project),
    for (final key in const ['config', 'pinnedVersion', 'pubspec'])
      if (project.containsKey(key) && project[key] == null) key: null,
    if (project['pinnedVersion'] case final _Json version)
      'pinnedVersion': _fields(version, const [
        'name',
        'type',
        'fork',
        'releaseChannel',
      ]),
    if (project['config'] case final _Json config)
      'config': {
        ..._fields(
          config,
          const ['flutter', 'cachePath', 'gitCachePath'],
          const [
            'useGitCache',
            'privilegedAccess',
            'runPubGetOnSdkChanges',
            'updateVscodeSettings',
            'updateGitIgnore',
            'updateMelosSettings',
          ],
        ),
        ..._flavors(config),
      },
    if (project['pubspec'] case final Object value)
      'pubspec': _publicPubspec(value),
  }, compress);
}
