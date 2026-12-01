/// Friendly cloud errors (v1.0.1, contract §5).
///
/// When the server is not reachable the app shows one of these
/// plain-language messages instead of a raw exception. Pure function,
/// unit-tested with synthetic exceptions (no network).
library;

import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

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

  // Wrong token.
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
/// prefix that Dart adds to `Exception('…').toString()`.
String _messageOf(Object error) {
  final raw = error.toString();
  const prefix = 'Exception: ';
  return raw.startsWith(prefix) ? raw.substring(prefix.length) : raw;
}
