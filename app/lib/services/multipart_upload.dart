/// Multipart upload with progress + cancel (v1.0.2, audit 1.4/1.48).
///
/// The old code applied the 30 s request timeout to the whole
/// multipart send, so a realistic news video could never finish
/// uploading on a phone connection. Uploads now get
/// [AppConfig.uploadTimeout] (10 min), report bytes sent, and can
/// be cancelled — the caller keeps the [MultipartUpload] and calls
/// [cancel] from its Cancel button.
///
/// Progress counts the FILE bytes read (the part the user waits
/// on); the small multipart framing overhead is not counted, so the
/// bar reaches 100% when the file itself is fully sent.
library;

import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../config/app_config.dart';

typedef UploadProgressCallback = void Function(int sentBytes, int totalBytes);

class MultipartUpload {
  MultipartUpload({http.Client? client})
      : _client = client ?? http.Client();

  final http.Client _client;
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  /// Cancels an in-flight send: closes the underlying client,
  /// which aborts the request. Safe to call before [send] too —
  /// the send then fails immediately instead of starting.
  void cancel() {
    _cancelled = true;
    _client.close();
  }

  /// Sends one file as multipart field [fileField] to [uri] and
  /// returns the completed [http.Response]. [onProgress] fires
  /// with (sent, total) file bytes as the file streams out.
  Future<http.Response> send({
    required Uri uri,
    required Map<String, String> headers,
    Map<String, String> fields = const {},
    required String fileField,
    required File file,
    UploadProgressCallback? onProgress,
  }) async {
    final total = await file.length();
    var sent = 0;
    final counting = file.openRead().transform(
      StreamTransformer<List<int>, List<int>>.fromHandlers(
        handleData: (chunk, sink) {
          sent += chunk.length;
          onProgress?.call(sent, total);
          sink.add(chunk);
        },
      ),
    );
    final request = http.MultipartRequest('POST', uri);
    request.headers.addAll(headers);
    request.fields.addAll(fields);
    request.files.add(http.MultipartFile(
      fileField,
      counting,
      total,
      filename: p.basename(file.path),
    ));
    final streamed = await _client
        .send(request)
        .timeout(AppConfig.uploadTimeout);
    return http.Response.fromStream(streamed);
  }
}
