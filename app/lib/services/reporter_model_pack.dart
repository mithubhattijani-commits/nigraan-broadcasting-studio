/// Minimal single-pack downloader for the BiRefNet model (v1.0.1).
///
/// A NEW minimal service implementing the Jaani pack discipline for
/// `birefnet_fp16` ONLY (contract §8.1) — NOT a port of the whole
/// `ModelPackService` (multi-pack registry, Engine Vault rules and
/// Jaani-only packs stay in Jaani). The URL + expected size/SHA-256
/// live in `lib/config/model_packs.dart`.
///
/// Discipline (Jaani `ModelPackService`, v1.33.0 reporter fix):
///  * storage is the app SUPPORT directory (re-downloadable cache,
///    not documents): `<support>/model_packs/birefnet_fp16/
///    model_fp16.onnx`;
///  * download-then-rename via `<name>.part`;
///  * a file counts as sane only when it is EXACTLY the expected
///    size AND matches the pinned SHA-256 (a right-size-but-corrupt
///    copy aborts the app inside `OrtSession.fromFile`);
///  * a download that stalls with no chunk for 60 s is abandoned
///    and its `.part` deleted;
///  * failures carry a typed reason — a hosting problem is never
///    reported as the user's internet.
library;

import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../config/model_packs.dart';

/// WHY a pack download failed (Jaani `PackFailure`, same meanings).
enum PackFailure {
  /// Pack id is not in the registry.
  unknownPack,

  /// A pack file has no download URL yet (not hosted).
  notHosted,

  /// The server answered with a non-200 HTTP status.
  httpError,

  /// The download finished but the file is incomplete or fails the
  /// size/hash sanity check (truncated body, wrong file served, …).
  incomplete,

  /// The request itself failed (offline, DNS, timeout, TLS).
  network,

  /// A local file operation failed (disk full, rename, …).
  storage,
}

class ReporterModelPack {
  ReporterModelPack._({this.packsRootOverride, this.httpClientOverride});

  /// Shared instance (the production entry point).
  static final ReporterModelPack instance = ReporterModelPack._();

  /// Test hook: when set, the pack root is this directory instead of
  /// the app support directory (avoids platform channels in tests).
  final Directory? packsRootOverride;

  /// Test hook: when set, downloads go through this client instead
  /// of creating (and closing) its own.
  final http.Client? httpClientOverride;

  /// Test-only constructor with the hooks set.
  factory ReporterModelPack.forTests({
    Directory? packsRootOverride,
    http.Client? httpClientOverride,
  }) =>
      ReporterModelPack._(
        packsRootOverride: packsRootOverride,
        httpClientOverride: httpClientOverride,
      );

  /// No-chunk stall budget for one download stream (Jaani
  /// `downloadStallTimeout`, v1.33.0): a gap longer than this is a
  /// failed download ([PackFailure.network], `.part` deleted)
  /// instead of a hang. Static so tests can shrink it.
  static Duration downloadStallTimeout = const Duration(seconds: 60);

  /// The typed reason the most recent [ensurePack] call failed, or
  /// null when it succeeded. Callers read this right after a false
  /// return and show [describeFailure].
  PackFailure? lastFailure;

  /// The honest user-facing line for a [PackFailure] — each reason
  /// names its TRUE cause; only [PackFailure.network] mentions the
  /// internet, because only that one is the user's connection.
  static String describeFailure(PackFailure? failure) {
    switch (failure) {
      case PackFailure.unknownPack:
        return 'This AI pack is not present in this app version.';
      case PackFailure.notHosted:
        return 'This AI pack is not hosted yet — this feature cannot '
            'be downloaded at this time.';
      case PackFailure.httpError:
        return 'The AI pack server returned an error — try again.';
      case PackFailure.incomplete:
        return 'The AI pack download was incomplete or the wrong file '
            'arrived — try again.';
      case PackFailure.network:
        return 'The AI pack could not download — check the internet '
            'and try again.';
      case PackFailure.storage:
        return 'There is a problem with the phone storage — check the '
            'space and try again.';
      case null:
        return 'The AI pack could not download — try again.';
    }
  }

  Future<Directory> _packsRoot() async {
    if (packsRootOverride != null) return packsRootOverride!;
    final support = await getApplicationSupportDirectory();
    final dir = Directory(p.join(support.path, 'model_packs'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  Future<Directory> _packDir() async {
    final root = await _packsRoot();
    final dir = Directory(p.join(root.path, ModelPacks.birefnetPackId));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  File _packFilePath(Directory dir) =>
      File(p.join(dir.path, ModelPacks.birefnetFileName));

  /// True when the model file is downloaded and sane (exact size +
  /// SHA-256). Pure disk check — never touches the network, never
  /// throws.
  Future<bool> isReady() async {
    try {
      final dir = await _packDir();
      return await _fileOk(_packFilePath(dir));
    } catch (_) {
      return false;
    }
  }

  /// One downloaded model file, or null when it is not on disk —
  /// or DAMAGED (wrong size / hash mismatch). Callers treat null
  /// as "re-download". Never throws.
  Future<File?> packFile() async {
    try {
      final dir = await _packDir();
      final file = _packFilePath(dir);
      return await _fileOk(file) ? file : null;
    } catch (_) {
      return null;
    }
  }

  Future<bool> _fileOk(File file) async {
    try {
      if (!await file.exists()) return false;
      final len = await file.length();
      if (len <= 0 || len != ModelPacks.reporterBirefnetBytes) return false;
      return await _hashMatches(file);
    } catch (_) {
      return false;
    }
  }

  /// True when [file] matches the pinned SHA-256 — via the stamped
  /// sidecar when present, otherwise by hashing the file once
  /// (streamed, never a 114 MB in-memory read) and stamping the
  /// sidecar on a match. A mismatch deletes any stale sidecar.
  Future<bool> _hashMatches(File file) async {
    try {
      if (await _shaMarkerOk(file)) return true;
      final digest = await sha256.bind(file.openRead()).first;
      if (digest.toString() == ModelPacks.reporterBirefnetSha256) {
        await _writeShaMarker(file);
        return true;
      }
      await _deleteQuiet(File('${file.path}.sha256'));
      return false;
    } catch (_) {
      return false;
    }
  }

  /// The `<name>.sha256` sidecar holds `<sha256>|<length>|<modifiedMs>`.
  /// The size + mtime bind the verdict to THIS file content.
  Future<bool> _shaMarkerOk(File file) async {
    try {
      final marker = File('${file.path}.sha256');
      if (!await marker.exists()) return false;
      final saved = (await marker.readAsString()).trim();
      final parts = saved.split('|');
      if (parts.length != 3 ||
          parts[0] != ModelPacks.reporterBirefnetSha256) {
        return false;
      }
      final stat = await file.stat();
      return parts[1] == stat.size.toString() &&
          parts[2] == stat.modified.millisecondsSinceEpoch.toString();
    } catch (_) {
      return false;
    }
  }

  Future<void> _writeShaMarker(File file) async {
    try {
      final stat = await file.stat();
      await File('${file.path}.sha256').writeAsString(
        '${ModelPacks.reporterBirefnetSha256}|${stat.size}|'
        '${stat.modified.millisecondsSinceEpoch}',
      );
    } catch (_) {
      // Best-effort: the next call just re-hashes the file.
    }
  }

  Future<void> _deleteQuiet(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  /// Downloads the pack when missing/damaged and returns true only
  /// when it is present and sane afterwards. On a false return,
  /// [lastFailure] carries the typed reason. Already-sane files
  /// are reused with no network use and [onProgress] is NOT called
  /// (there is no download to report — the caller must not paint a
  /// "Downloading 100%" label for a download that never happened).
  /// Fail-soft: any error returns false and leaves no partial file
  /// behind (downloads land in `<name>.part` first and are renamed
  /// only after the size + hash checks pass).
  Future<bool> ensurePack({
    void Function(double progress)? onProgress,
  }) async {
    lastFailure = null;
    try {
      final dir = await _packDir();
      final file = _packFilePath(dir);
      if (await _fileOk(file)) return true;

      final part = File('${file.path}.part');
      final client = httpClientOverride ?? http.Client();
      final ownsClient = httpClientOverride == null;
      try {
        final request = http.Request('GET', Uri.parse(
          ModelPacks.reporterBirefnetUrl,
        ));
        http.StreamedResponse response;
        try {
          response = await client.send(request).timeout(
            const Duration(minutes: 2),
          );
        } catch (_) {
          lastFailure = PackFailure.network;
          return false;
        }
        if (response.statusCode != 200) {
          lastFailure = PackFailure.httpError;
          return false;
        }
        final total = response.contentLength ?? 0;
        var received = 0;
        final sink = part.openWrite();
        var stalled = false;
        try {
          // No chunk for the stall budget = a failed download, not
          // a hang: Stream.timeout restarts on every chunk, so a
          // slow but progressing download never trips it.
          await for (final chunk in response.stream.timeout(
            downloadStallTimeout,
          )) {
            sink.add(chunk);
            received += chunk.length;
            if (total > 0 && onProgress != null) {
              onProgress(
                (received / total).clamp(0.0, 1.0),
              );
            }
          }
        } on TimeoutException {
          stalled = true;
        } finally {
          await sink.close();
        }
        if (stalled) {
          await _deleteQuiet(part);
          lastFailure = PackFailure.network;
          return false;
        }
        // Size check BEFORE the rename (a truncated body must never
        // become the pack file).
        if (await part.length() != ModelPacks.reporterBirefnetBytes) {
          await _deleteQuiet(part);
          lastFailure = PackFailure.incomplete;
          return false;
        }
        await part.rename(file.path);
        // Hash check AFTER the rename: a right-size-but-corrupt file
        // must not survive either.
        if (!await _hashMatches(file)) {
          await _deleteQuiet(file);
          lastFailure = PackFailure.incomplete;
          return false;
        }
        onProgress?.call(1.0);
        return true;
      } finally {
        if (ownsClient) client.close();
      }
    } catch (_) {
      lastFailure ??= PackFailure.storage;
      return false;
    }
  }
}
