/// Turns a name that came from the network (a `Content-Disposition` header or
/// a URL segment) into a plain file name that cannot escape the download
/// directory. Returns `null` when nothing usable is left.
String? safeFileName(String? raw) {
  if (raw == null) return null;
  // Keep only the last path component, whatever separator was used.
  var name = raw.replaceAll('\\', '/').split('/').last.trim();
  // Control characters and characters Windows forbids in file names.
  name = name.replaceAll(RegExp(r'[\x00-\x1f<>:"|?*]'), '_');
  // Windows silently drops trailing dots/spaces.
  name = name.replaceAll(RegExp(r'[. ]+$'), '');
  if (name.isEmpty || name == '.' || name == '..') return null;
  if (name.length > 180) {
    final dot = name.lastIndexOf('.');
    final ext = dot > 0 && name.length - dot <= 12 ? name.substring(dot) : '';
    name = name.substring(0, 180 - ext.length) + ext;
  }
  return name;
}
