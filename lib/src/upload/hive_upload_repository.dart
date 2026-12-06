import 'dart:convert';
import 'dart:io';

import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/exceptions.dart';
import 'upload_record.dart';
import 'upload_repository.dart';

/// Default [UploadRepository]: records are stored as JSON strings in a Hive
/// CE box, so no `TypeAdapter` (and no global Hive type id) is involved.
class HiveUploadRepository implements UploadRepository {
  HiveUploadRepository({String boxName = defaultBoxName, String? directory})
      : _boxName = boxName,
        _directory = directory;

  static const String defaultBoxName = 'nice_downloader_uploads';

  final String _boxName;
  final String? _directory;
  Box<String>? _box;

  Future<Box<String>> _openBox() async {
    final existing = _box;
    if (existing != null && existing.isOpen) return existing;
    try {
      final explicit = _directory;
      if (explicit != null) return await _openAt(explicit);
      try {
        await Hive.initFlutter();
        return await _openAt((await getApplicationDocumentsDirectory()).path);
      } on Object {
        // Documents folder unavailable — try the support folder next.
      }
      try {
        return await _openAt((await getApplicationSupportDirectory()).path);
      } on Object {
        // No Flutter plugins (pure Dart) — fall back to the temp folder.
      }
      return await _openAt(
          p.join(Directory.systemTemp.path, 'nice_downloader'));
    } on Object catch (e) {
      throw StorageException('Failed to open Hive box "$_boxName".', cause: e);
    }
  }

  Future<Box<String>> _openAt(String path) async {
    await Directory(path).create(recursive: true);
    return _box = await Hive.openBox<String>(_boxName, path: path);
  }

  @override
  Future<UploadRecord?> find(String key) async {
    final raw = (await _openBox()).get(key);
    return raw == null ? null : _decode(raw);
  }

  @override
  Future<void> put(UploadRecord record) async =>
      (await _openBox()).put(record.key, jsonEncode(record.toJson()));

  @override
  Future<void> delete(String key) async => (await _openBox()).delete(key);

  @override
  Future<List<UploadRecord>> findAll() async => [
        for (final raw in (await _openBox()).values)
          if (_decode(raw) case final record?) record,
      ];

  UploadRecord? _decode(String raw) {
    try {
      return UploadRecord.fromJson(
          (jsonDecode(raw) as Map).cast<String, Object?>());
    } on Object {
      return null; // corrupt entry — treat as absent
    }
  }
}
