/// Tolerant JSON readers shared by the models. REST, MQTT and push payloads
/// sometimes send numbers and booleans as strings (or the reverse), so a
/// plain `as int?` cast would throw and drop the whole payload.
///
/// Internal: not exported from the package.
library;

String? jsonString(Object? v) {
  if (v == null) return null;
  if (v is String) return v;
  return v.toString();
}

int? jsonInt(Object? v) {
  if (v == null) return null;
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim());
  return null;
}

bool? jsonBool(Object? v) {
  if (v == null) return null;
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) {
    final n = v.trim().toLowerCase();
    if (n == 'true' || n == '1') return true;
    if (n == 'false' || n == '0') return false;
  }
  return null;
}

/// `json[key]` when it is an object, as a `Map<String, dynamic>`.
Map<String, dynamic>? jsonObject(Map<String, dynamic> json, String key) {
  final v = json[key];
  if (v is Map<String, dynamic>) return v;
  if (v is Map) return v.map((k, value) => MapEntry(k.toString(), value));
  return null;
}
