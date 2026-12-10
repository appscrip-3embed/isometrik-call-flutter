import 'package:flutter/widgets.dart';

/// Leading words skipped when building initials ("Mr shweta kumar" → "SK").
const Set<String> _honorifics = <String>{
  'mr',
  'mrs',
  'ms',
  'miss',
  'mx',
  'dr',
  'prof',
  'sir',
  'shri',
  'smt',
  'kum',
};

/// Avatar initials for [name]: first letter of the first word, plus the first
/// letter of the last word when there are two or more words. Leading
/// honorifics (Mr, Mrs, Dr, …, with or without a trailing `.`) are ignored
/// unless the name is only an honorific. Returns `'?'` for a blank name.
///
/// **Reuse:** every avatar in the call UI (camera-off tile, mini tiles,
/// profile avatar, incoming screen) goes through this.
String isometrikInitials(String name) {
  var parts = name
      .trim()
      .split(RegExp(r'\s+'))
      .where((p) => p.isNotEmpty)
      .toList();
  if (parts.isEmpty) return '?';
  final withoutTitles = parts
      .skipWhile((p) => _honorifics.contains(_stripDots(p).toLowerCase()))
      .toList();
  if (withoutTitles.isNotEmpty) parts = withoutTitles;
  final first = _firstLetter(parts.first);
  if (parts.length == 1) return first.toUpperCase();
  return (first + _firstLetter(parts.last)).toUpperCase();
}

String _stripDots(String word) => word.replaceAll('.', '');

String _firstLetter(String word) {
  final cleaned = _stripDots(word);
  return (cleaned.isEmpty ? word : cleaned).characters.first;
}
