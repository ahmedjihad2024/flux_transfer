# Flux Transfer

<p align="center">
  <img src="https://raw.githubusercontent.com/ahmedjihad2024/flux_transfer/master/assets/flux_transfer_logo.png" alt="Flux Transfer logo" width="160">
</p>

[![pub package](https://img.shields.io/pub/v/flux_transfer.svg)](https://pub.dev/packages/flux_transfer)

A Flutter package for downloading and uploading files. It includes progress updates, pause and resume, speed limits, retries, and saved task state. Large downloads can use multiple connections. Resumable uploads use the tus protocol.

## Contents

- [Start here](#start-here)
  - [What it can do](#what-it-can-do)
  - [Install](#install)
  - [Quick start](#quick-start)
- [Downloads](#downloads)
  - [Progress](#showing-progress)
  - [Pause, resume, and cancel](#pause-resume-and-cancel)
  - [Speed limit](#speed-limit)
  - [Restore downloads after restart](#restore-downloads-after-app-restart)
  - [Request headers](#request-headers)
  - [Configuration](#configuration)
  - [How parallel downloads work](#how-parallel-downloads-work)
  - [Interceptors](#interceptors)
- [Uploads](#uploads)
  - [Choose an upload protocol](#choose-an-upload-protocol)
  - [tus and custom creation data](#tus-and-custom-creation-data)
  - [Backend requirements](#backend-requirements)
  - [Restore uploads after restart](#restore-uploads-after-app-restart)
- [More](#more)
  - [Error handling](#error-handling)
  - [Replace components](#replace-components)
  - [Troubleshooting](#troubleshooting)
  - [Example app](#example-app)
  - [License](#license)

## Start here

### What it can do

| | |
|---|---|
| ⚡ **Fast downloads** | Big files are split into up to 8 parallel connections automatically |
| ⏸️ **Pause & Resume** | Continue from the exact byte — even after closing the app |
| 🚦 **Speed limit** | Cap the download speed, change it live, or leave it at max |
| 🔁 **Auto retry** | Network dropped? It reconnects and continues by itself |
| 🛡️ **Data safety** | If the partial file gets damaged, it detects and re-downloads only the broken part |
| 🔌 **Interceptors** | Hook into every step (start, progress, complete, error…) for logging, analytics, etc. |
| ⬆️ **Uploads** | Same API for uploading: live progress, pause / resume / cancel, resumable uploads (tus) that survive app restarts |

---

### Install

```yaml
dependencies:
  flux_transfer: ^1.4.0
```

---

### Quick start

```dart
import 'package:flux_transfer/flux_transfer.dart';

// 1. Create ONE manager for your whole app
final manager = DownloadManager();

// 2. Create a download task
final task = await manager.createDownload(
  url: 'https://example.com/video.mp4',
  directory: '/storage/emulated/0/Download', // where to save
);

// 3. Listen to progress and start
task.progressStream.listen((progress) {
  print('${progress.percent}%  •  ${progress.readableSpeed ?? ''}');
});
await task.start();
```

That's it! The file name is taken from the server or the URL automatically (you can also pass `fileName:` yourself).

---

## Downloads

### Showing progress

Every event on `progressStream` is a `DownloadProgress` with everything your UI needs:

```dart
task.progressStream.listen((progress) {
  progress.status;              // downloading, paused, completed...
  progress.percent;             // 0.0 .. 100.0
  progress.downloadedBytes;     // 5242880
  progress.totalBytes;          // 104857600
  progress.readableDownloaded;  // "5.0 MB"   (nice for UI)
  progress.readableTotal;       // "100.0 MB"
  progress.readableSpeed;       // "2.3 MB/s" (null when not downloading)
  progress.error;               // the exception, when status == failed
});
```

You can also read the latest snapshot any time with `task.progress` (no stream needed).

#### Statuses

| Status | Meaning |
|---|---|
| `idle` | Created, not started yet |
| `connecting` | Opening the connection |
| `downloading` | Receiving bytes |
| `paused` | Stopped by you — resumable |
| `completed` | Finished successfully ✅ |
| `failed` | Error after all retries (see `progress.error`) |
| `canceled` | Canceled — file and saved state removed |

Handy helpers: `status.isActive`, `status.isFinished`, `status.canStart`.

---

### Pause, resume, and cancel

```dart
await task.pause();    // stop, keep the partial file
await task.resume();   // continue from the same byte
await task.start();    // same as resume (also retries a failed download)
await task.cancel();   // stop + delete the partial file
```

Invalid calls are safe — pausing an idle task or starting a running one simply does nothing.

---

### Speed limit

**If you don't set anything, downloads run at max speed.** Three ways to limit:

```dart
// 1. For all downloads:
DownloadManager(config: DownloadConfig(speedLimit: 2 * 1024 * 1024)); // 2 MB/s

// 2. For one download:
manager.createDownload(url: ..., directory: ..., speedLimit: 512 * 1024);

// 3. Change it WHILE downloading:
task.speedLimit = 1024 * 1024;  // 1 MB/s
task.speedLimit = null;         // back to max speed
```

The limit is the **total** speed — all parallel connections share it.

---

### Restore downloads after app restart

Progress is saved automatically (using Hive). When your app starts:

```dart
final tasks = await manager.restorePersistedDownloads();
// completed ones show as completed, partial ones as paused
for (final task in tasks) {
  // show in your UI; call task.start() to continue a paused one
}
```

A resumed download continues from where it stopped — even segmented ones continue every connection from its own offset.

---

### Request headers

```dart
manager.createDownload(
  url: 'https://api.example.com/files/report.pdf',
  directory: dir,
  headers: {'Authorization': 'Bearer $token'},
);
```

---

### Configuration

Everything has a sensible default — only set what you want to change:

```dart
final manager = DownloadManager(
  config: DownloadConfig(
    // hook into download lifecycle (logging, analytics...)
    interceptors: [LoggingInterceptor()],

    // wait for internet instead of failing when offline
    waitForConnection: true,

    // how failed attempts retry (default: 3 retries, exponential backoff)
    retryPolicy: ExponentialBackoffRetryPolicy(maxRetries: 5),

    // parallel connections (default: up to 8, only for files >= 4 MB)
    segmentPlanner: DefaultSegmentPlanner(maxSegments: 4),
    // segmentPlanner: NoSegmentationPlanner(),  // always 1 connection

    // default speed cap in bytes/sec (default: null = max speed)
    speedLimit: null,

    // verify saved data before resuming (default: true)
    verifyOnResume: true,

    // how often progress events are emitted (default: 100 ms)
    progressInterval: Duration(milliseconds: 250),

    // don't save progress to disk (e.g. for tests)
    // repository: InMemoryDownloadRepository(),
  ),
);
```

---

### How parallel downloads work

When the server supports it, big files are downloaded like IDM does:

```
File: 100 MB → 4 parallel connections

Connection 1 ──▶ bytes 0–25 MB    ──┐
Connection 2 ──▶ bytes 25–50 MB   ──┤── all write into ONE file,
Connection 3 ──▶ bytes 50–75 MB   ──┤   each at its own position
Connection 4 ──▶ bytes 75–100 MB  ──┘   (no merging needed)
```

You don't have to do anything — it's automatic, and it silently falls back to a normal single connection when:
- the server doesn't support range requests, or
- the file is small (< 4 MB by default)

If a server complains about too many connections (HTTP 429), the downloader automatically reduces them (8 → 4 → 2 → 1) and keeps going.

---

### Interceptors

Want logging, notifications, analytics, or to modify requests? Extend `DownloadInterceptor` and override only what you need:

```dart
class MyInterceptor extends DownloadInterceptor {
  @override
  Future<DownloadRequest> onCreate(DownloadRequest request) async {
    // runs BEFORE the download is built — you can modify the request!
    return request.copyWith(
      headers: {...request.headers, 'Authorization': 'Bearer ...'},
    );
  }

  @override
  Future<void> onComplete(DownloadTask task) async {
    print('Saved to ${task.filePath}');  // show a notification, etc.
  }

  @override
  Future<void> onError(DownloadTask task, Object error, StackTrace st) async {
    // report to Crashlytics / Sentry
  }

  // also available: onStart, onResume, onPause, onCancel, onChunk
}
```

Register it once: `DownloadConfig(interceptors: [MyInterceptor()])`. A throwing interceptor never breaks a download.

---

## Uploads

### Upload a file

Uploads work like downloads: create a task, listen to progress, pause / resume / cancel.

```dart
final uploads = UploadManager();

final task = await uploads.createUpload(
  url: 'https://api.example.com/files',
  filePath: photo.path,
  headers: {'Authorization': 'Bearer $token'},
);

task.progressStream.listen((p) {
  print('${p.percent}%  ${p.readableSent} / ${p.readableTotal}  ${p.readableSpeed}');
  if (p.status == UploadStatus.completed) print(p.response!.body); // server's answer
});

await task.start(); // starts the upload and completes when it stops
```

In an app, start the task from your upload action. Call `pause()`, `resume()`,
or `cancel()` from the matching UI buttons while it is running. Set
`task.speedLimit = 500 * 1024` to cap it at 500 KB/s; you can change this while
the upload is running.

#### Choose an upload protocol

| Protocol | Use it when the server… | Pause keeps progress? |
|---|---|---|
| `MultipartUploadProtocol()` *(default)* | accepts a normal form upload (`multipart/form-data`) — most REST APIs | ❌ restarts from 0 |
| `RawUploadProtocol()` | takes the file as the request body — pre-signed URLs (S3, GCS, signed upload URLs) | ❌ restarts from 0 |
| `TusUploadProtocol()` | speaks the open [tus](https://tus.io) resumable-upload protocol | ✅ continues from the exact byte |

```dart
// Resumable upload (large videos, flaky networks):
final task = await uploads.createUpload(
  url: 'https://tus.example.com/files',
  filePath: video.path,
  id: 'video-1',
  contentType: 'video/mp4',
  protocol: TusUploadProtocol(
    chunkSize: 5 * 1024 * 1024,
    metadata: {'parentId': '123'}, // optional application metadata
  ),
);
```

`task.canResume` tells your UI which kind it is, so you can show "Paused — will restart" for the first two.

#### tus and custom creation data

`TusUploadProtocol` implements the tus 1.0.0 creation and core upload flow:

| Request | Purpose |
|---|---|
| `POST <endpoint>` | Create an upload; sends `Upload-Length` and optional `Upload-Metadata`, then saves the returned `Location`. |
| `HEAD <upload URL>` | Read the server's `Upload-Offset` before continuing. |
| `PATCH <upload URL>` | Send the next bytes at that offset. |
| `DELETE <upload URL>` | Best-effort cleanup when canceling; server support depends on tus termination support. |

The tus server may expose `OPTIONS` for capability discovery. The client uses the standard creation, offset, and patch requests directly. Once the offset reaches the upload length, tus considers the upload complete; an app-specific `/complete` request is only needed if your backend defines extra processing beyond tus.

Use `metadata` for extra values your backend expects during creation. Values are encoded in the standard `Upload-Metadata` header, alongside the automatically added `filename` and `filetype` entries. For a service that specifically requires query parameters or extra headers on the initial `POST`, configure them separately:

```dart
protocol: TusUploadProtocol(
  metadata: {'parentId': '123'},
  creationQueryParameters: {'parentId': '123'}, // service-specific
  creationHeaders: {'X-Upload-Category': 'media'}, // POST only
),
```

Query parameters and custom headers are service-specific conventions, not tus metadata. Shared headers such as authorization belong on `UploadRequest.headers` so they are sent with `POST`, `HEAD`, `PATCH`, and `DELETE`.

#### Backend requirements

| You want | Backend must |
|---|---|
| Progress, speed limit, cancel, retries | **nothing special** — any endpoint that accepts the upload. Progress is measured on the phone. |
| Pause / resume **from the same byte**, also after the app was closed | **support a resumable protocol.** Easiest: [tus](https://tus.io) (use tusd, or a service that has it built in — Supabase Storage, Cloudflare Stream, Vimeo, …). Without it the only option is "restart from zero". |

A custom API can do the same job if it offers three things: *create an upload session*, *tell how many bytes it already has* (e.g. `HEAD`/`GET`), and *accept bytes at an offset* (e.g. `PATCH` with `Upload-Offset`). If you build that, write a small `UploadProtocol` subclass for it.

Also remember: the server must **not** limit request size below your files (HTTP 413) and must allow the `Authorization` header you send. Client errors like 400 / 403 / 413 fail immediately (retrying can't fix them); timeouts, 429 and 5xx are retried.

#### Restore uploads after app restart

```dart
final tasks = await uploads.restorePersistedUploads(
  rebuild: (record) => UploadRequest(
    url: record.url,
    filePath: record.filePath,
    id: record.id,
    headers: {'Authorization': 'Bearer $freshToken'}, // tokens are never stored
    protocol: TusUploadProtocol(
      metadata: {'parentId': '123'},
    ),
  ),
);
// tasks are paused with their progress; call task.start() to continue.
```

Restoring a task does not start a network request. Start it only when the user
chooses to resume. In the example app, opening the **Tus upload** screen
automatically restores saved uploads and leaves them paused.

If the local file was changed in the meantime, the old partial upload is discarded and the file is uploaded again from the start.

> **Note:** `sentBytes` counts bytes handed to the network, which can be a little ahead of the server (OS buffers). With tus it is corrected to the server-confirmed value after every chunk.

---

## More

### Error handling

All errors are typed and arrive in `progress.error` when `status == failed`:

```dart
if (progress.status == DownloadStatus.failed) {
  final message = switch (progress.error) {
    NoConnectionException() => 'No internet connection',
    ServerException(statusCode: 403) => 'Access denied by the server',
    ServerException(statusCode: 429) => 'Too many requests — try later',
    ServerException(statusCode: final code) => 'Server error ($code)',
    _ => 'Download failed',
  };
}
```

Call `task.start()` to retry a failed download — it continues from the saved bytes.

---

### Replace components

Every piece is an interface you can replace via `DownloadConfig` — no core code changes needed:

| Interface | Default | Replace it to… |
|---|---|---|
| `DownloadClient` | `package:http` | use Dio, a proxy, mock in tests |
| `DownloadRepository` | Hive CE | store state in SQLite, memory, … |
| `ConnectivityChecker` | DNS lookup | use `connectivity_plus` |
| `RetryPolicy` | exponential backoff | custom retry rules |
| `SegmentPlanner` | ≤ 8 parts of ≥ 2 MB | custom splitting logic |
| `DownloadFileWriter` | `RandomAccessFile` | encrypted storage, … |

---

### Troubleshooting

**The download fails with 403** — some sites (e.g. behind Cloudflare's "Just a moment…" page) block all download managers and require a real browser. Not fixable from any downloader. For sites you're logged into, pass your browser's cookies via `headers: {'Cookie': '...'}`.

**The download fails with 429** — the server limits connections/requests per IP. The downloader adapts automatically; if it still fails, lower `maxSegments` or wait a bit.

**Good links for testing:**
```
https://proof.ovh.net/files/100Mb.dat
https://ash-speed.hetzner.com/100MB.bin
http://ipv4.download.thinkbroadband.com/50MB.zip
```

---

### Example app

The [example app](example/) includes download and upload screens with progress, pause/resume, and speed controls.

### License

[MIT](LICENSE)
