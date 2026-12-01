/// Conductor client + multi-server state (v1.0.3, contract §5.1–§5.2).
///
/// Talks to the Cloudflare Worker conductor when one is configured
/// in Settings. All calls go through [ApiClient], so when a
/// conductor URL is set the requests are routed to it (it forwards
/// `/api/*` to the leader) and when it is not set they go directly
/// to the server URL — today's behaviour, unchanged.
///
/// The app never holds stream keys, never picks an encoder, never
/// streams. Failover itself happens in the conductor (Durable
/// Object); this service only READS conductor state and sends the
/// operator's manual-switch request.
///
/// Honesty rules (contract §5.2): a missing conductor is shown as
/// "not set up", a missing backup as "failover unavailable" — never
/// a fake backup, never a fake "protected" badge. A failed
/// conductor read keeps the last-known servers/state on screen and
/// says the data is stale; it never clears the screen to blanks.
///
/// The conductor's response shapes are parsed defensively: the
/// contract (§4.2–§4.3) names the fields but not the exact envelope,
/// so list-or-map servers, nested-or-flat cursor/quota and several
/// field aliases are all accepted. Anything unparseable is skipped,
/// never fatal.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../config/app_config.dart';
import 'api_client.dart';
import 'cloud_error.dart';
import 'cloud_settings.dart';

/// How the app is currently reaching the cloud (v1.0.3).
enum ConductorConnectionMode {
  /// No conductor configured — direct to the server URL.
  direct,

  /// Conductor configured and answering.
  conductor,

  /// Conductor configured but unreachable — talking directly to
  /// the last-known leader. Shown honestly, never silently.
  fallback,
}

/// One registered server, from `GET /api/conductor/servers`.
class ConductorServer {
  ConductorServer({
    required this.id,
    required this.name,
    required this.role,
    required this.status,
    this.baseUrl,
    this.lastHeartbeat,
    this.engineVersion,
    this.usedBytes,
    this.quotaBytes,
    this.diskFreeBytes,
    this.r2Bytes,
    this.ingestRateGBperDay,
    this.destinations = const {},
  });

  factory ConductorServer.fromJson(Map<String, dynamic> json) {
    final destinations = json['destinations'];
    return ConductorServer(
      id: json['serverId']?.toString() ??
          json['id']?.toString() ??
          'unknown',
      name: json['name']?.toString() ?? 'Server',
      role: json['role']?.toString() ?? 'primary',
      status: json['status']?.toString() ??
          json['state']?.toString() ??
          'down',
      baseUrl: json['baseUrl']?.toString(),
      lastHeartbeat: _asDateTime(
        json['lastSeen'] ?? json['lastHeartbeat'] ?? json['lastHeartbeatAt'],
      ),
      engineVersion: json['engineVersion']?.toString(),
      usedBytes: _asInt(json['usedBytes']),
      quotaBytes: _asInt(json['quotaBytes']),
      diskFreeBytes:
          _asInt(json['diskFree'] ?? json['diskFreeBytes']),
      r2Bytes: _asInt(json['r2Bytes']),
      ingestRateGBperDay:
          _asDouble(json['ingestRateGBperDay'] ?? json['ingestRateGbPerDay']),
      destinations: destinations is Map
          ? Map<String, dynamic>.from(destinations)
          : const {},
    );
  }

  /// Server id (`primary` / `backup-1` …).
  final String id;

  /// Display name.
  final String name;

  /// `'primary'` or `'backup'`.
  final String role;

  /// `'leader'` / `'standby'` / `'down'`.
  final String status;

  final String? baseUrl;
  final DateTime? lastHeartbeat;
  final String? engineVersion;
  final int? usedBytes;
  final int? quotaBytes;
  final int? diskFreeBytes;
  final int? r2Bytes;

  /// Media ingest rate in GB/day, from the conductor's quota
  /// aggregates — drives the remaining-time estimate.
  final double? ingestRateGBperDay;

  /// Per-destination health: `{facebook: {state, lastError, …},
  /// youtube: {…}}` (empty when the conductor reports none).
  final Map<String, dynamic> destinations;

  bool get isLeader => status == 'leader';
  bool get isBackup => role == 'backup';

  /// Fraction of the disk quota used (null when unknown).
  double? get diskUsedFraction {
    if (usedBytes == null || quotaBytes == null || quotaBytes! <= 0) {
      return null;
    }
    return (usedBytes! / quotaBytes!).clamp(0.0, 1.0);
  }

  /// Human remaining-time estimate from the quota + ingest rate
  /// (contract §5.2): `'≈ 12 days left'`, `'Full'`, or `'—'`
  /// when the conductor reports no usable numbers.
  String get remainingTimeEstimate =>
      ConductorService.remainingTimeEstimate(
        usedBytes: usedBytes,
        quotaBytes: quotaBytes,
        ingestRateGBperDay: ingestRateGBperDay,
      );
}

/// Conductor state, from `GET /api/conductor/state`: leader +
/// playlist cursor + breaking + quota aggregates.
class ConductorState {
  ConductorState({
    this.leaderId,
    this.leaderName,
    this.leaderRole,
    this.leaderBaseUrl,
    this.currentItemId,
    this.offsetSec,
    this.startedAt,
    this.breakingActive = false,
    this.breakingHeadline,
    this.quotaByServer = const {},
    this.r2Bytes,
  });

  factory ConductorState.fromJson(Map<String, dynamic> json) {
    String? leaderId;
    String? leaderName;
    String? leaderRole;
    String? leaderBaseUrl;
    final leaderRaw = json['leader'];
    if (leaderRaw is String) {
      leaderId = leaderRaw;
    } else if (leaderRaw is Map) {
      final leader = Map<String, dynamic>.from(leaderRaw);
      leaderId =
          leader['serverId']?.toString() ?? leader['id']?.toString();
      leaderName = leader['name']?.toString();
      leaderRole = leader['role']?.toString();
      leaderBaseUrl = leader['baseUrl']?.toString();
    }
    // The playlist cursor may be nested under `cursor` or flat.
    final cursor = json['cursor'] is Map
        ? Map<String, dynamic>.from(json['cursor'] as Map)
        : json;
    final breaking = json['breaking'] is Map
        ? Map<String, dynamic>.from(json['breaking'] as Map)
        : null;
    final quotaRaw = json['quota'] is Map
        ? Map<String, dynamic>.from(json['quota'] as Map)
        : <String, dynamic>{};
    final quotaByServer = <String, Map<String, dynamic>>{};
    quotaRaw.forEach((key, value) {
      if (value is Map) {
        quotaByServer[key] = Map<String, dynamic>.from(value);
      }
    });
    int? r2Bytes = _asInt(json['r2Bytes']);
    // R2 usage may live inside the quota aggregates instead.
    r2Bytes ??= quotaByServer.values
        .map((q) => _asInt(q['r2Bytes']))
        .firstWhere((v) => v != null, orElse: () => null);
    return ConductorState(
      leaderId: leaderId,
      leaderName: leaderName,
      leaderRole: leaderRole,
      leaderBaseUrl: leaderBaseUrl,
      currentItemId: cursor['currentItemId']?.toString(),
      offsetSec: _asDouble(cursor['offsetSec']),
      startedAt: _asDateTime(
        cursor['startedAt'] ?? json['startedAt'],
      ),
      breakingActive: breaking?['active'] == true,
      breakingHeadline: breaking?['headline']?.toString(),
      quotaByServer: quotaByServer,
      r2Bytes: r2Bytes,
    );
  }

  final String? leaderId;
  final String? leaderName;
  final String? leaderRole;
  final String? leaderBaseUrl;
  final String? currentItemId;
  final double? offsetSec;
  final DateTime? startedAt;
  final bool breakingActive;
  final String? breakingHeadline;

  /// Per-server quota aggregates, keyed by server id.
  final Map<String, Map<String, dynamic>> quotaByServer;

  /// Shared-media (R2) usage in bytes, when reported.
  final int? r2Bytes;

  /// `'Primary'` / `'Backup'` / `'Unknown'` — never a fake name.
  String get leaderLabel {
    if (leaderRole == 'backup') return 'Backup';
    if (leaderRole == 'primary') return 'Primary';
    return leaderName ?? leaderId ?? 'Unknown';
  }
}

/// One failover, from `GET /api/conductor/failover-history`.
class FailoverEvent {
  FailoverEvent({this.at, this.from, this.to, this.reason});

  factory FailoverEvent.fromJson(Map<String, dynamic> json) {
    return FailoverEvent(
      at: _asDateTime(json['at'] ?? json['timestamp']),
      from: json['from']?.toString(),
      to: json['to']?.toString(),
      reason: json['reason']?.toString(),
    );
  }

  final DateTime? at;
  final String? from;
  final String? to;
  final String? reason;
}

int? _asInt(Object? value) {
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value);
  return null;
}

double? _asDouble(Object? value) {
  if (value is num) return value.toDouble();
  if (value is String) return double.tryParse(value);
  return null;
}

DateTime? _asDateTime(Object? value) {
  if (value is DateTime) return value;
  if (value is num) {
    // Epoch millis (or seconds, when suspiciously small).
    final millis = value > 100000000000 ? value.toInt() : value.toInt() * 1000;
    return DateTime.fromMillisecondsSinceEpoch(millis);
  }
  if (value is String && value.isNotEmpty) {
    return DateTime.tryParse(value);
  }
  return null;
}

/// Conductor client + connection state (v1.0.3, contract §5).
///
/// A [ChangeNotifier]: the Servers screen and the Dashboard listen
/// and rebuild when the mode, servers or state change.
class ConductorService extends ChangeNotifier {
  ConductorService(this.api, this.settings);

  final ApiClient api;
  final CloudSettings settings;

  ConductorConnectionMode _mode = ConductorConnectionMode.direct;
  ConductorConnectionMode get mode => _mode;

  /// Last successfully fetched servers (kept on failure — stale
  /// data with an honest error beats a blank screen).
  List<ConductorServer> servers = [];

  /// Last successfully fetched conductor state.
  ConductorState? state;

  /// Last successfully fetched failover history.
  List<FailoverEvent> failoverHistory = [];

  /// Last conductor failure, human-readable (null = no failure).
  String? lastError;

  bool _refreshing = false;

  bool get isConductorConfigured => AppConfig.isConductorConfigured;

  /// True while talking to the last-known leader because the
  /// conductor is unreachable.
  bool get isFallback => _mode == ConductorConnectionMode.fallback;

  ConductorServer? get leader {
    for (final server in servers) {
      if (server.isLeader) return server;
    }
    return null;
  }

  ConductorServer? get backup {
    for (final server in servers) {
      if (server.isBackup) return server;
    }
    return null;
  }

  bool get hasBackup => backup != null;

  /// The operator's auto-failover preference (local only — see
  /// [CloudSettings.autoFailoverKey]).
  bool get autoFailover => settings.autoFailover;

  /// Failover controls are shown unless the token is PROVEN
  /// read-only (contract §5.2 + the existing 403 rule). An
  /// unproven token still sees them — a 403 on the attempt proves
  /// read-only, exactly like GO LIVE does today.
  bool get showFailoverControls => settings.tokenRole != 'read-only';

  /// Refreshes servers + state (+ history, best-effort) from the
  /// conductor. Fail-soft: on any failure the previous data stays
  /// on screen, [lastError] is set, and — when a last-known leader
  /// exists — the app falls back to it directly. Never throws.
  Future<void> refresh() async {
    if (_refreshing) return;
    if (!isConductorConfigured) {
      if (_mode != ConductorConnectionMode.direct ||
          AppConfig.conductorFallbackActive) {
        AppConfig.conductorFallbackActive = false;
        _mode = ConductorConnectionMode.direct;
        notifyListeners();
      }
      return;
    }
    _refreshing = true;
    try {
      final serversData = await api.get('/api/conductor/servers');
      final nextServers = _parseServers(serversData);
      final stateData = await api.get('/api/conductor/state');
      final nextState = ConductorState.fromJson(stateData);
      // Failover history is display-only: a failure here must not
      // fail the whole refresh.
      List<FailoverEvent> nextHistory = failoverHistory;
      try {
        final historyData =
            await api.get('/api/conductor/failover-history');
        nextHistory = _parseHistory(historyData);
      } catch (_) {
        // Keep the previous history.
      }
      servers = nextServers;
      state = nextState;
      failoverHistory = nextHistory;
      lastError = null;
      AppConfig.conductorFallbackActive = false;
      _mode = ConductorConnectionMode.conductor;
      await _recordLeader(nextState, nextServers);
    } catch (e) {
      // A transport failure already switched us to fallback via
      // [noteTransportFailure] — keep its honest message instead
      // of overwriting it with whatever the follow-up call said.
      // An HTTP error (e.g. 404/500) from a REACHABLE conductor is
      // not "unreachable": it keeps conductor mode with the real
      // error, and only a transport failure falls back to the
      // last-known leader.
      if (_mode != ConductorConnectionMode.fallback) {
        lastError = friendlyCloudError(e);
        final leaderUrl = settings.savedLastKnownLeaderUrl;
        // Any conductor failure — unreachable, erroring, or
        // answering garbage — falls back to the last-known leader
        // when one is known: the app's job is to keep controlling
        // the broadcast, and the fallback banner says so honestly.
        // (Transport errors already switched us via
        // [noteTransportFailure]; this covers HTTP errors too.)
        // Without a known leader there is nowhere to fall back to:
        // stay in conductor mode with the error recorded.
        if (leaderUrl != null && leaderUrl.isNotEmpty) {
          AppConfig.conductorFallbackActive = true;
          _mode = ConductorConnectionMode.fallback;
          final isTransport = e is SocketException ||
              e is http.ClientException ||
              e is TimeoutException;
          lastError = isTransport
              ? 'Conductor unreachable — using last-known leader.'
              : 'Conductor error — using last-known leader.';
        } else {
          _mode = ConductorConnectionMode.conductor;
        }
      }
    } finally {
      _refreshing = false;
      notifyListeners();
    }
  }

  /// Called by [ApiClient.onTransportFailure] when any cloud
  /// request fails at the transport level. Only a configured
  /// conductor with a known leader switches the app to fallback
  /// mode — a dead direct server is not a conductor failure, and
  /// with no known leader there is nowhere to fall back to.
  void noteTransportFailure() {
    if (!isConductorConfigured) return;
    final leaderUrl = settings.savedLastKnownLeaderUrl;
    if (leaderUrl == null || leaderUrl.isEmpty) return;
    if (_mode == ConductorConnectionMode.fallback &&
        AppConfig.conductorFallbackActive) {
      return;
    }
    AppConfig.conductorFallbackActive = true;
    _mode = ConductorConnectionMode.fallback;
    lastError = 'Conductor unreachable — using last-known leader.';
    notifyListeners();
  }

  /// Probes the conductor URL directly (bypassing the fallback
  /// base ApiClient is currently using) and, when it answers,
  /// switches the app back to conductor mode and refreshes.
  /// Returns true when the conductor is back. Never throws.
  Future<bool> probeConductor() async {
    if (!isConductorConfigured) return false;
    try {
      final headers = await settings.authHeaders();
      final response = await http
          .get(
            Uri.parse('${AppConfig.conductorUrl}/api/conductor/servers'),
            headers: headers,
          )
          .timeout(AppConfig.requestTimeout);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        lastError = 'Conductor answered ${response.statusCode}.';
        notifyListeners();
        return false;
      }
      AppConfig.conductorFallbackActive = false;
      _mode = ConductorConnectionMode.conductor;
      lastError = null;
      notifyListeners();
      await refresh();
      return true;
    } catch (e) {
      lastError = friendlyCloudError(e);
      notifyListeners();
      return false;
    }
  }

  /// Manual failover (contract §4.3/§5.2): asks the conductor to
  /// move the lease to [targetServerId]. Operator-only — a 403
  /// marks the token read-only (existing rule) and rethrows so
  /// the caller can show the honest message.
  ///
  /// NOTE — unverified interface detail: contract §4.3 does not
  /// name the switch request body. This sends
  /// `{'targetServerId': …}`; the conductor half must accept that
  /// field (coordinator to reconcile — see V103-FLUTTER-REPORT).
  Future<Map<String, dynamic>> switchLeader(
    String targetServerId,
  ) async {
    try {
      final result = await api.post(
        '/api/conductor/switch',
        body: {'targetServerId': targetServerId},
      );
      // A successful write proves the token is an operator token.
      await settings.markOperator();
      await refresh();
      return result;
    } on CloudHttpException catch (e) {
      if (e.statusCode == 403) {
        await settings.markReadOnly();
      }
      rethrow;
    }
  }

  /// Saves the operator's auto-failover preference (local only —
  /// the conductor exposes no endpoint for it).
  Future<void> setAutoFailover(bool value) async {
    await settings.setAutoFailover(value);
    notifyListeners();
  }

  /// Records the leader's direct base URL as the last-known
  /// leader (for fallback), from the conductor state or the
  /// leader server's record. Writes prefs only when it changed.
  Future<void> _recordLeader(
    ConductorState nextState,
    List<ConductorServer> nextServers,
  ) async {
    var leaderUrl = nextState.leaderBaseUrl;
    leaderUrl ??= nextServers
        .where((s) => s.isLeader)
        .map((s) => s.baseUrl)
        .firstWhere(
          (url) => url != null && url.isNotEmpty,
          orElse: () => null,
        );
    if (leaderUrl == null ||
        leaderUrl.isEmpty ||
        leaderUrl == settings.savedLastKnownLeaderUrl) {
      return;
    }
    try {
      await settings.saveLastKnownLeaderUrl(leaderUrl);
    } catch (_) {
      // A bad leader URL must never fail the refresh — the
      // conductor data on screen is still good.
    }
  }

  List<ConductorServer> _parseServers(Map<String, dynamic> data) {
    final raw = data['servers'];
    final items = <Map<String, dynamic>>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) items.add(Map<String, dynamic>.from(item));
      }
    } else if (raw is Map) {
      raw.forEach((key, value) {
        if (value is Map) {
          final server = Map<String, dynamic>.from(value);
          server.putIfAbsent('serverId', () => key.toString());
          items.add(server);
        }
      });
    }
    return items.map(ConductorServer.fromJson).toList();
  }

  List<FailoverEvent> _parseHistory(Map<String, dynamic> data) {
    final raw = data['history'] ?? data['failovers'] ?? data['events'];
    if (raw is! List) return <FailoverEvent>[];
    return raw
        .whereType<Map>()
        .map((e) => FailoverEvent.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  // --------------------------------------------------
  // Display helpers (pure, unit-tested)
  // --------------------------------------------------

  /// Formats a byte count as `12.4 GB` / `850 MB` / `42 KB`.
  static String formatBytes(int? bytes) {
    if (bytes == null) return '—';
    if (bytes < 0) return '—';
    const gb = 1024 * 1024 * 1024;
    const mb = 1024 * 1024;
    const kb = 1024;
    if (bytes >= gb) return '${(bytes / gb).toStringAsFixed(1)} GB';
    if (bytes >= mb) return '${(bytes / mb).toStringAsFixed(0)} MB';
    if (bytes >= kb) return '${(bytes / kb).toStringAsFixed(0)} KB';
    return '$bytes B';
  }

  /// Remaining-time estimate from quota + ingest rate: `'≈ N days
  /// left'`, `'Full'` when the quota is exhausted, `'—'` when the
  /// numbers needed are missing. Never invents a rate.
  static String remainingTimeEstimate({
    required int? usedBytes,
    required int? quotaBytes,
    required double? ingestRateGBperDay,
  }) {
    if (usedBytes == null || quotaBytes == null || quotaBytes <= 0) {
      return '—';
    }
    final remaining = quotaBytes - usedBytes;
    if (remaining <= 0) return 'Full';
    if (ingestRateGBperDay == null || ingestRateGBperDay <= 0) {
      return '—';
    }
    const gb = 1024 * 1024 * 1024;
    final days = remaining / (ingestRateGBperDay * gb);
    if (days < 1) return '< 1 day left';
    if (days < 2) return '≈ 1 day left';
    return '≈ ${days.round()} days left';
  }

  /// `'12 s ago'` / `'3 min ago'` / `'2 h ago'` / `'Unknown'`.
  static String heartbeatAge(DateTime? lastHeartbeat, {DateTime? now}) {
    if (lastHeartbeat == null) return 'Unknown';
    final age = (now ?? DateTime.now()).difference(lastHeartbeat);
    if (age.isNegative) return 'just now';
    if (age.inSeconds < 60) return '${age.inSeconds} s ago';
    if (age.inMinutes < 60) return '${age.inMinutes} min ago';
    if (age.inHours < 24) return '${age.inHours} h ago';
    return '${age.inDays} d ago';
  }

  /// `'14:32'` from a timestamp (local time), `'—'` when unknown.
  static String timeOfDay(DateTime? at) {
    if (at == null) return '—';
    final local = at.toLocal();
    final h = local.hour.toString().padLeft(2, '0');
    final m = local.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }
}
