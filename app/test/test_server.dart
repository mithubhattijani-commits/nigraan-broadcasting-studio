// Shared in-test HTTP server for the cloud-service unit tests.
//
// The services under test call package:http directly (no injectable
// client), so tests run against a real local HttpServer and assert on
// the requests it received. This file is a helper, not a test file
// (it does not end in _test.dart, so flutter test does not run it).
import 'dart:convert';
import 'dart:io';

class RecordedRequest {
  RecordedRequest({
    required this.method,
    required this.path,
    required this.headers,
    required this.body,
  });

  final String method;
  final String path;
  final Map<String, String> headers;
  final String body;
}

class _Route {
  _Route({required this.status, this.json, this.raw, this.bytes, this.headers});

  final int status;
  final Map<String, dynamic>? json;
  final String? raw;

  /// Raw response bytes (e.g. a preview JPEG) — takes precedence
  /// over [json]/[raw].
  final List<int>? bytes;

  /// Extra response headers (e.g. X-Preview-At / X-Preview-State).
  final Map<String, String>? headers;
}

class TestServer {
  TestServer._(this._server);

  final HttpServer _server;
  final List<RecordedRequest> requests = [];
  final Map<String, _Route> _routes = {};

  int get port => _server.port;

  String get baseUrl => 'http://localhost:$port';

  /// Binds 127.0.0.1 on a fixed port. Use this when the code under test
  /// reads its base URL from a compile-time dart-define (ApiClient reads
  /// AppConfig.apiBaseUrl), so the URL must be known before the test
  /// process starts.
  static Future<TestServer> bindFixed(int port) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    return _serve(server);
  }

  /// Binds 127.0.0.1 on an ephemeral port. Use this when the code under
  /// test takes its base URL as a constructor argument (GraphicsService),
  /// so the port can be learned at runtime.
  static Future<TestServer> bindEphemeral() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return _serve(server);
  }

  static TestServer _serve(HttpServer server) {
    final testServer = TestServer._(server);
    server.listen((HttpRequest request) async {
      final body = await utf8.decoder.bind(request).join();
      final headers = <String, String>{};
      request.headers.forEach((name, values) {
        headers[name] = values.join(', ');
      });
      testServer.requests.add(RecordedRequest(
        method: request.method,
        path: request.uri.path,
        headers: headers,
        body: body,
      ));
      final route =
          testServer._routes['${request.method} ${request.uri.path}'];
      if (route == null) {
        request.response
          ..statusCode = HttpStatus.notFound
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'success': false, 'error': 'not found'}));
        await request.response.close();
        return;
      }
      request.response
        ..statusCode = route.status
        ..headers.contentType = ContentType.json;
      route.headers?.forEach((name, value) {
        request.response.headers.set(name, value);
      });
      if (route.bytes != null) {
        request.response.add(route.bytes!);
      } else {
        request.response.write(route.raw ?? jsonEncode(route.json ?? {}));
      }
      await request.response.close();
    });
    return testServer;
  }

  /// Stubs one method+path. Later calls replace earlier ones.
  void route(String method, String path,
      {int status = 200,
      Map<String, dynamic>? json,
      String? raw,
      List<int>? bytes,
      Map<String, String>? headers}) {
    _routes['$method $path'] = _Route(
      status: status,
      json: json,
      raw: raw,
      bytes: bytes,
      headers: headers,
    );
  }

  void clearRoutes() => _routes.clear();

  void clearRequests() => requests.clear();

  Future<void> close() => _server.close(force: true);
}
