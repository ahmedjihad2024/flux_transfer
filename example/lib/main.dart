import 'package:material_ui/material_ui.dart';
import 'package:flux_transfer/flux_transfer.dart';

import 'src/home_page.dart';
import 'src/theme.dart';

void main() => runApp(const DownloadManagerApp());

class DownloadManagerApp extends StatefulWidget {
  const DownloadManagerApp({super.key});

  @override
  State<DownloadManagerApp> createState() => _DownloadManagerAppState();
}

class _DownloadManagerAppState extends State<DownloadManagerApp> {
  final UploadManager _uploadManager = UploadManager(
    config: const UploadConfig(waitForConnection: true),
  );

  @override
  void dispose() {
    _uploadManager.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Flux Transfer',
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(),
      home: HomePage(uploadManager: _uploadManager),
    );
  }
}
