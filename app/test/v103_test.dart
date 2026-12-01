// v1.0.3 tests — ConductorService pure helpers + model parsing,
// Servers screen widget states, Dashboard leader badge.
//
// No live server and no dart-define needed: the service tests
// here are pure (no HTTP); the widget tests pre-populate a real
// ConductorService's fields and never need a conductor to answer
// (a failed refresh keeps the pre-populated data on screen —
// that IS the behaviour under test).
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:nigraan_broadcasting_studio/config/app_config.dart';
import 'package:nigraan_broadcasting_studio/main.dart';
import 'package:nigraan_broadcasting_studio/screens/servers_screen.dart';
import 'package:nigraan_broadcasting_studio/services/api_client.dart';
import 'package:nigraan_broadcasting_studio/services/cloud_settings.dart';
import 'package:nigraan_broadcasting_studio/services/conductor_service.dart';
import 'package:nigraan_broadcasting_studio/services/token_storage.dart';

const int _gb = 1024 * 1024 * 1024;

ConductorService _makeService(CloudSettings settings) {
  final api = ApiClient(
    authHeaders: () async => {'Authorization': 'Bearer test-token'},
  );
  return ConductorService(api, settings);
}

ConductorServer _makeServer({
  required String id,
  required String role,
  required String status,
}) {
  return ConductorServer(
    id: id,
    name: id == 'primary' ? 'Primary' : 'Backup',
    role: role,
    status: status,
    baseUrl: 'https://$id.example.test',
    lastHeartbeat: DateTime.now().subtract(const Duration(seconds: 12)),
    engineVersion: '1.0.3',
    usedBytes: 50 * _gb,
    quotaBytes: 150 * _gb,
    diskFreeBytes: 100 * _gb,
    r2Bytes: 10 * _gb,
    ingestRateGBperDay: 5,
    destinations: {
      'facebook': {'state': 'live'},
      'youtube': {'state': 'dead', 'lastError': 'RTMP refused'},
    },
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    AppConfig.runtimeBaseUrl = null;
    AppConfig.runtimeConductorUrl = null;
    AppConfig.runtimeLastKnownLeaderUrl = null;
    AppConfig.conductorFallbackActive = false;
  });

  tearDown(() {
    AppConfig.runtimeBaseUrl = null;
    AppConfig.runtimeConductorUrl = null;
    AppConfig.runtimeLastKnownLeaderUrl = null;
    AppConfig.conductorFallbackActive = false;
  });

  group('ConductorService display helpers (pure)', () {
    test('formatBytes formats GB / MB / KB / B and unknowns', () {
      expect(ConductorService.formatBytes(0), '0 B');
      expect(ConductorService.formatBytes(512), '512 B');
      expect(ConductorService.formatBytes(1536), '2 KB');
      expect(ConductorService.formatBytes(5 * _gb), '5.0 GB');
      expect(ConductorService.formatBytes(null), '—');
      expect(ConductorService.formatBytes(-1), '—');
    });

    test('remainingTimeEstimate uses quota + ingest rate, never '
        'invents one', () {
      expect(
        ConductorService.remainingTimeEstimate(
          usedBytes: 50 * _gb,
          quotaBytes: 150 * _gb,
          ingestRateGBperDay: 5,
        ),
        '≈ 20 days left',
      );
      expect(
        ConductorService.remainingTimeEstimate(
          usedBytes: 50 * _gb,
          quotaBytes: 150 * _gb,
          ingestRateGBperDay: null,
        ),
        '—',
      );
      expect(
        ConductorService.remainingTimeEstimate(
          usedBytes: 50 * _gb,
          quotaBytes: 150 * _gb,
          ingestRateGBperDay: 0,
        ),
        '—',
      );
      expect(
        ConductorService.remainingTimeEstimate(
          usedBytes: 150 * _gb,
          quotaBytes: 150 * _gb,
          ingestRateGBperDay: 5,
        ),
        'Full',
      );
      expect(
        ConductorService.remainingTimeEstimate(
          usedBytes: null,
          quotaBytes: 150 * _gb,
          ingestRateGBperDay: 5,
        ),
        '—',
      );
      expect(
        ConductorService.remainingTimeEstimate(
          usedBytes: 149 * _gb,
          quotaBytes: 150 * _gb,
          ingestRateGBperDay: 5,
        ),
        '< 1 day left',
      );
      expect(
        ConductorService.remainingTimeEstimate(
          usedBytes: 145 * _gb,
          quotaBytes: 150 * _gb,
          ingestRateGBperDay: 5,
        ),
        '≈ 1 day left',
      );
    });

    test('heartbeatAge formats seconds / minutes / hours', () {
      final now = DateTime(2026, 12, 1, 10, 0, 0);
      expect(
        ConductorService.heartbeatAge(
          now.subtract(const Duration(seconds: 30)),
          now: now,
        ),
        '30 s ago',
      );
      expect(
        ConductorService.heartbeatAge(
          now.subtract(const Duration(minutes: 5)),
          now: now,
        ),
        '5 min ago',
      );
      expect(
        ConductorService.heartbeatAge(
          now.subtract(const Duration(hours: 2)),
          now: now,
        ),
        '2 h ago',
      );
      expect(ConductorService.heartbeatAge(null), 'Unknown');
    });

    test('timeOfDay returns HH:MM or —', () {
      expect(ConductorService.timeOfDay(null), '—');
      final formatted =
          ConductorService.timeOfDay(DateTime(2026, 12, 1, 14, 32));
      expect(RegExp(r'^\d{2}:\d{2}$').hasMatch(formatted), isTrue);
    });
  });

  group('Conductor models parse defensively', () {
    test('ConductorServer.fromJson reads the full shape', () {
      final server = ConductorServer.fromJson({
        'serverId': 'primary',
        'name': 'Primary',
        'role': 'primary',
        'status': 'leader',
        'baseUrl': 'https://primary.example.test',
        'lastSeen': '2026-12-01T10:00:00.000Z',
        'engineVersion': '1.0.3',
        'usedBytes': 50 * _gb,
        'quotaBytes': 150 * _gb,
        'ingestRateGBperDay': 5,
        'destinations': {
          'facebook': {'state': 'live'},
        },
      });
      expect(server.id, 'primary');
      expect(server.isLeader, isTrue);
      expect(server.isBackup, isFalse);
      expect(server.diskUsedFraction, closeTo(1 / 3, 0.001));
      expect(server.remainingTimeEstimate, '≈ 20 days left');
      expect(server.destinations['facebook']['state'], 'live');
    });

    test('ConductorServer.fromJson never crashes on an empty map',
        () {
      final server = ConductorServer.fromJson({});
      expect(server.id, 'unknown');
      expect(server.status, 'down');
      expect(server.isLeader, isFalse);
      expect(server.diskUsedFraction, isNull);
      expect(server.remainingTimeEstimate, '—');
    });

    test('ConductorState.fromJson accepts a string leader and a '
        'map leader', () {
      final fromString = ConductorState.fromJson({
        'leader': 'primary',
        'cursor': {'currentItemId': 'media-1', 'offsetSec': 42},
        'breaking': {'active': true, 'headline': 'Big story'},
      });
      expect(fromString.leaderId, 'primary');
      expect(fromString.leaderLabel, 'primary');
      expect(fromString.currentItemId, 'media-1');
      expect(fromString.breakingActive, isTrue);
      expect(fromString.breakingHeadline, 'Big story');

      final fromMap = ConductorState.fromJson({
        'leader': {
          'serverId': 'backup-1',
          'name': 'Backup',
          'role': 'backup',
          'baseUrl': 'https://backup.example.test',
        },
      });
      expect(fromMap.leaderLabel, 'Backup');
      expect(fromMap.leaderBaseUrl, 'https://backup.example.test');
    });

    test('FailoverEvent.fromJson reads at/from/to/reason', () {
      final event = FailoverEvent.fromJson({
        'at': '2026-12-01T10:00:00.000Z',
        'from': 'primary',
        'to': 'backup-1',
        'reason': 'leader down',
      });
      expect(event.from, 'primary');
      expect(event.to, 'backup-1');
      expect(event.reason, 'leader down');
      expect(event.at, isNotNull);
    });
  });

  group('ServersScreen', () {
    Future<CloudSettings> loadSettings() async {
      final settings =
          CloudSettings(tokenStorage: InMemoryTokenStorage());
      await settings.load();
      return settings;
    }

    Future<void> pumpServers(
      WidgetTester tester,
      ConductorService service,
      CloudSettings settings,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ServersScreen(
            conductorService: service,
            cloudSettings: settings,
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('shows Conductor not set up when no conductor URL',
        (tester) async {
      final settings = await loadSettings();
      final service = _makeService(settings);
      await pumpServers(tester, service, settings);
      expect(find.text('Conductor not set up'), findsOneWidget);
      expect(
        find.text('DIRECT CONNECTION — ENGINE QUOTA'),
        findsOneWidget,
      );
      expect(
        find.text('Backup: not set up — failover unavailable'),
        findsNothing,
      );
    });

    testWidgets(
        'lists the leader with quota gauge and the no-backup '
        'warning', (tester) async {
      final settings = await loadSettings();
      AppConfig.runtimeConductorUrl = 'http://localhost:18099';
      final service = _makeService(settings);
      service.servers = [
        _makeServer(id: 'primary', role: 'primary', status: 'leader'),
      ];
      service.state = ConductorState(
        leaderId: 'primary',
        leaderName: 'Primary',
        leaderRole: 'primary',
        leaderBaseUrl: 'http://localhost:18099',
      );
      service.failoverHistory = [];
      await pumpServers(tester, service, settings);
      expect(find.text('Primary'), findsWidgets);
      expect(find.text('LEADER'), findsOneWidget);
      expect(
        find.text('Backup: not set up — failover unavailable'),
        findsOneWidget,
      );
      expect(find.text('50.0 GB of 150.0 GB'), findsOneWidget);
      expect(
        find.text('Remaining time: ≈ 20 days left'),
        findsOneWidget,
      );
      expect(find.text('Shared media (R2)'), findsOneWidget);
      // Per-destination health: live Facebook, dead YouTube with
      // its last error — never hidden.
      expect(find.text('Live'), findsOneWidget);
      expect(find.text('Dead — RTMP refused'), findsOneWidget);
      // No backup: the switch has no target and the reason is shown.
      expect(find.text('Switch server'), findsOneWidget);
      expect(
        find.text(
          'No backup registered — auto-failover has nothing to '
          'promote to.',
        ),
        findsOneWidget,
      );
    });

    testWidgets('operator sees the switch control; a failed switch '
        'says so honestly', (tester) async {
      final settings = await loadSettings();
      AppConfig.runtimeConductorUrl = 'http://localhost:18099';
      await settings.markOperator();
      final service = _makeService(settings);
      service.servers = [
        _makeServer(id: 'primary', role: 'primary', status: 'leader'),
        _makeServer(id: 'backup-1', role: 'backup', status: 'standby'),
      ];
      service.state = ConductorState(
        leaderId: 'primary',
        leaderName: 'Primary',
        leaderRole: 'primary',
        leaderBaseUrl: 'http://localhost:18099',
      );
      await pumpServers(tester, service, settings);
      expect(find.text('STANDBY'), findsOneWidget);
      expect(find.text('Switch to Backup'), findsOneWidget);
      expect(
        find.text('Backup: not set up — failover unavailable'),
        findsNothing,
      );
      // No conductor answers on this port — the tap must fail
      // honestly, never silently and never with a fake success.
      // The switch sits below the fold in the test viewport, so
      // scroll it into view first. The switch failure arrives on
      // a real socket future: widget tests run in fake async, so
      // a plain Future.delayed would never fire — runAsync runs
      // the wait in real time, then settle the SnackBar frame.
      await tester.ensureVisible(find.text('Switch to Backup'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Switch to Backup'));
      await tester.runAsync(() async {
        await Future.delayed(const Duration(seconds: 1));
      });
      await tester.pumpAndSettle();
      // The honest failure, in either environment: on a real phone
      // a dead conductor is "Server not connected"; in this
      // sandbox a dead localhost port is answered with an empty
      // HTTP 400 instead of refused, so ApiClient reports the
      // invalid response. Either way it is an error SnackBar, never
      // a fake "Switched to Backup".
      expect(find.byType(SnackBar), findsOneWidget);
      final snackBar = tester.widget<SnackBar>(find.byType(SnackBar));
      final snackText = (snackBar.content as Text).data ?? '';
      expect(snackText.contains('Switched to'), isFalse);
      expect(
        snackText.contains('Server not connected') ||
            snackText.contains('Server returned an invalid response'),
        isTrue,
      );
    });

    testWidgets('read-only token sees no failover controls',
        (tester) async {
      final settings = await loadSettings();
      AppConfig.runtimeConductorUrl = 'http://localhost:18099';
      await settings.markReadOnly();
      final service = _makeService(settings);
      service.servers = [
        _makeServer(id: 'primary', role: 'primary', status: 'leader'),
        _makeServer(id: 'backup-1', role: 'backup', status: 'standby'),
      ];
      service.state = ConductorState(
        leaderId: 'primary',
        leaderName: 'Primary',
        leaderRole: 'primary',
        leaderBaseUrl: 'http://localhost:18099',
      );
      await pumpServers(tester, service, settings);
      expect(
        find.text(
          'Read-only token — failover controls need an operator '
          'token in Settings.',
        ),
        findsOneWidget,
      );
      expect(find.text('Auto-failover'), findsNothing);
      expect(find.text('Switch to Backup'), findsNothing);
    });

    testWidgets('shows failover history', (tester) async {
      final settings = await loadSettings();
      AppConfig.runtimeConductorUrl = 'http://localhost:18099';
      final service = _makeService(settings);
      service.servers = [
        _makeServer(id: 'primary', role: 'primary', status: 'leader'),
      ];
      service.state = ConductorState(
        leaderId: 'primary',
        leaderName: 'Primary',
        leaderRole: 'primary',
        leaderBaseUrl: 'http://localhost:18099',
      );
      service.failoverHistory = [
        FailoverEvent(
          at: DateTime.utc(2026, 12, 1, 10, 0),
          from: 'primary',
          to: 'backup-1',
          reason: 'leader down',
        ),
      ];
      await pumpServers(tester, service, settings);
      expect(find.text('FAILOVER HISTORY'), findsOneWidget);
      expect(
        find.text('primary → backup-1 — leader down'),
        findsOneWidget,
      );
    });

    testWidgets('shows the honest fallback banner when the '
        'conductor is unreachable', (tester) async {
      final settings = await loadSettings();
      await settings.saveLastKnownLeaderUrl('http://localhost:18099');
      // Set the conductor URL AFTER the save above: every
      // CloudSettings save re-applies all saved URLs, and the
      // conductor URL is not saved yet in this test.
      AppConfig.runtimeConductorUrl = 'http://localhost:18099';
      final service = _makeService(settings);
      service.noteTransportFailure();
      service.servers = [
        _makeServer(id: 'primary', role: 'primary', status: 'leader'),
      ];
      service.state = ConductorState(
        leaderId: 'primary',
        leaderName: 'Primary',
        leaderRole: 'primary',
        leaderBaseUrl: 'http://localhost:18099',
      );
      await pumpServers(tester, service, settings);
      expect(
        find.text('Conductor unreachable — using last-known leader'),
        findsOneWidget,
      );
      expect(find.text('Retry conductor'), findsOneWidget);
    });
  });

  group('Dashboard leader badge', () {
    testWidgets('shows the leader from conductor state',
        (tester) async {
      final settings =
          CloudSettings(tokenStorage: InMemoryTokenStorage());
      await settings.load();
      AppConfig.runtimeConductorUrl = 'http://localhost:18099';
      final service = _makeService(settings);
      service.state = ConductorState(
        leaderId: 'backup-1',
        leaderName: 'Backup',
        leaderRole: 'backup',
      );
      service.failoverHistory = [
        FailoverEvent(
          at: DateTime.utc(2026, 12, 1, 10, 0),
          from: 'primary',
          to: 'backup-1',
          reason: 'leader down',
        ),
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DashboardScreen(
              conductorService: service,
              cloudSettings: settings,
              isVisible: true,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(find.text('Leader: Backup'), findsOneWidget);
      // Dispose so the dashboard's status-poll timer is cancelled
      // before the framework checks for pending timers.
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('shows no leader badge without conductor state',
        (tester) async {
      final settings =
          CloudSettings(tokenStorage: InMemoryTokenStorage());
      await settings.load();
      final service = _makeService(settings);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DashboardScreen(
              conductorService: service,
              cloudSettings: settings,
              isVisible: true,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(find.textContaining('Leader:'), findsNothing);
      expect(find.textContaining('LIVE on'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
