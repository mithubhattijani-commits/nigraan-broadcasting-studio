// v1.0.1 tests — friendlyCloudError (contract §5).
//
// Pure function, synthetic exceptions only — no network. One test
// per row of the §5 mapping table.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:nigraan_broadcasting_studio/services/cloud_error.dart';

void main() {
  group('friendlyCloudError', () {
    test('SocketException maps to the server-not-connected message',
        () {
      expect(
        friendlyCloudError(
          const SocketException('Failed host lookup'),
        ),
        'Server not connected — check the server URL and token '
        'in Settings.',
      );
    });

    test('ClientException maps to the server-not-connected message',
        () {
      expect(
        friendlyCloudError(
          http.ClientException('Connection closed'),
        ),
        'Server not connected — check the server URL and token '
        'in Settings.',
      );
    });

    test('Failed host lookup message maps to server-not-connected',
        () {
      expect(
        friendlyCloudError(
          Exception('Failed host lookup: stream.nigraantv.xyz'),
        ),
        'Server not connected — check the server URL and token '
        'in Settings.',
      );
    });

    test('Connection refused maps to server-not-connected', () {
      expect(
        friendlyCloudError(Exception('Connection refused')),
        'Server not connected — check the server URL and token '
        'in Settings.',
      );
    });

    test('Network is unreachable maps to server-not-connected', () {
      expect(
        friendlyCloudError(Exception('Network is unreachable')),
        'Server not connected — check the server URL and token '
        'in Settings.',
      );
    });

    test('TimeoutException maps to the did-not-respond message', () {
      expect(
        friendlyCloudError(
          TimeoutException('request', const Duration(seconds: 30)),
        ),
        'Server did not respond — check the server is running '
        'and try again.',
      );
    });

    test('401 Unauthorized maps to the wrong-token message', () {
      expect(
        friendlyCloudError(Exception('Unauthorized')),
        'Wrong API token — check the token in Settings.',
      );
    });

    test('v1.0.2: a 401 maps on the STATUS CODE, not the message '
        'text — even when the server says something else', () {
      expect(
        friendlyCloudError(
          CloudHttpException(401, 'Invalid token'),
        ),
        'Wrong API token — check the token in Settings.',
      );
    });

    test('v1.0.2: a 403 maps to the honest read-only message, '
        'whatever the server text says', () {
      expect(
        friendlyCloudError(
          CloudHttpException(403, 'Forbidden'),
        ),
        'This token is read-only — it can view the stream but '
        'cannot start, stop or change anything. Use an operator '
        'token in Settings.',
      );
    });

    test('v1.0.2: a FormatException never surfaces raw', () {
      expect(
        friendlyCloudError(
          const FormatException('Unexpected character'),
        ),
        'Something went wrong: Unexpected character',
      );
    });

    test('409 already-running message passes through unchanged', () {
      expect(
        friendlyCloudError(
          Exception('Broadcast is already running'),
        ),
        'Broadcast is already running',
      );
    });

    test('409 Stop-broadcast message passes through unchanged', () {
      expect(
        friendlyCloudError(
          Exception('Stop broadcast before changing the playlist'),
        ),
        'Stop broadcast before changing the playlist',
      );
    });

    test('unconfigured server keeps the not-configured message', () {
      expect(
        friendlyCloudError(
          Exception('Cloud server URL is not configured.'),
        ),
        'Cloud server not configured — set the server URL and '
        'token in Settings.',
      );
    });

    test('anything else prefixes the server message', () {
      expect(
        friendlyCloudError(Exception('Some server thing')),
        'Something went wrong: Some server thing',
      );
    });

    test('an empty message falls back to the generic message', () {
      expect(
        friendlyCloudError(Exception('')),
        'Something went wrong — try again.',
      );
    });

    test('never shows a raw Exception prefix, URI or stack trace',
        () {
      final message = friendlyCloudError(
        Exception('Failed host lookup: stream.nigraantv.xyz'),
      );
      expect(message, isNot(contains('Exception:')));
      expect(message, isNot(contains('stream.nigraantv.xyz')));
    });
  });
}
