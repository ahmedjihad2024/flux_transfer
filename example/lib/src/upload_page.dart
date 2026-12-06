import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flux_transfer/flux_transfer.dart';
import 'package:path_provider/path_provider.dart';

import 'speed_options.dart';
import 'theme.dart';

/// Small native file upload playground for testing a tus 1.0 server.
class TusUploadPage extends StatefulWidget {
  const TusUploadPage({super.key, required this.manager});

  final UploadManager manager;

  @override
  State<TusUploadPage> createState() => _TusUploadPageState();
}

class _TusUploadPageState extends State<TusUploadPage> {
  final _urlController = TextEditingController();
  final _metadataKeyController = TextEditingController();
  final _metadataValueController = TextEditingController();
  final _tokenController = TextEditingController();
  final List<UploadTask> _tasks = [];
  SpeedOption _speedLimit = SpeedOption.all.first;
  String? _filePath;
  String? _fileName;
  bool _isPicking = false;
  bool _isRestoring = false;

  @override
  void initState() {
    super.initState();
    _tasks.addAll(widget.manager.tasks);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_restoreUploads(showMessage: false));
    });
  }

  @override
  void dispose() {
    _urlController.dispose();
    _metadataKeyController.dispose();
    _metadataValueController.dispose();
    _tokenController.dispose();
    super.dispose();
  }

  Future<void> _pickFile() async {
    setState(() => _isPicking = true);
    try {
      final file = await FilePicker.pickFile();
      if (!mounted || file == null) return;
      final path = file.path;
      if (path == null) {
        _showMessage('The selected file is not available as a local file.');
        return;
      }
      final directory = await getApplicationDocumentsDirectory();
      final safeName = file.name.replaceAll(RegExp(r'[\\/]'), '_');
      final savedPath =
          '${directory.path}${Platform.pathSeparator}'
          'nice-upload-${DateTime.now().microsecondsSinceEpoch}-$safeName';
      await File(path).copy(savedPath);
      if (!mounted) return;
      setState(() {
        _filePath = savedPath;
        _fileName = file.name;
      });
    } on Object catch (error) {
      _showMessage('Could not open the file picker: $error');
    } finally {
      if (mounted) setState(() => _isPicking = false);
    }
  }

  Future<void> _startUpload() async {
    final url = _urlController.text.trim();
    final uri = Uri.tryParse(url);
    if (uri == null || !(uri.isScheme('http') || uri.isScheme('https'))) {
      _showMessage('Enter a valid tus creation URL (http or https).');
      return;
    }
    final filePath = _filePath;
    if (filePath == null) {
      _showMessage('Choose a local file first.');
      return;
    }

    final metadataKey = _metadataKeyController.text.trim();
    final metadataValue = _metadataValueController.text;
    final token = _tokenController.text.trim();
    final headers = <String, String>{
      if (token.isNotEmpty)
        'Authorization': token.startsWith('Bearer ') ? token : 'Bearer $token',
    };

    try {
      final task = await widget.manager.createUpload(
        url: url,
        filePath: filePath,
        fileName: _fileName,
        id: 'tus-${DateTime.now().microsecondsSinceEpoch}',
        headers: headers,
        speedLimit: _speedLimit.bytesPerSecond,
        protocol: TusUploadProtocol(
          metadata: {if (metadataKey.isNotEmpty) metadataKey: metadataValue},
        ),
      );
      if (!mounted) return;
      setState(() => _tasks.insert(0, task));
      unawaited(task.start());
    } on Object catch (error) {
      _showMessage('Could not start the upload: $error');
    }
  }

  Future<void> _restoreUploads({bool showMessage = true}) async {
    if (_isRestoring) return;
    setState(() => _isRestoring = true);
    try {
      final token = _tokenController.text.trim();
      final restored = await widget.manager.restorePersistedUploads(
        rebuild: (record) => UploadRequest(
          url: record.url,
          filePath: record.filePath,
          id: record.id,
          fileName: _displayNameFromPath(record.filePath),
          headers: {
            if (token.isNotEmpty)
              'Authorization': token.startsWith('Bearer ')
                  ? token
                  : 'Bearer $token',
          },
          protocol: const TusUploadProtocol(),
        ),
      );
      if (!mounted) return;
      setState(() {
        for (final task in restored) {
          if (!_tasks.contains(task)) _tasks.add(task);
        }
      });
      if (showMessage && restored.isNotEmpty) {
        _showMessage('Restored ${restored.length} saved upload(s).');
      }
    } on Object catch (error) {
      _showMessage('Could not restore uploads: $error');
    } finally {
      if (mounted) setState(() => _isRestoring = false);
    }
  }

  Future<void> _removeTask(UploadTask task) async {
    if (!task.status.isFinished) await task.cancel();
    await widget.manager.remove(task);
    if (!mounted) return;
    setState(() => _tasks.remove(task));
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Tus upload test'),
        actions: [
          IconButton(
            tooltip: 'Restore saved uploads',
            onPressed: _isRestoring ? null : _restoreUploads,
            icon: _isRestoring
                ? const SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.restore_rounded),
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
              children: [
                _buildIntro(),
                const SizedBox(height: 16),
                _buildForm(),
                const SizedBox(height: 24),
                _buildTaskHeader(),
                const SizedBox(height: 12),
                if (_tasks.isEmpty)
                  const _UploadEmptyState()
                else
                  for (final task in _tasks)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: _UploadTaskCard(
                        key: ObjectKey(task),
                        task: task,
                        onRemove: () => _removeTask(task),
                      ),
                    ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildIntro() => const DecoratedBox(
    decoration: BoxDecoration(
      color: AppColors.surface,
      borderRadius: BorderRadius.all(Radius.circular(18)),
    ),
    child: Padding(
      padding: EdgeInsets.all(20),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.cloud_upload_outlined, color: AppColors.accent, size: 28),
          SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Resumable upload',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
                ),
                SizedBox(height: 6),
                Text(
                  'Connect to a tus 1.0 endpoint to try progress, pause, '
                  'resume, retry, and cancel.',
                  style: TextStyle(color: AppColors.textSecondary, height: 1.4),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );

  Widget _buildForm() => DecoratedBox(
    decoration: const BoxDecoration(
      color: AppColors.surface,
      borderRadius: BorderRadius.all(Radius.circular(18)),
    ),
    child: Padding(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _FieldLabel('Tus creation URL'),
          const SizedBox(height: 8),
          TextField(
            controller: _urlController,
            keyboardType: TextInputType.url,
            autocorrect: false,
            decoration: _inputDecoration(
              hint: 'https://api.example.com/api/upload',
              icon: Icons.link_rounded,
            ),
          ),
          const SizedBox(height: 16),
          const _FieldLabel('File'),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: _isPicking ? null : _pickFile,
            icon: _isPicking
                ? const SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.attach_file_rounded),
            label: Text(_fileName ?? 'Choose a file'),
            style: OutlinedButton.styleFrom(
              alignment: Alignment.centerLeft,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
              foregroundColor: AppColors.textPrimary,
              side: const BorderSide(color: AppColors.surfaceLight),
            ),
          ),
          if (_filePath case final path?) ...[
            const SizedBox(height: 6),
            Text(
              path,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: AppColors.textSecondary,
                fontSize: 12,
              ),
            ),
          ],
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const _FieldLabel('Metadata key'),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _metadataKeyController,
                      decoration: _inputDecoration(
                        hint: 'e.g. folderId',
                        icon: Icons.label_outline_rounded,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const _FieldLabel('Metadata value'),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _metadataValueController,
                      decoration: _inputDecoration(
                        hint: 'e.g. 123',
                        icon: Icons.short_text_rounded,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          const _FieldLabel('Bearer token (optional)'),
          const SizedBox(height: 8),
          TextField(
            controller: _tokenController,
            obscureText: true,
            decoration: _inputDecoration(
              hint: 'Paste an access token',
              icon: Icons.key_outlined,
            ),
          ),
          const SizedBox(height: 16),
          const _FieldLabel('Upload speed limit'),
          const SizedBox(height: 8),
          DropdownButtonFormField<SpeedOption>(
            initialValue: _speedLimit,
            decoration: _inputDecoration(
              hint: 'Max speed',
              icon: Icons.speed_rounded,
            ),
            items: [
              for (final option in SpeedOption.all)
                DropdownMenuItem(value: option, child: Text(option.label)),
            ],
            onChanged: (option) {
              if (option == null) return;
              setState(() => _speedLimit = option);
              for (final task in _tasks) {
                task.speedLimit = option.bytesPerSecond;
              }
            },
          ),
          const SizedBox(height: 20),
          FilledButton.icon(
            onPressed: _startUpload,
            icon: const Icon(Icons.cloud_upload_rounded),
            label: const Text('Start tus upload'),
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.accent,
              minimumSize: const Size.fromHeight(52),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
            ),
          ),
          const SizedBox(height: 8),
          const Text(
            'Use a metadata key your server recognizes. The library also '
            'supports optional creation query parameters and headers.',
            style: TextStyle(
              color: AppColors.textSecondary,
              fontSize: 12,
              height: 1.4,
            ),
          ),
        ],
      ),
    ),
  );

  Widget _buildTaskHeader() => Row(
    children: [
      const Expanded(
        child: Text(
          'Uploads',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
        ),
      ),
      Text(
        '${_tasks.length}',
        style: const TextStyle(color: AppColors.textSecondary),
      ),
    ],
  );

  InputDecoration _inputDecoration({
    required String hint,
    required IconData icon,
  }) => InputDecoration(
    hintText: hint,
    hintStyle: const TextStyle(color: AppColors.textSecondary),
    prefixIcon: Icon(icon, color: AppColors.textSecondary, size: 20),
    filled: true,
    fillColor: AppColors.background,
    contentPadding: const EdgeInsets.symmetric(vertical: 15),
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(12),
      borderSide: BorderSide.none,
    ),
    focusedBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(12),
      borderSide: const BorderSide(color: AppColors.accent),
    ),
  );
}

String _displayNameFromPath(String path) {
  final name = path.split(RegExp(r'[\\/]')).last;
  return name.replaceFirst(RegExp(r'^nice-upload-\d+-'), '');
}

class _FieldLabel extends StatelessWidget {
  const _FieldLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Text(
    text,
    style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
  );
}

class _UploadEmptyState extends StatelessWidget {
  const _UploadEmptyState();

  @override
  Widget build(BuildContext context) => const Padding(
    padding: EdgeInsets.symmetric(vertical: 28),
    child: Column(
      children: [
        Icon(
          Icons.cloud_queue_rounded,
          size: 40,
          color: AppColors.textSecondary,
        ),
        SizedBox(height: 10),
        Text(
          'No uploads yet',
          style: TextStyle(color: AppColors.textSecondary, fontSize: 14),
        ),
      ],
    ),
  );
}

class _UploadTaskCard extends StatelessWidget {
  const _UploadTaskCard({
    super.key,
    required this.task,
    required this.onRemove,
  });

  final UploadTask task;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) => StreamBuilder<UploadProgress>(
    stream: task.progressStream,
    initialData: task.progress,
    builder: (context, snapshot) {
      final progress = snapshot.data ?? task.progress;
      final color = _statusColor(progress.status);
      final name =
          task.request.fileName ??
          task.request.filePath.split(RegExp(r'[\\/]')).last;
      final speed = progress.readableSpeed;
      return DecoratedBox(
        decoration: const BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.all(Radius.circular(16)),
        ),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.insert_drive_file_outlined,
                    color: color,
                    size: 22,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                  _TaskAction(task: task),
                  IconButton(
                    tooltip: 'Remove upload',
                    onPressed: onRemove,
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(99),
                child: LinearProgressIndicator(
                  value: progress.totalBytes > 0
                      ? progress.percent / 100
                      : (progress.status.isActive ? null : 0),
                  minHeight: 6,
                  backgroundColor: AppColors.surfaceLight,
                  color: color,
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '${progress.readableSent} of ${progress.readableTotal}'
                      '${speed == null ? '' : '  •  $speed'}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 12,
                      ),
                    ),
                  ),
                  Text(
                    _statusLabel(progress.status),
                    style: TextStyle(
                      color: color,
                      fontWeight: FontWeight.w600,
                      fontSize: 12,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '${progress.percent.toStringAsFixed(0)}%',
                    style: const TextStyle(
                      color: AppColors.textSecondary,
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
              if (progress.error case final error?) ...[
                const SizedBox(height: 8),
                Text(
                  error.toString(),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: AppColors.danger, fontSize: 12),
                ),
              ],
            ],
          ),
        ),
      );
    },
  );
}

class _TaskAction extends StatelessWidget {
  const _TaskAction({required this.task});

  final UploadTask task;

  @override
  Widget build(BuildContext context) {
    final status = task.status;
    if (status == UploadStatus.connecting) {
      return const Padding(
        padding: EdgeInsets.all(12),
        child: SizedBox.square(
          dimension: 18,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    if (status == UploadStatus.uploading) {
      return IconButton(
        tooltip: 'Pause',
        onPressed: task.pause,
        icon: const Icon(Icons.pause_rounded),
      );
    }
    if (status == UploadStatus.completed) {
      return const Padding(
        padding: EdgeInsets.all(12),
        child: Icon(Icons.check_circle_rounded, color: AppColors.success),
      );
    }
    return IconButton(
      tooltip: status == UploadStatus.failed ? 'Retry' : 'Resume',
      onPressed: () => unawaited(task.start()),
      icon: Icon(
        status == UploadStatus.failed
            ? Icons.restart_alt_rounded
            : Icons.play_arrow_rounded,
      ),
    );
  }
}

String _statusLabel(UploadStatus status) => switch (status) {
  UploadStatus.idle => 'Waiting',
  UploadStatus.connecting => 'Connecting',
  UploadStatus.uploading => 'Uploading',
  UploadStatus.paused => 'Paused',
  UploadStatus.completed => 'Completed',
  UploadStatus.failed => 'Failed',
  UploadStatus.canceled => 'Canceled',
};

Color _statusColor(UploadStatus status) => switch (status) {
  UploadStatus.completed => AppColors.success,
  UploadStatus.paused => AppColors.warning,
  UploadStatus.failed || UploadStatus.canceled => AppColors.danger,
  _ => AppColors.accent,
};
