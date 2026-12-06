import 'dart:io';

import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/exceptions.dart';
import 'download_record.dart';
import 'download_repository.dart';

/// Default [DownloadRepository] persisting records in a Hive CE box.
///
/// The box and its directory are created automatically on first use; no
/// explicit init call is required.
class HiveDownloadRepository implements DownloadRepository {
  HiveDownloadRepository({
    this._boxName = defaultBoxName,
    this._directory,
  });

  /// Default name of the Hive box holding download records.
  static const String defaultBoxName = 'nice_downloader_records';

  final String _boxName;
  final String? _directory;
  Box<DownloadRecord>? _box;

  Future<Box<DownloadRecord>> _openBox() async {
    final box = _box;
    if (box != null && box.isOpen) return box;

    try {
      final explicitDir = _directory;
      if (explicitDir != null) {
        return await _openAt(explicitDir);
      }

      // 1. Default Flutter documents folder (creates it if missing).
      try {
        await Hive.initFlutter();
        final docsDir = await getApplicationDocumentsDirectory();
        return await _openAt(docsDir.path);
      } catch (_) {
        // Documents can be unavailable (pure Dart) or unwritable (e.g. an
        // unmounted OneDrive Documents folder on Windows).
      }

      // 2. Fallback to Flutter app support directory (local AppData on Windows).
      try {
        final supportDir = await getApplicationSupportDirectory();
        return await _openAt(supportDir.path);
      } catch (_) {
        // Pure Dart environment without path_provider plugins.
      }

      // 3. Final fallback to a dedicated folder in systemTemp.
      final tempDir =
          Directory(p.join(Directory.systemTemp.path, 'nice_downloader'));
      return await _openAt(tempDir.path);
    } catch (e) {
      throw StorageException('Failed to open Hive box "$_boxName".', cause: e);
    }
  }

  Future<Box<DownloadRecord>> _openAt(String directoryPath) async {
    final dir = Directory(directoryPath);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    if (!Hive.isAdapterRegistered(downloadRecordTypeId)) {
      Hive.registerAdapter(DownloadRecordAdapter());
    }
    return _box = await Hive.openBox<DownloadRecord>(
      _boxName,
      path: dir.path,
    );
  }

  @override
  Future<DownloadRecord?> find(String url) async =>
      (await _openBox()).get(url);

  @override
  Future<void> put(DownloadRecord record) async =>
      (await _openBox()).put(record.url, record);

  @override
  Future<void> delete(String url) async => (await _openBox()).delete(url);

  @override
  Future<List<DownloadRecord>> findAll() async =>
      (await _openBox()).values.toList(growable: false);
}
