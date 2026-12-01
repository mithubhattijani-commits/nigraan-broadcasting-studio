// v1.0.2 upload tests (contract §14: upload timeout is
// per-upload — 10 min — with progress).
//
// This file deliberately does NOT call
// TestWidgetsFlutterBinding.ensureInitialized(): that binding
// installs flutter_test's HTTP override, under which every real
// HTTP request answers 400 — so no real upload can run in a file
// that initializes it (see breaking_cloud_test.dart's header
// note). These are plain `test()`s against an ephemeral
// TestServer, like cloud_services_test.dart.
//
// HOW TO RUN:
//   flutter test test/v102_upload_test.dart \
//     --dart-define=API_BASE_URL=http://localhost:18099
// The reporter-photo test needs the define (ReporterService gates
// on AppConfig.isConfigured); the MultipartUpload tests run either
// way.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:nigraan_broadcasting_studio/config/app_config.dart';
import 'package:nigraan_broadcasting_studio/services/multipart_upload.dart';
import 'package:nigraan_broadcasting_studio/services/reporter_service.dart';

import 'test_server.dart';

void main() {
  late TestServer server;
  late Directory tmp;

  setUpAll(() async {
    server = await TestServer.bindEphemeral();
    server.route('POST', '/api/media/upload', json: {
      'success': true,
      'media': {'id': 'media-1'},
    });
    server.route('POST', '/api/graphics/reporter/photo', json: {
      'success': true,
      'photo': {
        'fileName': 'reporter.jpg',
        'width': 100,
        'height': 100,
        'size': 123,
        'hasAlpha': false,
        'uploadedAt': '2026-12-01T00:00:00.000Z',
      },
    });
  });

  tearDownAll(() async {
    await server.close();
  });

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('v102_upload_');
  });

  tearDown(() async {
    await tmp.delete(recursive: true);
  });

  Future<File> makeFile(String name, int bytes) async {
    final file = File('${tmp.path}/$name');
    await file.writeAsBytes(List.filled(bytes, 0x41));
    return file;
  }

  test('MultipartUpload reports byte progress and completes',
      () async {
    final file = await makeFile('news.mp4', 200 * 1024);
    final seen = <(int, int)>[];
    final upload = MultipartUpload();
    final response = await upload.send(
      uri: Uri.parse('${server.baseUrl}/api/media/upload'),
      headers: const {},
      fileField: 'video',
      file: file,
      onProgress: (sent, total) => seen.add((sent, total)),
    );
    expect(response.statusCode, 200);
    expect(seen, isNotEmpty);
    expect(seen.last, (200 * 1024, 200 * 1024));
    // Progress never exceeds the total.
    for (final (sent, total) in seen) {
      expect(sent, lessThanOrEqualTo(total));
    }
  });

  test('a cancelled upload never completes the send', () async {
    final file = await makeFile('news.mp4', 1024);
    final upload = MultipartUpload();
    upload.cancel();
    await expectLater(
      upload.send(
        uri: Uri.parse('${server.baseUrl}/api/media/upload'),
        headers: const {},
        fileField: 'video',
        file: file,
      ),
      throwsA(anything),
    );
  });

  test(
    'reporter photo upload reports progress (10 min timeout, '
    'not the 30 s cap)',
    () async {
      final file = await makeFile('photo.jpg', 50 * 1024);
      final service = ReporterService(
        baseUrl: server.baseUrl,
        getAuthHeaders: () async =>
            {'Authorization': 'Bearer test-token'},
      );
      final seen = <(int, int)>[];
      final meta = await service.uploadPhoto(
        file,
        name: 'Jaani',
        onProgress: (sent, total) => seen.add((sent, total)),
      );
      expect(meta.fileName, 'reporter.jpg');
      expect(seen, isNotEmpty);
      expect(seen.last.$1, 50 * 1024);
    },
    skip: !AppConfig.isConfigured
        ? 'Requires --dart-define=API_BASE_URL=http://localhost:18099'
        : null,
  );
}
