// Servers screen (v1.0.3, contract §5.2) — multi-server management
// + monitoring. Additive only: it reads conductor state and sends
// the operator's manual-switch request. It never touches the
// playlist, the media library or Breaking News.
//
// Honesty rules: no conductor → "Conductor not set up". No backup
// registered → "Backup: not set up — failover unavailable" (never
// a fake backup, never a fake "protected" badge). A failed refresh
// keeps the last-known servers on screen with the error shown.
import 'dart:async';

import 'package:flutter/material.dart';

import '../config/app_config.dart';
import '../services/cloud_error.dart';
import '../services/cloud_media_service.dart';
import '../services/cloud_settings.dart';
import '../services/conductor_service.dart';

const Color _bgColor = Color(0xFF090D16);
const Color _cardColor = Color(0xFF151D2B);
const Color _redColor = Color(0xFFE50925);
const Color _blueColor = Color(0xFF2678E8);
const Color _greenColor = Color(0xFF19B77A);

class ServersScreen extends StatefulWidget {
  /// Null when the app was built without cloud services — the
  /// screen then explains that instead of faking servers.
  const ServersScreen({
    super.key,
    required this.conductorService,
    required this.cloudSettings,
    this.cloudMediaService,
  });

  final ConductorService? conductorService;
  final CloudSettings cloudSettings;

  /// Used for the direct-mode quota fallback (engine `/api/media`
  /// storage) when no conductor is configured.
  final CloudMediaService? cloudMediaService;

  @override
  State<ServersScreen> createState() => _ServersScreenState();
}

class _ServersScreenState extends State<ServersScreen> {
  bool _switching = false;
  bool _retrying = false;

  /// Direct-mode engine quota (contract §5.2 fallback): the
  /// `storage` map from GET /api/media. Null = not loaded / failed.
  Map<String, dynamic>? _directStorage;
  bool _directQuotaFailed = false;

  @override
  void initState() {
    super.initState();
    widget.conductorService?.addListener(_onConductorChanged);
    final service = widget.conductorService;
    if (service != null && service.isConductorConfigured) {
      unawaited(service.refresh());
    } else {
      unawaited(_loadDirectQuota());
    }
  }

  @override
  void dispose() {
    widget.conductorService?.removeListener(_onConductorChanged);
    super.dispose();
  }

  void _onConductorChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _loadDirectQuota() async {
    final media = widget.cloudMediaService;
    if (media == null || !AppConfig.isConfigured) return;
    try {
      final library = await media.getMediaLibrary();
      if (!mounted) return;
      setState(() {
        _directStorage = library.storage;
        _directQuotaFailed = library.storage == null;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _directQuotaFailed = true);
    }
  }

  Future<void> _retryConductor() async {
    final service = widget.conductorService;
    if (service == null || _retrying) return;
    setState(() => _retrying = true);
    final ok = await service.probeConductor();
    if (!mounted) return;
    setState(() => _retrying = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? 'Conductor is back — using the conductor again.'
              : 'Conductor still unreachable — staying on the '
                  'last-known leader.',
        ),
      ),
    );
  }

  Future<void> _switchTo(ConductorServer target) async {
    final service = widget.conductorService;
    if (service == null || _switching) return;
    setState(() => _switching = true);
    try {
      await service.switchLeader(target.id);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Switched to ${target.name}.'),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(friendlyCloudError(e))),
      );
    } finally {
      if (mounted) setState(() => _switching = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final service = widget.conductorService;
    return Scaffold(
      backgroundColor: _bgColor,
      appBar: AppBar(
        title: const Text('Servers'),
        backgroundColor: _bgColor,
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh server status',
            onPressed: service == null
                ? null
                : () {
                    if (service.isConductorConfigured) {
                      unawaited(service.refresh());
                    } else {
                      unawaited(_loadDirectQuota());
                    }
                  },
          ),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (service == null) ...[
              _infoCard(
                Icons.dns_outlined,
                'Servers unavailable',
                'Cloud services are not set up in this build, so no '
                    'server status can be shown.',
                Colors.orangeAccent,
              ),
            ] else if (!service.isConductorConfigured) ...[
              _notSetUp(service),
            ] else ...[
              _connectionBanner(service),
              const SizedBox(height: 12),
              ...service.servers.map(_serverCard),
              if (service.servers.isEmpty) ...[
                _infoCard(
                  Icons.dns_outlined,
                  'No servers registered',
                  'The conductor answered but reports no servers yet. '
                      'Register the primary server on the conductor '
                      'first.',
                  Colors.orangeAccent,
                ),
              ],
              if (!service.hasBackup) ...[
                const SizedBox(height: 12),
                _infoCard(
                  Icons.warning_amber_outlined,
                  'Backup: not set up — failover unavailable',
                  'No backup server is registered with the conductor, '
                      'so there is nothing to fail over to. The live '
                      'broadcast has no backup until one is set up.',
                  Colors.orangeAccent,
                ),
              ],
              const SizedBox(height: 20),
              _failoverSection(service),
              const SizedBox(height: 20),
              _historySection(service),
            ],
            const SizedBox(height: 20),
            const Center(
              child: Text(
                'Servers are managed by the conductor — this app '
                'never holds stream keys or picks an encoder.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white38, fontSize: 11),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Honest "no conductor" state (contract §5.2): explains what
  /// is missing and shows the direct-mode engine quota instead of
  /// pretending multi-server status exists.
  Widget _notSetUp(ConductorService service) {
    final storage = _directStorage;
    final used = storage == null
        ? null
        : (storage['usedBytes'] is num
            ? (storage['usedBytes'] as num).toInt()
            : null);
    final quota = storage == null
        ? null
        : (storage['quotaBytes'] is num
            ? (storage['quotaBytes'] as num).toInt()
            : null);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _infoCard(
          Icons.dns_outlined,
          'Conductor not set up',
          'No Conductor URL is saved in Settings, so this app talks '
              'directly to the server URL. Add the Conductor URL in '
              'Settings to manage multiple servers and see failover '
              'status here.',
          Colors.orangeAccent,
        ),
        const SizedBox(height: 12),
        _sectionTitle('DIRECT CONNECTION — ENGINE QUOTA'),
        const SizedBox(height: 8),
        _card(
          child: _directQuotaFailed
              ? const Text(
                  'Engine quota unavailable — the server did not '
                  'answer.',
                  style: TextStyle(color: Colors.white70, fontSize: 12),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _kvRow(
                      'Media stored',
                      ConductorService.formatBytes(used),
                    ),
                    _kvRow(
                      'Quota',
                      quota == null
                          ? 'No quota set'
                          : ConductorService.formatBytes(quota),
                    ),
                    _kvRow(
                      'Remaining time',
                      ConductorService.remainingTimeEstimate(
                        usedBytes: used,
                        quotaBytes: quota,
                        ingestRateGBperDay: null,
                      ),
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      'Remaining time needs the conductor\'s ingest '
                      'rate — the engine alone does not report one.',
                      style:
                          TextStyle(color: Colors.white38, fontSize: 11),
                    ),
                  ],
                ),
        ),
      ],
    );
  }

  /// Connection-mode banner: conductor / fallback (honest) / error.
  Widget _connectionBanner(ConductorService service) {
    switch (service.mode) {
      case ConductorConnectionMode.fallback:
        return _card(
          color: Colors.orange.withValues(alpha: 0.12),
          border: Colors.orange.withValues(alpha: 0.4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Row(
                children: [
                  Icon(Icons.warning_amber_outlined,
                      color: Colors.orangeAccent, size: 20),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Conductor unreachable — using last-known leader',
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 13,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                'Talking directly to '
                '${AppConfig.lastKnownLeaderUrl.isNotEmpty ? AppConfig.lastKnownLeaderUrl : 'the last-known leader'} '
                'until the conductor answers again. The broadcast '
                'itself is unaffected.',
                style: const TextStyle(
                  color: Colors.white70,
                  fontSize: 12,
                ),
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: _retrying ? null : _retryConductor,
                  icon: const Icon(Icons.refresh, size: 18),
                  label: Text(_retrying ? 'Retrying…' : 'Retry conductor'),
                ),
              ),
            ],
          ),
        );
      case ConductorConnectionMode.conductor:
        // Configured but the last refresh failed (lastError set):
        // say so with the real error + a retry — never claim
        // "Connected via conductor" on stale data.
        if (service.lastError != null) {
          return _card(
            color: Colors.orange.withValues(alpha: 0.12),
            border: Colors.orange.withValues(alpha: 0.4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Row(
                  children: [
                    Icon(Icons.warning_amber_outlined,
                        color: Colors.orangeAccent, size: 20),
                    SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Conductor error — showing last-known servers',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  service.lastError!,
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 12,
                  ),
                ),
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: _retrying ? null : _retryConductor,
                    icon: const Icon(Icons.refresh, size: 18),
                    label:
                        Text(_retrying ? 'Retrying…' : 'Retry conductor'),
                  ),
                ),
              ],
            ),
          );
        }
        return _card(
          color: _greenColor.withValues(alpha: 0.10),
          border: _greenColor.withValues(alpha: 0.35),
          child: Row(
            children: [
              const Icon(Icons.check_circle_outline,
                  color: _greenColor, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Connected via conductor'
                  '${service.leader != null ? ' — leader: ${service.leader!.name}' : ''}',
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 13,
                  ),
                ),
              ),
            ],
          ),
        );
      case ConductorConnectionMode.direct:
        return _card(
          child: const Text(
            'Direct connection — no conductor configured.',
            style: TextStyle(color: Colors.white70, fontSize: 12),
          ),
        );
    }
  }

  Widget _serverCard(ConductorServer server) {
    final statusColor = switch (server.status) {
      'leader' => _greenColor,
      'standby' => _blueColor,
      _ => _redColor,
    };
    final statusLabel = switch (server.status) {
      'leader' => 'LEADER',
      'standby' => 'STANDBY',
      _ => 'DOWN',
    };
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: _card(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    server.name,
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 15,
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: _blueColor.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    server.role.toUpperCase(),
                    style: const TextStyle(
                      color: _blueColor,
                      fontWeight: FontWeight.bold,
                      fontSize: 10,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: statusColor.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    statusLabel,
                    style: TextStyle(
                      color: statusColor,
                      fontWeight: FontWeight.bold,
                      fontSize: 10,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            _kvRow(
              'Last heartbeat',
              ConductorService.heartbeatAge(server.lastHeartbeat),
            ),
            _kvRow('Engine version', server.engineVersion ?? 'Unknown'),
            if (server.baseUrl != null && server.baseUrl!.isNotEmpty)
              _kvRow('URL', server.baseUrl!),
            const SizedBox(height: 10),
            _quotaGauge(server),
            if (server.r2Bytes != null) ...[
              const SizedBox(height: 6),
              _kvRow(
                'Shared media (R2)',
                ConductorService.formatBytes(server.r2Bytes),
              ),
            ],
            if (server.destinations.isNotEmpty) ...[
              const SizedBox(height: 10),
              const Text(
                'DESTINATIONS',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.bold,
                  color: Colors.white70,
                ),
              ),
              const SizedBox(height: 4),
              ...server.destinations.entries.map(
                (entry) => _destinationRow(entry.key, entry.value),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// Disk/quota gauge with remaining-time estimate (contract §5.2).
  Widget _quotaGauge(ConductorServer server) {
    final fraction = server.diskUsedFraction;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            const Text(
              'Disk / quota',
              style: TextStyle(fontSize: 12, color: Colors.white70),
            ),
            Text(
              server.usedBytes == null || server.quotaBytes == null
                  ? 'Unknown'
                  : '${ConductorService.formatBytes(server.usedBytes)} '
                      'of ${ConductorService.formatBytes(server.quotaBytes)}',
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        LinearProgressIndicator(
          value: fraction ?? 0,
          backgroundColor: Colors.white.withValues(alpha: 0.12),
          valueColor: AlwaysStoppedAnimation<Color>(
            fraction == null
                ? Colors.white38
                : fraction > 0.9
                    ? _redColor
                    : fraction > 0.75
                        ? Colors.orangeAccent
                        : _greenColor,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          'Remaining time: ${server.remainingTimeEstimate}',
          style: const TextStyle(color: Colors.white54, fontSize: 11),
        ),
      ],
    );
  }

  Widget _destinationRow(String id, Object? raw) {
    final dest = raw is Map ? Map<String, dynamic>.from(raw) : null;
    final state = dest?['state']?.toString() ??
        (dest?['configured'] == true ? 'configured' : null);
    final color = switch (state) {
      'live' => _greenColor,
      'dead' => _redColor,
      _ => Colors.orangeAccent,
    };
    final label = switch (state) {
      'live' => 'Live',
      'dead' => 'Dead',
      'recovering' => 'Recovering',
      'configured' => 'Configured — status unknown',
      _ => 'Unknown',
    };
    final error = dest?['lastError']?.toString();
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Row(
        children: [
          Icon(Icons.circle, size: 8, color: color),
          const SizedBox(width: 8),
          Text(
            id == 'facebook'
                ? 'Facebook'
                : id == 'youtube'
                    ? 'YouTube'
                    : id,
            style: const TextStyle(fontSize: 12),
          ),
          const Spacer(),
          Flexible(
            child: Text(
              error != null && error.isNotEmpty && state == 'dead'
                  ? '$label — $error'
                  : label,
              style: TextStyle(color: color, fontSize: 12),
              textAlign: TextAlign.end,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  /// Failover settings (contract §5.2): auto-failover toggle +
  /// manual switch, operator-only. With no backup registered the
  /// controls are disabled with the honest reason.
  Widget _failoverSection(ConductorService service) {
    final leader = service.leader;
    final backupServer = service.backup;
    final canSwitch = service.hasBackup && leader != null;
    final switchTarget = leader?.isBackup == true
        ? service.servers.where((s) => !s.isBackup).firstOrNull
        : backupServer;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionTitle('FAILOVER'),
        const SizedBox(height: 8),
        _card(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (!service.showFailoverControls) ...[
                const Text(
                  'Read-only token — failover controls need an '
                  'operator token in Settings.',
                  style: TextStyle(
                    color: Colors.orangeAccent,
                    fontSize: 12,
                  ),
                ),
              ] else ...[
                // The SwitchListTile needs its own Material: the
                // card is a DecoratedBox with a background colour,
                // which would hide the tile's ink splashes (the
                // same defect Settings fixed in Phase 8).
                Material(
                  color: Colors.transparent,
                  borderRadius: BorderRadius.circular(17),
                  clipBehavior: Clip.antiAlias,
                  child: SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text(
                      'Auto-failover',
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 13,
                      ),
                    ),
                    subtitle: const Text(
                      'The conductor promotes a healthy standby when '
                      'the leader is down. Stored on this device as '
                      'the operator\'s preference.',
                      style: TextStyle(
                        color: Colors.white54,
                        fontSize: 11,
                      ),
                    ),
                    value: service.autoFailover,
                    onChanged: !service.hasBackup || _switching
                        ? null
                        : (value) {
                            unawaited(service.setAutoFailover(value));
                          },
                  ),
                ),
                if (!service.hasBackup)
                  const Text(
                    'No backup registered — auto-failover has nothing '
                    'to promote to.',
                    style: TextStyle(
                      color: Colors.orangeAccent,
                      fontSize: 11,
                    ),
                  ),
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: !canSwitch || _switching
                        ? null
                        : () => _switchTo(switchTarget!),
                    icon: const Icon(Icons.swap_horiz, size: 18),
                    label: Text(
                      _switching
                          ? 'Switching…'
                          : switchTarget == null
                              ? 'Switch server'
                              : 'Switch to ${switchTarget.name}',
                    ),
                  ),
                ),
                if (!service.hasBackup) ...[
                  const SizedBox(height: 6),
                  const Text(
                    'Manual switch is unavailable — no backup server '
                    'is registered.',
                    style: TextStyle(
                      color: Colors.orangeAccent,
                      fontSize: 11,
                    ),
                  ),
                ],
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _historySection(ConductorService service) {
    final history = service.failoverHistory;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionTitle('FAILOVER HISTORY'),
        const SizedBox(height: 8),
        _card(
          child: history.isEmpty
              ? const Text(
                  'No failovers recorded yet.',
                  style: TextStyle(color: Colors.white70, fontSize: 12),
                )
              : Column(
                  children: history
                      .map(
                        (event) => Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Row(
                            crossAxisAlignment:
                                CrossAxisAlignment.start,
                            children: [
                              Text(
                                ConductorService.timeOfDay(event.at),
                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 12,
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  '${event.from ?? '?'} → ${event.to ?? '?'}'
                                  '${event.reason != null && event.reason!.isNotEmpty ? ' — ${event.reason}' : ''}',
                                  style: const TextStyle(
                                    color: Colors.white70,
                                    fontSize: 12,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                      .toList(),
                ),
        ),
      ],
    );
  }

  Widget _sectionTitle(String title) {
    return Text(
      title,
      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
    );
  }

  Widget _card({
    required Widget child,
    Color? color,
    Color? border,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(15),
      decoration: BoxDecoration(
        color: color ?? _cardColor,
        borderRadius: BorderRadius.circular(17),
        border: Border.all(
          color: border ?? Colors.white.withValues(alpha: 0.06),
        ),
      ),
      child: child,
    );
  }

  Widget _infoCard(
    IconData icon,
    String title,
    String body,
    Color accent,
  ) {
    return _card(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: accent, size: 26),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 14,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  body,
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _kvRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        children: [
          Text(
            label,
            style: const TextStyle(fontSize: 12, color: Colors.white70),
          ),
          const Spacer(),
          Flexible(
            child: Text(
              value,
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
              ),
              textAlign: TextAlign.end,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}
