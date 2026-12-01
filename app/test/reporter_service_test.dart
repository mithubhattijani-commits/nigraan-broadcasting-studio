// v1.0.1 tests — ReporterService (contract §10,
// reporter_service_test.dart).
//
// Runs against the ephemeral in-test server (ReporterService takes
// its base URL as a constructor argument — no dart-define needed).
// The upload test uses an ASCII file body so the test server's
// UTF-8 body read stays valid.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nigraan_broadcasting_studio/config/app_config.dart';
import 'package:nigraan_broadcasting_studio/models/reporter_settings.dart';
import 'package:nigraan_broadcasting_studio/news/element_override.dart';
import 'package:nigraan_broadcasting_studio/services/reporter_service.dart';

import 'test_server.dart';

Future<Map<String, String>> _authHeaders() async =>
    {'Authorization': 'Bearer test-token-123'};

const Map<String, dynamic> _photoJson = {
  'fileName': 'reporter_photo.png',
  'width': 1024,
  'height': 1106,
  'size': 812340,
  'hasAlpha': true,
  'uploadedAt': '2026-12-01T08:30:00.000Z',
};

void main() {
  late TestServer server;
  late ReporterService service;
  late Directory tmp;

  setUpAll(() async {
    server = await TestServer.bindEphemeral();
    service = ReporterService(
      baseUrl: server.baseUrl,
      getAuthHeaders: _authHeaders,
    );
    tmp = await Directory.systemTemp.createTemp('reporter_test_');
  });

  tearDownAll(() async {
    await server.close();
    await tmp.delete(recursive: true);
  });

  setUp(() {
    server.clearRoutes();
    server.clearRequests();
    server.route('GET', '/api/graphics', json: {
      'success': true,
      'graphics': {
        'ticker': 'Test ticker',
        'breaking': '',
        'reporter': 'Rai Ghulam Jillani Bhatti',
        'location': 'Lahore',
        'logoConfigured': true,
        'reporterSettings': {
          'name': 'Rai Ghulam Jillani Bhatti',
          'location': 'Lahore',
          'photo': _photoJson,
          'bgRemoved': true,
          'bgMode': 'remove',
          'replaceColor': null,
          'keyColor': null,
          'keyTolerance': 0.30,
          'position': {'x': 0.014, 'y': 0.125},
          'scale': 1.0,
          'hidden': false,
          'fontId': 'jameel_kasheeda',
          'showName': true,
        },
        'photoConfigured': true,
      },
    });
    server.route('PUT', '/api/graphics', json: {
      'success': true,
      'message': 'Graphics settings saved.',
    });
    server.route('POST', '/api/graphics/reporter/photo',
        status: 201,
        json: {
          'success': true,
          'message': 'Reporter photo uploaded successfully',
          'photo': _photoJson,
        });
    server.route('DELETE', '/api/graphics/reporter/photo', json: {
      'success': true,
      'message': 'Reporter photo removed.',
    });
  });

  Future<File> makePhotoFile() async {
    final file = File('${tmp.path}/photo.png');
    // ASCII body: the test server reads request bodies as UTF-8.
    await file.writeAsString('fake png bytes for upload test');
    return file;
  }

  // uploadPhoto guards on AppConfig.isConfigured (same as
  // CloudMediaService.uploadVideo), so this group needs the
  // dart-define; without it every call throws 'not configured'
  // before reaching the server.
  group(
    'uploadPhoto',
    () {
    test('sends multipart field photo with Bearer auth + name',
        () async {
      final file = await makePhotoFile();
      final meta = await service.uploadPhoto(file, name: 'Rai');
      expect(meta.fileName, 'reporter_photo.png');
      expect(meta.width, 1024);
      expect(meta.hasAlpha, isTrue);

      expect(server.requests, hasLength(1));
      final request = server.requests.single;
      expect(request.method, 'POST');
      expect(request.path, '/api/graphics/reporter/photo');
      expect(request.headers['authorization'], 'Bearer test-token-123');
      expect(request.headers['content-type'],
          contains('multipart/form-data'));
      // Multipart field name is `photo`, NOT `video`.
      expect(request.body, contains('name="photo"'));
      expect(request.body, isNot(contains('name="video"')));
      expect(request.body, contains('name="name"'));
      expect(request.body, contains('Rai'));
    });

    test('throws the server message on non-2xx', () async {
      server.route('POST', '/api/graphics/reporter/photo',
          status: 400,
          json: {'success': false, 'message': 'Unsupported photo extension'});
      final file = await makePhotoFile();
      await expectLater(
        service.uploadPhoto(file),
        throwsA(isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('Unsupported photo extension'),
        )),
      );
    });

    test('throws when the response has no photo.fileName', () async {
      server.route('POST', '/api/graphics/reporter/photo',
          status: 201, json: {'success': true});
      final file = await makePhotoFile();
      await expectLater(
        service.uploadPhoto(file),
        throwsA(isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('no photo file name'),
        )),
      );
    });
    },
    skip: !AppConfig.isConfigured
        ? 'Requires --dart-define=API_BASE_URL=http://localhost:18099'
        : null,
  );

  group('save/loadReporterSettings', () {
    test('saveReporterSettings PUTs the reporter object field-for-field',
        () async {
      const settings = ReporterSettings(
        name: 'Rai Ghulam Jillani Bhatti',
        location: 'Lahore',
        bgMode: 'remove',
        bgRemoved: true,
        keyTolerance: 0.30,
        scale: 1.5,
        fontId: 'gulzar',
      );
      await service.saveReporterSettings(settings);
      expect(server.requests, hasLength(1));
      final request = server.requests.single;
      expect(request.method, 'PUT');
      expect(request.path, '/api/graphics');
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final reporter = body['reporter'] as Map<String, dynamic>;
      expect(reporter['name'], 'Rai Ghulam Jillani Bhatti');
      expect(reporter['location'], 'Lahore');
      expect(reporter['bgMode'], 'remove');
      expect(reporter['bgRemoved'], isTrue);
      expect(reporter['keyTolerance'], 0.30);
      expect(reporter['position'], {'x': 0.014, 'y': 0.125});
      expect(reporter['scale'], 1.5);
      expect(reporter['hidden'], isFalse);
      expect(reporter['fontId'], 'gulzar');
      expect(reporter['showName'], isTrue);
    });

    test('loadReporterSettings parses reporterSettings + photo flag',
        () async {
      final loaded = await service.loadReporterSettings();
      expect(loaded.settings.name, 'Rai Ghulam Jillani Bhatti');
      expect(loaded.settings.location, 'Lahore');
      expect(loaded.settings.bgMode, 'remove');
      expect(loaded.settings.bgRemoved, isTrue);
      expect(loaded.settings.photo?.fileName, 'reporter_photo.png');
      expect(loaded.photoConfigured, isTrue);
    });

    test('loadReporterSettings merges defaults when reporter is missing',
        () async {
      server.route('GET', '/api/graphics', json: {
        'success': true,
        'graphics': {
          'ticker': 'x',
          'breaking': '',
          'reporter': '',
          'location': '',
          'logoConfigured': false,
          'photoConfigured': false,
        },
      });
      final loaded = await service.loadReporterSettings();
      expect(loaded.settings, isNotNull);
      expect(loaded.settings.name, '');
      expect(loaded.settings.bgMode, 'none');
      expect(loaded.settings.scale, 1.0);
      expect(loaded.settings.positionX, 0.014);
      expect(loaded.settings.positionY, 0.125);
      expect(loaded.settings.photo, isNull);
      expect(loaded.photoConfigured, isFalse);
    });
  });

  test('deleteReporterPhoto calls DELETE and tolerates no-photo 200',
      () async {
    await service.deleteReporterPhoto();
    expect(server.requests, hasLength(1));
    final request = server.requests.single;
    expect(request.method, 'DELETE');
    expect(request.path, '/api/graphics/reporter/photo');
  });

  group('position conversion (contract §2.4)', () {
    test('Jaani dx/dy offsets -> absolute position.x/y', () {
      final pos = ReporterSettings.fromJaaniOffset(
        const ElementOverride(dx: 0.1, dy: -0.05),
      );
      expect(pos.x, closeTo(0.114, 0.0001));
      expect(pos.y, closeTo(0.075, 0.0001));
    });

    test('offsets clamp to 0.0-1.0', () {
      final pos = ReporterSettings.fromJaaniOffset(
        const ElementOverride(dx: 5.0, dy: -5.0),
      );
      expect(pos.x, 1.0);
      expect(pos.y, 0.0);
    });

    test('applyOverride maps scale + hidden onto settings', () {
      final settings = ReporterService.applyOverride(
        ReporterSettings.defaults,
        const ElementOverride(dx: 0.02, dy: 0.01, scale: 1.5, hidden: true),
      );
      expect(settings.scale, 1.5);
      expect(settings.hidden, isTrue);
      expect(settings.positionX, closeTo(0.034, 0.0001));
    });
  });

  group('ReporterSettings.fromJson', () {
    test('tolerates a missing reporter key (defaults)', () {
      final settings = ReporterSettings.fromJson(null);
      expect(settings.name, '');
      expect(settings.bgMode, 'none');
      expect(settings.keyTolerance, 0.30);
      expect(settings.fontId, 'jameel_kasheeda');
    });

    test('an unknown bgMode is rejected, never silently stored', () {
      expect(
        () => ReporterSettings.fromJson({'bgMode': 'sparkle'}),
        throwsA(isA<FormatException>()),
      );
    });
  });
}
