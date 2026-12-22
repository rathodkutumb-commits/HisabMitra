// Merges per-feature string fragments into the ARB files used by
// `flutter gen-l10n`, and fails if English and Gujarati drift apart.
//
//   l10n/en/*.json  ─┐
//                    ├─► lib/l10n/app_en.arb, lib/l10n/app_gu.arb
//   l10n/gu/*.json  ─┘
//
//   l10n/{en,gu}/push.json ─► supabase/functions/send-push/strings.json
//   (push notification texts, written by the server in the recipient's
//   language; same checks, not part of the app's ARB files)
//
// Usage: dart run tool/build_l10n.dart && flutter gen-l10n
//
// English fragments may contain "@key" metadata (placeholders). Gujarati
// fragments contain translations only.
import 'dart:convert';
import 'dart:io';

const _pushFile = 'push.json';
const _pushOut = 'supabase/functions/send-push/strings.json';

Map<String, Object?> _readDir(String locale, {required bool push}) {
  final dir = Directory('l10n/$locale');
  final files =
      dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.json'))
          .where((f) => (f.uri.pathSegments.last == _pushFile) == push)
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  final merged = <String, Object?>{};
  for (final file in files) {
    final data = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
    for (final entry in data.entries) {
      if (merged.containsKey(entry.key)) {
        stderr.writeln('Duplicate key "${entry.key}" in ${file.path}');
        exit(1);
      }
      merged[entry.key] = entry.value;
    }
  }
  return merged;
}

Set<String> _placeholders(String text) =>
    // Only real placeholders: `{name}` or `{name,` (ICU plural/select).
    RegExp(r'\{(\w+)[},]').allMatches(text).map((m) => m.group(1)!).toSet();

/// Missing translations and placeholder mismatches between [en] and [gu].
List<String> _check(Map<String, Object?> en, Map<String, Object?> gu) {
  final enKeys = en.keys.where((k) => !k.startsWith('@')).toSet();
  final guKeys = gu.keys.where((k) => !k.startsWith('@')).toSet();
  final errors = <String>[];
  for (final k in enKeys.difference(guKeys)) {
    errors.add('Missing Gujarati translation: $k');
  }
  for (final k in guKeys.difference(enKeys)) {
    errors.add('Gujarati key not in English: $k');
  }
  for (final k in enKeys.intersection(guKeys)) {
    final a = _placeholders(en[k]! as String);
    final b = _placeholders(gu[k]! as String);
    if (!a.containsAll(b)) {
      errors.add('Placeholder mismatch for $k: en=$a gu=$b');
    }
  }
  return errors;
}

void main() {
  final en = _readDir('en', push: false);
  final gu = _readDir('gu', push: false);
  final pushEn = _readDir('en', push: true);
  final pushGu = _readDir('gu', push: true);

  final errors = [..._check(en, gu), ..._check(pushEn, pushGu)];
  for (final k in pushEn.keys) {
    // The server fills placeholders itself: every push text is a string.
    if (pushEn[k] is! String || pushGu[k] is! String) {
      errors.add('Push text $k must be a string in both languages');
    }
  }
  if (errors.isNotEmpty) {
    errors.forEach(stderr.writeln);
    exit(1);
  }

  const encoder = JsonEncoder.withIndent('  ');
  File('lib/l10n/app_en.arb')
      .writeAsStringSync('${encoder.convert({'@@locale': 'en', ...en})}\n');
  File('lib/l10n/app_gu.arb')
      .writeAsStringSync('${encoder.convert({'@@locale': 'gu', ...gu})}\n');
  File(_pushOut).writeAsStringSync(
    '${encoder.convert({'en': pushEn, 'gu': pushGu})}\n',
  );
  final count = en.keys.where((k) => !k.startsWith('@')).length;
  stdout.writeln(
    'Wrote $count strings and ${pushEn.length} push texts for en and gu.',
  );
}
