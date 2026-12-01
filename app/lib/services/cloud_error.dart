/// Friendly cloud errors (v1.0.1, contract §5; v1.0.2 contract §8/§14).
///
/// When the server is not reachable the app shows one of these
/// plain-language messages instead of a raw exception. Pure function,
/// unit-tested with synthetic exceptions (no network).
library;

import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

/// An HTTP failure from the cloud server, carrying the status code
/// with the message (v1.0.2). Auth mapping MUST match on
/// [statusCode], never on the message string (audit 1.34): a 401 is
/// a wrong token and a 403 is a read-only token, whatever words the
/// server used.
class CloudHttpException implements Exception {
  CloudHttpException(this.statusCode, this.message);

  final int statusCode;
  final String message;

  @override
  String toString() => 'Exception: $message';
}

/// Maps any cloud-call failure to the message the UI shows verbatim.
String friendlyCloudError(Object error) {
  final text = _messageOf(error);

  // Not configured (AppConfig / ApiClient throw this exact text).
  if (text.contains('Cloud server URL is not configured')) {
    return 'Cloud server not configured — set the server URL and '
        'token in Settings.';
  }

  // Unreachable server.
  if (error is SocketException ||
      error is http.ClientException ||
      text.contains('Failed host lookup') ||
      text.contains('Connection refused') ||
      text.contains('Network is unreachable')) {
    return 'Server not connected — check the server URL and token '
        'in Settings.';
  }

  // No response in time.
  if (error is TimeoutException || text.contains('Timeout')) {
    return 'Server did not respond — check the server is running '
        'and try again.';
  }

  // Auth failures map on the STATUS CODE (v1.0.2, audit 1.34),
  // never on the message text: a 401 is a wrong token, a 403 is a
  // read-only token that cannot do this action.
  if (error is CloudHttpException) {
    if (error.statusCode == 401) {
      return 'Wrong API token — check the token in Settings.';
    }
    if (error.statusCode == 403) {
      return 'This token is read-only — it can view the stream but '
          'cannot start, stop or change anything. Use an operator '
          'token in Settings.';
    }
  }

  // Wrong token (legacy string path, kept for pre-v1.0.2 servers
  // whose errors arrive without a status code).
  if (text.contains('Unauthorized')) {
    return 'Wrong API token — check the token in Settings.';
  }

  // 409s already carry a real reason (e.g. "Broadcast is already
  // running") — pass the server message through unchanged.
  if (text.contains('already running') ||
      text.contains('Stop broadcast before')) {
    return text;
  }

  // Anything else: the server's message when one exists, never a raw
  // `Exception: …` prefix, URI or stack trace.
  if (text.isNotEmpty) return 'Something went wrong: $text';
  return 'Something went wrong — try again.';
}

/// The human-readable part of an error: strips the `Exception: `
/// / `FormatException: ` prefix that Dart adds to
/// `Exception('…').toString()` / `FormatException('…').toString()`,
/// so a JSON-decode failure never surfaces raw to the user
/// (audit 1.34).
String _messageOf(Object error) {
  final raw = error.toString();
  for (final prefix in ['Exception: ', 'FormatException: ']) {
    if (raw.startsWith(prefix)) return raw.substring(prefix.length);
  }
  return raw;
}
