import 'upload_record.dart';

/// Where resumable-upload state is stored.
abstract class UploadRepository {
  Future<UploadRecord?> find(String key);
  Future<void> put(UploadRecord record);
  Future<void> delete(String key);
  Future<List<UploadRecord>> findAll();
}

/// Keeps records in memory only (tests, or apps that don't want
/// resume-after-restart for uploads).
class InMemoryUploadRepository implements UploadRepository {
  final Map<String, UploadRecord> _records = {};

  @override
  Future<UploadRecord?> find(String key) async => _records[key];

  @override
  Future<void> put(UploadRecord record) async => _records[record.key] = record;

  @override
  Future<void> delete(String key) async => _records.remove(key);

  @override
  Future<List<UploadRecord>> findAll() async =>
      _records.values.toList(growable: false);
}
