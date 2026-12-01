import 'dart:async';

import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'config/app_config.dart';
import 'engines/playlist_engine.dart';
import 'models/news_video.dart';
import 'screens/breaking_news_screen.dart';
import 'screens/graphics_control_screen.dart';
import 'screens/media_library_screen.dart';
import 'screens/playlist_screen.dart';
import 'services/api_client.dart';
import 'services/app_update_service.dart';
import 'services/broadcast_service.dart';
import 'services/cloud_error.dart';
import 'services/cloud_media_service.dart';
import 'services/cloud_settings.dart';
import 'services/graphics_service.dart';
import 'services/media_library_service.dart';
import 'services/reporter_service.dart';
import 'services/system_health_service.dart';
import 'services/unity_ads_service.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // Re-attach to an update download a previous session left behind.
  // Best-effort and fail-soft by design — startup never waits for it.
  unawaited(AppUpdateService.restorePendingDownload());
  // Unity Ads (production, real ads only): backgrounded and fail-soft —
  // init never throws and never blocks startup.
  unawaited(UnityAdsService.init());
  runApp(const NigraanBroadcastingApp());
}

class NigraanBroadcastingApp extends StatelessWidget {
  const NigraanBroadcastingApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Nigraan Broadcasting Studio',
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xFF090D16),
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFFE50925),
          brightness: Brightness.dark,
        ),
        fontFamily: 'Roboto',
      ),
      home: const MainNavigation(),
    );
  }
}

const Color bgColor = Color(0xFF090D16);
const Color cardColor = Color(0xFF151D2B);
const Color redColor = Color(0xFFE50925);
const Color blueColor = Color(0xFF2678E8);
const Color greenColor = Color(0xFF19B77A);

class MainNavigation extends StatefulWidget {
  const MainNavigation({super.key});

  @override
  State<MainNavigation> createState() => _MainNavigationState();
}

class _MainNavigationState extends State<MainNavigation> {
  int selectedIndex = 0;

  // ONE shared PlaylistEngine for the whole app (Phases 3 + 4) — the
  // Playlist screen and the Breaking News engine both use this instance.
  // No second playlist engine anywhere.
  final PlaylistEngine _playlistEngine = PlaylistEngine();

  // Breaking-news intro file path, if one has been configured
  // (SharedPreferences key 'nigraan_intro_video_path'). Null = no intro.
  String? _introVideoPath;

  // --- Cloud services (Phase 8) ---
  // Built once in initState from the build-time defaults; the
  // GraphicsService is rebuilt whenever the Settings URL changes
  // (it captures its baseUrl in the constructor — ApiClient reads the
  // effective URL at call time, so it never goes stale).
  final CloudSettings _cloudSettings = CloudSettings();
  late final ApiClient _apiClient;
  late final BroadcastService _broadcastService;
  late final SystemHealthService _healthService;
  late final CloudMediaService _cloudMediaService;
  late GraphicsService _graphicsService;
  late ReporterService _reporterService;

  /// Local path → cloud media id for the media library — resolves
  /// the breaking intro's cloud id (null = the intro was never
  /// uploaded, so no intro on the stream, contract §3.6).
  final Map<String, String> _cloudMediaIdsByPath = {};

  String? _introCloudMediaId(String localPath) =>
      _cloudMediaIdsByPath[localPath];

  Future<void> _loadIntroCloudIds() async {
    final videos = await MediaLibraryService().getVideos();
    _cloudMediaIdsByPath.clear();
    for (final v in videos) {
      final id = v.cloudMediaId;
      if (id != null && id.isNotEmpty) {
        _cloudMediaIdsByPath[v.filePath] = id;
      }
    }
  }

  /// Media ids currently saved in the cloud playlist (loaded on
  /// start / after a settings change). Display only — the on-device
  /// PlaylistEngine stays the local player.
  List<String> _cloudPlaylistIds = [];

  /// Last cloud-playlist sync note for the dashboard (null = no note).
  String? _cloudSyncNote;

  Timer? _cloudSyncDebounce;

  @override
  void initState() {
    super.initState();
    _playlistEngine.initialize();
    _loadIntroPath();
    _buildCloudServices();
    unawaited(_loadIntroCloudIds());
    unawaited(_initCloud());
    _playlistEngine.addListener(_onLocalPlaylistChanged);
    // Silent launch update check (dialog only when an update exists).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(AppUpdateService.checkOnLaunch(context));
      }
    });
    // App-open Unity interstitial (production ads): once per launch,
    // after a short delay so the first frame settles first. Best-effort
    // and silent — a missing/failed ad never blocks anything.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Future.delayed(const Duration(seconds: 3), () {
        if (mounted) UnityAdsService.showAppOpenInterstitial();
      });
    });
  }

  void _buildCloudServices() {
    _apiClient = ApiClient(authHeaders: _cloudSettings.authHeaders);
    _broadcastService = BroadcastService(_apiClient);
    _healthService = SystemHealthService(_broadcastService);
    _cloudMediaService = CloudMediaService(_apiClient, _cloudSettings);
    _rebuildGraphicsService();
  }

  void _rebuildGraphicsService() {
    _graphicsService = GraphicsService(
      baseUrl: AppConfig.apiBaseUrl,
      getAuthHeaders: _cloudSettings.authHeaders,
    );
    _reporterService = ReporterService(
      baseUrl: AppConfig.apiBaseUrl,
      getAuthHeaders: _cloudSettings.authHeaders,
    );
  }

  Future<void> _initCloud() async {
    await _cloudSettings.load();
    _rebuildGraphicsService();
    await _loadCloudPlaylist();
    if (mounted) setState(() {});
  }

  /// Called by Settings after the URL/token change: rebuild the
  /// GraphicsService from the new settings and reload the cloud
  /// playlist.
  Future<void> _applyCloudSettingsChanged() async {
    _rebuildGraphicsService();
    await _loadCloudPlaylist();
    if (mounted) setState(() {});
  }

  Future<void> _loadCloudPlaylist() async {
    if (!AppConfig.isConfigured) {
      _cloudPlaylistIds = [];
      return;
    }
    try {
      _cloudPlaylistIds = await _cloudMediaService.fetchCloudPlaylist();
    } catch (_) {
      // The cloud playlist is display-only; a failed load must never
      // break startup — the dashboard shows the offline state.
      _cloudPlaylistIds = [];
    }
  }

  void _onLocalPlaylistChanged() {
    _cloudSyncDebounce?.cancel();
    _cloudSyncDebounce = Timer(const Duration(seconds: 2), () {
      unawaited(_pushLocalPlaylistToCloud());
    });
  }

  /// Pushes the local playlist's cloud-uploaded videos to the server
  /// (PUT /api/playlist) — only the videos that have a cloud media
  /// id. Videos that were never uploaded are on-device only and are
  /// never claimed to be in the cloud.
  Future<void> _pushLocalPlaylistToCloud() async {
    if (!AppConfig.isConfigured) return;
    final mediaIds = _playlistEngine.queue
        .map((video) => video.cloudMediaId)
        .whereType<String>()
        .where((id) => id.isNotEmpty)
        .toList();
    try {
      await _cloudMediaService.pushCloudPlaylist(mediaIds);
      _cloudPlaylistIds = mediaIds;
      if (mounted) {
        setState(() => _cloudSyncNote = null);
      }
    } catch (e) {
      // 409 while a broadcast is running is expected: the server
      // rejects playlist changes mid-broadcast. Anything else is a
      // real failure. Either way the local playlist is untouched.
      if (mounted) {
        setState(() => _cloudSyncNote = 'Cloud playlist not saved: $e');
      }
    }
  }

  Future<void> _loadIntroPath() async {
    final prefs = await SharedPreferences.getInstance();
    final path = prefs.getString('nigraan_intro_video_path');
    if (!mounted) return;
    setState(() => _introVideoPath = path);
  }

  // Breaking News video picker: select an ACTUAL video from the
  // Media Library (Phase 2). Returns null when nothing is selected.
  Future<NewsVideo?> _selectBreakingVideo() async {
    final videos = await MediaLibraryService().getVideos();

    if (!mounted) return null;

    if (videos.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Media Library is empty — upload a news video first.',
          ),
        ),
      );
      return null;
    }

    return showDialog<NewsVideo>(
      context: context,
      builder: (dialogContext) {
        return SimpleDialog(
          title: const Text('Select Breaking News Video'),
          children: videos.map((video) {
            return SimpleDialogOption(
              onPressed: () => Navigator.pop(dialogContext, video),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Text(
                  '${video.title} (${video.category})',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            );
          }).toList(),
        );
      },
    );
  }

  @override
  void dispose() {
    // Cancel any pending Unity app-open retry timer so no timer
    // outlives the widget tree (test invariant). In production the
    // shell is never disposed, so this changes nothing at runtime.
    UnityAdsService.cancelAppOpenRetry();
    _cloudSyncDebounce?.cancel();
    _playlistEngine.removeListener(_onLocalPlaylistChanged);
    _playlistEngine.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Built in build() so the screens always see the latest intro path
    // and cloud services. State is preserved across rebuilds (same
    // types at fixed indices).
    final List<Widget> pages = [
      DashboardScreen(
        playlistEngine: _playlistEngine,
        selectBreakingVideo: _selectBreakingVideo,
        introVideoPath: _introVideoPath,
        broadcastService: _broadcastService,
        healthService: _healthService,
        graphicsService: _graphicsService,
        reporterService: _reporterService,
        cloudPlaylistCount: _cloudPlaylistIds.length,
        cloudSyncNote: _cloudSyncNote,
      ),
      PlaylistScreen(engine: _playlistEngine),
      BreakingNewsScreen(
        playlistEngine: _playlistEngine,
        selectBreakingVideo: _selectBreakingVideo,
        introVideoPath: _introVideoPath,
        broadcastService: _broadcastService,
        graphicsService: _graphicsService,
        introCloudMediaId: _introCloudMediaId,
      ),
      const MediaLibraryScreen(),
      SettingsScreen(
        cloudSettings: _cloudSettings,
        graphicsService: _graphicsService,
        onCloudSettingsChanged: _applyCloudSettingsChanged,
      ),
    ];

    return Scaffold(
      body: SafeArea(
        child: IndexedStack(
          index: selectedIndex,
          children: pages,
        ),
      ),
      bottomNavigationBar: NavigationBar(
        backgroundColor: const Color(0xFF111827),
        selectedIndex: selectedIndex,
        indicatorColor: redColor.withValues(alpha: 0.18),
        onDestinationSelected: (index) {
          setState(() => selectedIndex = index);
        },
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.dashboard_outlined),
            selectedIcon: Icon(Icons.dashboard, color: redColor),
            label: 'Home',
          ),
          NavigationDestination(
            icon: Icon(Icons.queue_music),
            label: 'Playlist',
          ),
          NavigationDestination(
            icon: Icon(Icons.campaign_outlined),
            label: 'Breaking',
          ),
          NavigationDestination(
            icon: Icon(Icons.video_library_outlined),
            label: 'Library',
          ),
          NavigationDestination(
            icon: Icon(Icons.settings_outlined),
            label: 'Settings',
          ),
        ],
      ),
    );
  }
}

// --------------------------------------------------
// COMMON WIDGETS
// --------------------------------------------------

class ScreenHeader extends StatelessWidget {
  final String title;
  final String subtitle;
  final IconData icon;

  const ScreenHeader({
    super.key,
    required this.title,
    required this.subtitle,
    this.icon = Icons.live_tv,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Container(
          height: 48,
          width: 48,
          decoration: BoxDecoration(
            color: redColor.withValues(alpha: 0.15),
            borderRadius: BorderRadius.circular(14),
          ),
          child: const Icon(
            Icons.live_tv,
            color: redColor,
            size: 27,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 19,
                  fontWeight: FontWeight.bold,
                ),
              ),
              Text(
                subtitle,
                style: const TextStyle(
                  fontSize: 11,
                  color: Colors.white60,
                ),
              ),
            ],
          ),
        ),
        const Icon(Icons.notifications_none, color: Colors.white70),
      ],
    );
  }
}

class SectionTitle extends StatelessWidget {
  final String title;
  final String? action;

  const SectionTitle(this.title, {super.key, this.action});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(
          title,
          style: const TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.bold,
          ),
        ),
        if (action != null)
          Text(
            action!,
            style: const TextStyle(color: redColor, fontSize: 12),
          ),
      ],
    );
  }
}

class StudioCard extends StatelessWidget {
  final Widget child;
  final EdgeInsets padding;

  const StudioCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(15),
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: padding,
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: BorderRadius.circular(17),
        border: Border.all(color: Colors.white.withValues(alpha: 0.06)),
      ),
      child: child,
    );
  }
}

class ActionButton extends StatelessWidget {
  final String title;
  final IconData icon;
  final Color color;

  /// Null = disabled (e.g. while a start/stop request is in flight —
  /// duplicate start/stop requests are never sent).
  final VoidCallback? onPressed;

  const ActionButton({
    super.key,
    required this.title,
    required this.icon,
    required this.color,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 48,
      child: ElevatedButton.icon(
        onPressed: onPressed,
        icon: Icon(icon, size: 19),
        label: Text(
          title,
          style: const TextStyle(fontWeight: FontWeight.bold),
        ),
        style: ElevatedButton.styleFrom(
          backgroundColor: color,
          foregroundColor: Colors.white,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
      ),
    );
  }
}

void showComingSoon(BuildContext context, String feature) {
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      content: Text('$feature اگلے مراحل میں فعال ہوگا۔'),
      backgroundColor: const Color(0xFF263449),
    ),
  );
}

/// What the dashboard shows for the broadcast. The API's `live`
/// means "frames flowing into the server's tee muxer" — it does NOT
/// prove Facebook or YouTube received anything, so `liveVerified`
/// is NEVER assigned from API data: it needs an actual platform-side
/// confirmation (YouTube Live Control Room / Facebook Live Producer),
/// which no endpoint provides yet (TODO). Until then an API `live`
/// is shown as Sending — Connection Unverified.
enum BroadcastDisplayState {
  offline,
  starting,
  connecting,
  sending,
  liveVerified,
  reconnecting,
  error,
  stopping,
}

// --------------------------------------------------
// DASHBOARD
// --------------------------------------------------

class DashboardScreen extends StatefulWidget {
  final PlaylistEngine? playlistEngine;
  final Future<NewsVideo?> Function()? selectBreakingVideo;
  final String? introVideoPath;

  /// Cloud services (Phase 8). Null only when the app was built
  /// without them (never in production) — the tiles then fall back
  /// to the "coming soon" behaviour.
  final BroadcastService? broadcastService;
  final SystemHealthService? healthService;
  final GraphicsService? graphicsService;

  /// Reporter panel service (v1.0.1) — passed to the Graphics
  /// Control screen, which opens the Reporter screen with it.
  final ReporterService? reporterService;

  /// Items currently saved in the cloud playlist (display only).
  final int cloudPlaylistCount;

  /// Last cloud-playlist sync note, if any.
  final String? cloudSyncNote;

  const DashboardScreen({
    super.key,
    this.playlistEngine,
    this.selectBreakingVideo,
    this.introVideoPath,
    this.broadcastService,
    this.healthService,
    this.graphicsService,
    this.reporterService,
    this.cloudPlaylistCount = 0,
    this.cloudSyncNote,
  });

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen> {
  Timer? _pollTimer;

  BroadcastDisplayState _displayState = BroadcastDisplayState.offline;

  /// True when the API reports `live` — shown as "Sending —
  /// Connection Unverified", never as Live Verified (see the enum).
  bool _apiSaysLive = false;

  /// Detail under the state badge (server error text / reconnect note).
  String? _stateDetail;

  /// GO LIVE privacy picker (v1.0.1, contract §4.6): public /
  /// unlisted / private, default public.
  String _privacy = 'public';

  /// The start response's privacy outcome, kept for the session.
  /// [_privacyMessage] is shown verbatim; a Private/Unlisted
  /// badge is shown ONLY when [_privacyApplied] is true — never
  /// claim privacy was applied when it was not.
  String? _privacyMessage;
  bool _privacyApplied = false;

  bool _serverReachable = false;
  String? _healthError;
  bool _busy = false;
  bool _fetchingStatus = false;

  /// From GET /api/broadcast/destinations (name + configured only —
  /// stream keys and publishing URLs never leave the server).
  List<Map<String, dynamic>> _destinations = [];

  int _localVideoCount = 0;
  int _breakingCount = 0;

  @override
  void initState() {
    super.initState();
    _loadLocalCounts();
    _refreshAll();
    _pollTimer = Timer.periodic(
      AppConfig.statusRefreshInterval,
      (_) => _refreshStatus(),
    );
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  Future<void> _loadLocalCounts() async {
    final videos = await MediaLibraryService().getVideos();
    if (!mounted) return;
    setState(() {
      _localVideoCount = videos.length;
      _breakingCount =
          videos.where((v) => v.category == 'Breaking News').length;
    });
  }

  Future<void> _refreshAll() async {
    await _refreshHealth();
    await _refreshStatus();
    await _refreshDestinations();
  }

  Future<void> _refreshHealth() async {
    final health = widget.healthService;
    if (health == null || !AppConfig.isConfigured) {
      if (!mounted) return;
      setState(() {
        _serverReachable = false;
        _healthError = AppConfig.isConfigured
            ? 'Health check unavailable.'
            : 'Cloud server not configured — set the server URL and '
                'token in Settings.';
      });
      return;
    }
    final results = await health.checkAll();
    if (!mounted) return;
    final server = results['server'];
    final ok = server is Map && server['success'] == true;
    setState(() {
      _serverReachable = ok;
      _healthError = ok
          ? null
          : friendlyCloudError(
              server is Map
                  ? (server['error'] ?? 'unknown error')
                  : 'unknown error',
            );
    });
  }

  Future<void> _refreshDestinations() async {
    final service = widget.broadcastService;
    if (service == null || !AppConfig.isConfigured) return;
    try {
      final data = await service.getDestinations();
      if (!mounted) return;
      final destinations = data['destinations'];
      if (destinations is List) {
        setState(() {
          _destinations = destinations
              .map((d) => Map<String, dynamic>.from(d as Map))
              .toList();
        });
      }
    } catch (_) {
      // Destinations are best-effort here — the status poll carries
      // them too, and a failed refresh must never break the screen.
    }
  }

  Future<void> _refreshStatus() async {
    final service = widget.broadcastService;
    if (service == null || !AppConfig.isConfigured || _fetchingStatus) {
      return;
    }
    _fetchingStatus = true;
    try {
      final status = await service.getStatus();
      if (!mounted) return;
      final apiStatus = (status['status'] as String?) ?? 'offline';
      final destinations = status['destinations'];
      setState(() {
        _displayState = _mapApiStatus(apiStatus);
        _apiSaysLive = apiStatus == 'live';
        _stateDetail = apiStatus == 'error'
            ? (status['lastError'] as String?) ?? 'Broadcast failed.'
            : null;
        if (destinations is List) {
          _destinations = destinations
              .map((d) => Map<String, dynamic>.from(d as Map))
              .toList();
        }
      });
    } catch (e) {
      // Network drop: keep the last known state, but say so honestly.
      // A broadcast that was running is now Reconnecting, not Offline.
      if (!mounted) return;
      setState(() {
        if (_displayState != BroadcastDisplayState.offline &&
            _displayState != BroadcastDisplayState.error) {
          _displayState = BroadcastDisplayState.reconnecting;
          _stateDetail = friendlyCloudError(e);
        }
      });
    } finally {
      _fetchingStatus = false;
    }
  }

  BroadcastDisplayState _mapApiStatus(String apiStatus) {
    switch (apiStatus) {
      case 'starting':
        return BroadcastDisplayState.starting;
      case 'sending':
      case 'live':
        // API `live` = frames flowing into the tee muxer only.
        // Shown as Sending — Connection Unverified (see the enum).
        return BroadcastDisplayState.sending;
      case 'error':
        return BroadcastDisplayState.error;
      case 'stopping':
        return BroadcastDisplayState.stopping;
      case 'offline':
      default:
        return BroadcastDisplayState.offline;
    }
  }

  ({String label, Color color}) _statePresentation() {
    switch (_displayState) {
      case BroadcastDisplayState.offline:
        return (label: 'OFFLINE', color: Colors.white54);
      case BroadcastDisplayState.starting:
        return (label: 'STARTING', color: Colors.orangeAccent);
      case BroadcastDisplayState.connecting:
        return (label: 'CONNECTING', color: Colors.orangeAccent);
      case BroadcastDisplayState.sending:
        return (
          label: 'SENDING — CONNECTION UNVERIFIED',
          color: Colors.orangeAccent
        );
      case BroadcastDisplayState.liveVerified:
        return (label: 'LIVE VERIFIED', color: greenColor);
      case BroadcastDisplayState.reconnecting:
        return (label: 'RECONNECTING', color: Colors.orangeAccent);
      case BroadcastDisplayState.error:
        return (label: 'ERROR', color: redColor);
      case BroadcastDisplayState.stopping:
        return (label: 'STOPPING', color: Colors.orangeAccent);
    }
  }

  bool get _isBroadcastRunning =>
      _displayState != BroadcastDisplayState.offline &&
      _displayState != BroadcastDisplayState.error;

  void _requireConfigured() {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text(
          'Cloud server not configured — set the server URL and '
          'token in Settings.',
        ),
      ),
    );
  }

  Future<void> _startBroadcast() async {
    final service = widget.broadcastService;
    if (service == null || _busy) return;
    if (!AppConfig.isConfigured) {
      _requireConfigured();
      return;
    }
    setState(() {
      _busy = true;
      _displayState = BroadcastDisplayState.connecting;
      _stateDetail = null;
    });
    try {
      final result = await service.start(privacy: _privacy);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _displayState =
            _mapApiStatus((result['status'] as String?) ?? 'starting');
        // Privacy outcome (contract §4.6): show the server's
        // message verbatim, kept for the session.
        _privacyMessage = result['privacyMessage'] as String?;
        _privacyApplied = result['privacyApplied'] == true;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            (result['message'] as String?) ?? 'Broadcast starting.',
          ),
        ),
      );
      await _refreshStatus();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _displayState = BroadcastDisplayState.error;
        _stateDetail = friendlyCloudError(e);
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Could not start broadcast: ${friendlyCloudError(e)}',
          ),
        ),
      );
    }
  }

  Future<void> _stopBroadcast() async {
    final service = widget.broadcastService;
    if (service == null || _busy) return;
    if (!AppConfig.isConfigured) {
      _requireConfigured();
      return;
    }
    setState(() {
      _busy = true;
      _displayState = BroadcastDisplayState.stopping;
      _stateDetail = null;
    });
    try {
      final result = await service.stop();
      if (!mounted) return;
      setState(() {
        _busy = false;
        _displayState =
            _mapApiStatus((result['status'] as String?) ?? 'offline');
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            (result['message'] as String?) ?? 'Broadcast stopped.',
          ),
        ),
      );
      await _refreshStatus();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _displayState = BroadcastDisplayState.error;
        _stateDetail = friendlyCloudError(e);
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Could not stop broadcast: ${friendlyCloudError(e)}',
          ),
        ),
      );
    }
  }

  void _openGraphics() {
    final service = widget.graphicsService;
    if (service == null) {
      showComingSoon(context, 'Graphics Studio');
      return;
    }
    if (!AppConfig.isConfigured) {
      _requireConfigured();
      return;
    }
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => GraphicsControlScreen(
          service: service,
          reporterService: widget.reporterService,
        ),
      ),
    );
  }

  Map<String, dynamic>? _destination(String name) {
    for (final destination in _destinations) {
      if (destination['name'] == name) return destination;
    }
    return null;
  }

  String _destinationStatus(String name) {
    final destination = _destination(name);
    if (destination == null) return 'Not configured';
    return destination['configured'] == true
        ? 'Configured'
        : 'Not configured';
  }

  @override
  Widget build(BuildContext context) {
    final state = _statePresentation();
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const ScreenHeader(
            title: 'NIGRAAN TV',
            subtitle: 'PROFESSIONAL BROADCASTING STUDIO',
          ),
          const SizedBox(height: 24),

          // Cloud status
          StudioCard(
            child: Row(
              children: [
                Icon(
                  Icons.cloud_outlined,
                  color: _serverReachable ? greenColor : Colors.orange,
                  size: 30,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('CLOUD BROADCAST SERVER',
                          style: TextStyle(
                              fontWeight: FontWeight.bold, fontSize: 12)),
                      const SizedBox(height: 4),
                      Text(
                        _serverReachable
                            ? 'Connected'
                            : (_healthError ?? 'Not Connected'),
                        style: TextStyle(
                          color: _serverReachable
                              ? greenColor
                              : Colors.orangeAccent,
                          fontSize: 12,
                        ),
                      ),
                      if (widget.cloudSyncNote != null) ...[
                        const SizedBox(height: 4),
                        Text(
                          widget.cloudSyncNote!,
                          style: const TextStyle(
                            color: Colors.orangeAccent,
                            fontSize: 11,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                Icon(
                  Icons.circle,
                  color: _serverReachable ? greenColor : Colors.orange,
                  size: 10,
                ),
              ],
            ),
          ),

          const SizedBox(height: 18),

          // Live screen
          StudioCard(
            padding: const EdgeInsets.all(12),
            child: Column(
              children: [
                Row(
                  children: [
                    const Icon(Icons.monitor, color: redColor),
                    const SizedBox(width: 8),
                    const Text('LIVE BROADCAST MONITOR',
                        style: TextStyle(
                            fontSize: 12, fontWeight: FontWeight.bold)),
                    const Spacer(),
                    IconButton(
                      icon: const Icon(Icons.refresh, size: 18),
                      color: Colors.white70,
                      tooltip: 'Refresh broadcast status',
                      onPressed: _busy ? null : _refreshAll,
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 9, vertical: 4),
                      decoration: BoxDecoration(
                        color: state.color.withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        state.label,
                        style: TextStyle(
                            color: state.color,
                            fontWeight: FontWeight.bold,
                            fontSize: 10),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 15),
                Container(
                  width: double.infinity,
                  height: 155,
                  decoration: BoxDecoration(
                    color: const Color(0xFF05070C),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: const Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.live_tv, size: 48, color: Colors.white24),
                      SizedBox(height: 10),
                      Text('NIGRAAN TV',
                          style: TextStyle(
                              fontWeight: FontWeight.bold,
                              letterSpacing: 3,
                              color: Colors.white70)),
                      SizedBox(height: 5),
                      Text('BROADCAST PREVIEW',
                          style: TextStyle(
                              fontSize: 10, color: Colors.white38)),
                    ],
                  ),
                ),
                if (_stateDetail != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    _stateDetail!,
                    style: const TextStyle(
                      color: Colors.orangeAccent,
                      fontSize: 11,
                    ),
                  ),
                ],
                // Privacy outcome from the last GO LIVE (contract
                // §4.6): the server's message, verbatim. A
                // Private/Unlisted badge appears ONLY when the
                // server confirmed it (privacyApplied == true).
                if (_privacyMessage != null &&
                    _privacyMessage!.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      if (_privacyApplied && _privacy != 'public')
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.amber.withValues(alpha: 0.2),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            _privacy.toUpperCase(),
                            style: const TextStyle(
                              color: Colors.amber,
                              fontWeight: FontWeight.bold,
                              fontSize: 10,
                            ),
                          ),
                        ),
                      if (_privacyApplied && _privacy != 'public')
                        const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _privacyMessage!,
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 11,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
                if (_apiSaysLive) ...[
                  const SizedBox(height: 10),
                  const Text(
                    'Frames are flowing into the server. Confirm on '
                    'YouTube Live Control Room / Facebook Live '
                    'Producer before calling it live.',
                    style: TextStyle(
                      color: Colors.white54,
                      fontSize: 11,
                    ),
                  ),
                ],
                const SizedBox(height: 14),
                // Privacy picker (v1.0.1, contract §4.6): chosen
                // before GO LIVE, sent with the start call.
                Row(
                  children: [
                    const Text(
                      'PRIVACY',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                        color: Colors.white70,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: DropdownButtonFormField<String>(
                        initialValue: _privacy,
                        dropdownColor: const Color(0xFF202A3A),
                        decoration: const InputDecoration(
                          filled: true,
                          fillColor: Color(0xFF202A3A),
                          border: OutlineInputBorder(),
                          contentPadding: EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                        ),
                        items: const [
                          DropdownMenuItem(
                            value: 'public',
                            child: Text('Public'),
                          ),
                          DropdownMenuItem(
                            value: 'unlisted',
                            child: Text('Unlisted'),
                          ),
                          DropdownMenuItem(
                            value: 'private',
                            child: Text('Private'),
                          ),
                        ],
                        onChanged: _busy || _isBroadcastRunning
                            ? null
                            : (value) {
                                if (value != null) {
                                  setState(() => _privacy = value);
                                }
                              },
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: ActionButton(
                        title: 'GO LIVE',
                        icon: Icons.play_arrow,
                        color: greenColor,
                        onPressed:
                            (_busy || _isBroadcastRunning) ? null : _startBroadcast,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: ActionButton(
                        title: 'STOP LIVE',
                        icon: Icons.stop,
                        color: redColor,
                        onPressed:
                            (_busy || !_isBroadcastRunning) ? null : _stopBroadcast,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),

          const SizedBox(height: 20),
          const SectionTitle('PLATFORM CONNECTIONS'),
          const SizedBox(height: 12),

          Row(
            children: [
              Expanded(
                child: platformCard(
                  'Facebook',
                  Icons.facebook,
                  _destinationStatus('facebook'),
                  const Color(0xFF1877F2),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: platformCard(
                  'YouTube',
                  Icons.smart_display,
                  _destinationStatus('youtube'),
                  redColor,
                ),
              ),
            ],
          ),

          const SizedBox(height: 20),
          const SectionTitle('BROADCAST STATISTICS'),
          const SizedBox(height: 12),

          Row(
            children: [
              Expanded(
                child: statCard(
                  'NEWS VIDEOS',
                  '$_localVideoCount',
                  Icons.video_library,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: statCard(
                  'CLOUD PLAYLIST',
                  AppConfig.isConfigured
                      ? '${widget.cloudPlaylistCount}'
                      : '—',
                  Icons.queue_music,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: statCard(
                  'BREAKING NEWS',
                  '$_breakingCount',
                  Icons.campaign,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: statCard('LIVE HOURS', '—', Icons.access_time),
              ),
            ],
          ),

          const SizedBox(height: 22),
          const SectionTitle('BROADCAST CONTROL'),
          const SizedBox(height: 12),

          GridView.count(
            crossAxisCount: 2,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            crossAxisSpacing: 10,
            mainAxisSpacing: 10,
            childAspectRatio: 2.3,
            children: [
              controlTile(
                context,
                'News Playlist',
                Icons.queue_music,
                blueColor,
                onTap: widget.playlistEngine == null
                    ? null
                    : () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => PlaylistScreen(
                              engine: widget.playlistEngine!,
                            ),
                          ),
                        );
                      },
              ),
              controlTile(
                context,
                'Breaking News',
                Icons.campaign,
                redColor,
                onTap: widget.playlistEngine == null ||
                        widget.selectBreakingVideo == null
                    ? null
                    : () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => BreakingNewsScreen(
                              playlistEngine: widget.playlistEngine!,
                              selectBreakingVideo:
                                  widget.selectBreakingVideo!,
                              introVideoPath: widget.introVideoPath,
                            ),
                          ),
                        );
                      },
              ),
              controlTile(
                context,
                'Media Library',
                Icons.video_library,
                greenColor,
                onTap: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const MediaLibraryScreen(),
                    ),
                  );
                },
              ),
              controlTile(
                context,
                'Graphics Studio',
                Icons.auto_awesome,
                Colors.purple,
                onTap: _openGraphics,
              ),
            ],
          ),

          const SizedBox(height: 20),
          const Center(
            child: Text(
              'NIGRAAN TV • AWAM KI AWAAZ',
              style: TextStyle(
                color: Colors.white38,
                letterSpacing: 2,
                fontSize: 10,
              ),
            ),
          ),
          const SizedBox(height: 15),
          // Unity banner (production ads): zero height until the SDK
          // initializes and a banner loads — never an empty band.
          const UnityBannerAdWidget(),
          const SizedBox(height: 15),
        ],
      ),
    );
  }

  Widget platformCard(
      String name, IconData icon, String status, Color color) {
    return StudioCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: color, size: 28),
          const SizedBox(height: 10),
          Text(name, style: const TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 5),
          Text(status,
              style: const TextStyle(color: Colors.white54, fontSize: 11)),
        ],
      ),
    );
  }

  Widget statCard(String title, String value, IconData icon) {
    return StudioCard(
      child: Row(
        children: [
          Icon(icon, color: redColor, size: 25),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(value,
                    style: const TextStyle(
                        fontSize: 21, fontWeight: FontWeight.bold)),
                Text(title,
                    style: const TextStyle(
                        fontSize: 9, color: Colors.white54)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget controlTile(
    BuildContext context,
    String title,
    IconData icon,
    Color color, {
    VoidCallback? onTap,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: onTap ?? () => showComingSoon(context, title),
      child: StudioCard(
        padding: const EdgeInsets.all(12),
        child: Row(
          children: [
            Icon(icon, color: color, size: 25),
            const SizedBox(width: 9),
            Expanded(
              child: Text(
                title,
                style: const TextStyle(
                    fontSize: 11, fontWeight: FontWeight.bold),
              ),
            ),
            const Icon(Icons.arrow_forward_ios,
                size: 12, color: Colors.white38),
          ],
        ),
      ),
    );
  }
}

// --------------------------------------------------
// SETTINGS
// --------------------------------------------------

class SettingsScreen extends StatefulWidget {
  final CloudSettings cloudSettings;
  final GraphicsService graphicsService;
  final Future<void> Function() onCloudSettingsChanged;

  const SettingsScreen({
    super.key,
    required this.cloudSettings,
    required this.graphicsService,
    required this.onCloudSettingsChanged,
  });

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final _urlController = TextEditingController();
  final _tokenController = TextEditingController();

  bool _savingSettings = false;
  String? _settingsMessage;
  bool _settingsError = false;

  @override
  void initState() {
    super.initState();
    _urlController.text = widget.cloudSettings.savedBaseUrl ?? '';
    _tokenController.text = widget.cloudSettings.savedApiToken ?? '';
  }

  @override
  void dispose() {
    _urlController.dispose();
    _tokenController.dispose();
    super.dispose();
  }

  Future<void> _saveCloudSettings() async {
    if (_savingSettings) return;
    setState(() {
      _savingSettings = true;
      _settingsMessage = null;
      _settingsError = false;
    });
    try {
      await widget.cloudSettings.save(
        baseUrl: _urlController.text,
        apiToken: _tokenController.text,
      );
      await widget.onCloudSettingsChanged();
      if (!mounted) return;
      setState(() {
        _savingSettings = false;
        _settingsError = false;
        _settingsMessage = AppConfig.isConfigured
            ? 'Saved — connected to ${AppConfig.apiBaseUrl}.'
            : 'Saved — no server URL set, using the build default.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _savingSettings = false;
        _settingsError = true;
        _settingsMessage = e.toString();
      });
    }
  }

  Future<void> _clearCloudSettings() async {
    await widget.cloudSettings.clear();
    await widget.onCloudSettingsChanged();
    if (!mounted) return;
    setState(() {
      _urlController.text = '';
      _tokenController.text = '';
      _settingsError = false;
      _settingsMessage = 'Saved server settings cleared.';
    });
  }

  void _openGraphics() {
    if (!AppConfig.isConfigured) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Cloud server not configured — set the server URL and '
            'token above first.',
          ),
        ),
      );
      return;
    }
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) =>
            GraphicsControlScreen(service: widget.graphicsService),
      ),
    );
  }

  void _showNote(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  Future<void> _showAbout() async {
    final info = await PackageInfo.fromPlatform();
    if (!mounted) return;
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Nigraan Broadcasting Studio'),
        content: Text(
          'Version ${info.version} (${info.buildNumber})\n'
          'Package ${info.packageName}\n\n'
          'Cloud broadcast control room for Nigraan TV.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const ScreenHeader(
            title: 'Studio Settings',
            subtitle: 'BROADCAST SYSTEM CONFIGURATION',
          ),
          const SizedBox(height: 25),

          // --- Cloud server (Phase 8) ---
          const SectionTitle('CLOUD SERVER'),
          const SizedBox(height: 12),
          StudioCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: _urlController,
                  keyboardType: TextInputType.url,
                  decoration: const InputDecoration(
                    labelText: 'Server URL',
                    hintText: 'https://stream.nigraantv.xyz',
                    helperText:
                        'Leave empty to use the build default. Must '
                        'start with https:// (or http://localhost).',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: _tokenController,
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: 'API Token',
                    helperText:
                        'Shared test token. Individual login + '
                        'short-lived credentials are a TODO.',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 14),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed:
                        _savingSettings ? null : _saveCloudSettings,
                    icon: const Icon(Icons.save),
                    label: Text(
                      _savingSettings ? 'Saving…' : 'Save Server Settings',
                    ),
                  ),
                ),
                if (_settingsMessage != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    _settingsMessage!,
                    style: TextStyle(
                      color: _settingsError
                          ? Colors.redAccent
                          : greenColor,
                      fontSize: 12,
                    ),
                  ),
                ],
                const SizedBox(height: 6),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: _clearCloudSettings,
                    child: const Text('Clear saved server settings'),
                  ),
                ),
                Text(
                  'Effective server: '
                  '${AppConfig.isConfigured ? AppConfig.apiBaseUrl : 'not configured'}',
                  style: const TextStyle(
                    color: Colors.white54,
                    fontSize: 11,
                  ),
                ),
              ],
            ),
          ),

          const SizedBox(height: 20),
          const SectionTitle('STUDIO'),
          const SizedBox(height: 12),

          settingTile(
            Icons.facebook,
            'Facebook Connection',
            'Connect your Facebook Page',
            onTap: () => _showNote(
              'Facebook publishing is configured on the server — '
              'stream keys live in the server .env, never in the app.',
            ),
          ),
          settingTile(
            Icons.smart_display,
            'YouTube Connection',
            'Connect your YouTube Channel',
            onTap: () => _showNote(
              'YouTube publishing is configured on the server — '
              'stream keys live in the server .env, never in the app.',
            ),
          ),
          settingTile(
            Icons.graphic_eq,
            'Graphics Settings',
            'Configure news graphics',
            onTap: _openGraphics,
          ),
          settingTile(
            Icons.system_update,
            'Check for Updates',
            'Check for a newer version of this app',
            onTap: () => AppUpdateService.checkManually(context),
          ),
          settingTile(
            Icons.person,
            'User Management',
            'Admin, Editors and Reporters',
            onTap: () => _showNote(
              'Individual accounts and roles are not available yet — '
              'TODO (single shared token for now).',
            ),
          ),
          settingTile(
            Icons.security,
            'Security',
            'Account and access settings',
            onTap: () => _showNote(
              'Individual accounts and roles are not available yet — '
              'TODO (single shared token for now).',
            ),
          ),
          settingTile(
            Icons.history,
            'Broadcast History',
            'View previous broadcast records',
            onTap: () => _showNote('No broadcast history is stored yet.'),
          ),
          settingTile(
            Icons.info_outline,
            'About Application',
            'Nigraan Broadcasting Studio',
            onTap: _showAbout,
          ),
          const SizedBox(height: 20),
          const Center(
            child: Text(
              'NIGRAAN BROADCASTING STUDIO\nVersion 1.0.1',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white38, fontSize: 11),
            ),
          ),
        ],
      ),
    );
  }
}

// --------------------------------------------------
// COMMON SETTINGS TILE
// --------------------------------------------------

// Phase 1 defect fixed (Phase 8): the ListTile used to sit directly
// inside a coloured Container, which trips a framework assertion in
// debug builds. The tile now has its own Material (same colour +
// radius), so the Settings screen renders in debug builds too.
Widget settingTile(
  IconData icon,
  String title,
  String subtitle, {
  VoidCallback? onTap,
}) {
  return Container(
    margin: const EdgeInsets.only(bottom: 10),
    decoration: BoxDecoration(
      color: cardColor,
      borderRadius: BorderRadius.circular(13),
    ),
    child: Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(13),
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        leading: Icon(icon, color: redColor),
        title: Text(title,
            style: const TextStyle(
                fontWeight: FontWeight.bold, fontSize: 13)),
        subtitle: Text(subtitle,
            style: const TextStyle(color: Colors.white54, fontSize: 11)),
        trailing: const Icon(Icons.arrow_forward_ios,
            size: 14, color: Colors.white38),
        onTap: onTap,
      ),
    ),
  );
}
