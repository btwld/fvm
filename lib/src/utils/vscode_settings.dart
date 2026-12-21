import 'dart:convert';

import 'package:jsonc/jsonc.dart';

import 'pretty_json.dart';

const _sdkKey = 'dart.flutterSdkPath';

// jsonc validates the document but does not expose source positions. Keep
// strings and comments whole so braces and property names inside them are inert.
final _token = RegExp(
  r'"(?:[^"\\]|\\.)*"|//[^\r\n]*|/\*[\s\S]*?\*/|null|\S',
);

/// Edit only the SDK setting, leaving the surrounding JSONC intact.
String updateVsCodeSdkPath(
  String source,
  String sdkPath, {
  required bool workspace,
}) {
  if (source.trim().isEmpty) {
    final settings = {_sdkKey: sdkPath};

    return prettyJson(workspace ? {'settings': settings} : settings);
  }

  final tokens = <RegExpMatch>[];
  for (final token in _token.allMatches(source)) {
    final text = token[0]!;
    if (text == '/') throw const FormatException('Invalid JSONC comment.');
    if (!text.startsWith('/')) tokens.add(token);
  }
  if (jsonc.decode(source) is! Map) {
    throw const FormatException('Expected a settings object.');
  }

  // Find the value of a direct property of the given object, never a nested
  // setting or one in another folder. Duplicate target keys are ambiguous.
  int? valueIndex(int object, String key) {
    int? index;
    var depth = 0;
    for (var i = object; i < tokens.length; i++) {
      final token = tokens[i][0];
      if (token == '{') depth++;
      if (token == '}') depth--;
      if (depth == 0) break;
      if (depth == 1 && token == ':' && jsonDecode(tokens[i - 1][0]!) == key) {
        if (index != null) throw FormatException('Duplicate "$key" setting.');
        index = i + 1;
      }
    }

    return index;
  }

  final encoded = jsonEncode(sdkPath);
  final entry = '"$_sdkKey": $encoded';
  final object = workspace ? valueIndex(0, 'settings') : 0;
  if (object == null) {
    return _insert(source, tokens[0], tokens[1], '"settings": {$entry}');
  }
  if (tokens[object][0] != '{') {
    throw const FormatException('Expected "settings" to be an object.');
  }

  final index = valueIndex(object, _sdkKey);
  if (index == null) {
    return _insert(source, tokens[object], tokens[object + 1], entry);
  }
  final value = tokens[index];
  if (value[0] != 'null' && !value[0]!.startsWith('"')) {
    throw const FormatException('Expected a string or null for "$_sdkKey".');
  }
  if (jsonDecode(value[0]!) == sdkPath) return source;

  return source.replaceRange(value.start, value.end, encoded);
}

// Insert first so existing trailing commas and comments stay attached.
String _insert(String source, Match open, Match next, String entry) {
  final empty = next[0] == '}';
  final gap = source.substring(open.end, next.start);
  final newline = gap.contains('\r\n') ? '\r\n' : '\n';
  final multiline = gap.contains('\n');
  var prefix = '';
  if (multiline) {
    final line = gap.substring(gap.lastIndexOf('\n') + 1);
    final indent = RegExp(r'^[ \t]*').firstMatch(line)![0]!;
    final unit = RegExp(r'\n([ \t]+)"').firstMatch(source)?[1] ?? '  ';
    prefix = '$newline$indent${empty ? unit : ''}';
  }
  final comma = empty ? '' : (multiline || gap.isNotEmpty ? ',' : ', ');

  return source.replaceRange(open.end, open.end, '$prefix$entry$comma');
}
