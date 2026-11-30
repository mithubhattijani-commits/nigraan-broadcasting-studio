import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'engines/playlist_engine.dart';
import 'models/news_video.dart';
import 'screens/breaking_news_screen.dart';
import 'screens/media_library_screen.dart';
import 'screens/playlist_screen.dart';
import 'services/media_library_service.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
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

  @override
  void initState() {
    super.initState();
    _playlistEngine.initialize();
    _loadIntroPath();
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
    _playlistEngine.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Built in build() so the screens always see the latest intro path.
    // State is preserved across rebuilds (same types at fixed indices).
    final List<Widget> pages = [
      DashboardScreen(
        playlistEngine: _playlistEngine,
        selectBreakingVideo: _selectBreakingVideo,
        introVideoPath: _introVideoPath,
      ),
      PlaylistScreen(engine: _playlistEngine),
      BreakingNewsScreen(
        playlistEngine: _playlistEngine,
        selectBreakingVideo: _selectBreakingVideo,
        introVideoPath: _introVideoPath,
      ),
      const MediaLibraryScreen(),
      const SettingsScreen(),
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
  final VoidCallback onPressed;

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

// --------------------------------------------------
// DASHBOARD
// --------------------------------------------------

class DashboardScreen extends StatelessWidget {
  final PlaylistEngine? playlistEngine;
  final Future<NewsVideo?> Function()? selectBreakingVideo;
  final String? introVideoPath;

  const DashboardScreen({
    super.key,
    this.playlistEngine,
    this.selectBreakingVideo,
    this.introVideoPath,
  });

  @override
  Widget build(BuildContext context) {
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
          const StudioCard(
            child: Row(
              children: [
                Icon(Icons.cloud_outlined,
                    color: greenColor, size: 30),
                SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('CLOUD BROADCAST SERVER',
                          style: TextStyle(
                              fontWeight: FontWeight.bold, fontSize: 12)),
                      SizedBox(height: 4),
                      Text('Not Connected',
                          style: TextStyle(
                              color: Colors.orangeAccent, fontSize: 12)),
                    ],
                  ),
                ),
                Icon(Icons.circle, color: Colors.orange, size: 10),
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
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 9, vertical: 4),
                      decoration: BoxDecoration(
                        color: redColor.withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: const Text(
                        'OFFLINE',
                        style: TextStyle(
                            color: redColor,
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
                const SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(
                      child: ActionButton(
                        title: 'GO LIVE',
                        icon: Icons.play_arrow,
                        color: greenColor,
                        onPressed: () =>
                            showComingSoon(context, 'Cloud Live'),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: ActionButton(
                        title: 'STOP LIVE',
                        icon: Icons.stop,
                        color: redColor,
                        onPressed: () =>
                            showComingSoon(context, 'Stop Live'),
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
                  'Disconnected',
                  const Color(0xFF1877F2),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: platformCard(
                  'YouTube',
                  Icons.smart_display,
                  'Disconnected',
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
                child: statCard('NEWS VIDEOS', '0', Icons.video_library),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: statCard('PLAYLISTS', '0', Icons.queue_music),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: statCard('BREAKING NEWS', '0', Icons.campaign),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: statCard('LIVE HOURS', '0', Icons.access_time),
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
                onTap: playlistEngine == null
                    ? null
                    : () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => PlaylistScreen(
                              engine: playlistEngine!,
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
                onTap: playlistEngine == null ||
                        selectBreakingVideo == null
                    ? null
                    : () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => BreakingNewsScreen(
                              playlistEngine: playlistEngine!,
                              selectBreakingVideo: selectBreakingVideo!,
                              introVideoPath: introVideoPath,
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
              controlTile(context, 'Graphics Studio',
                  Icons.auto_awesome, Colors.purple),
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

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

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
          settingTile(Icons.facebook, 'Facebook Connection',
              'Connect your Facebook Page'),
          settingTile(Icons.smart_display, 'YouTube Connection',
              'Connect your YouTube Channel'),
          settingTile(Icons.cloud, 'Cloud Server',
              'Configure broadcasting server'),
          settingTile(Icons.graphic_eq, 'Graphics Settings',
              'Configure news graphics'),
          settingTile(Icons.person, 'User Management',
              'Admin, Editors and Reporters'),
          settingTile(Icons.security, 'Security',
              'Account and access settings'),
          settingTile(Icons.history, 'Broadcast History',
              'View previous broadcast records'),
          settingTile(Icons.info_outline, 'About Application',
              'Nigraan Broadcasting Studio'),
          const SizedBox(height: 20),
          const Center(
            child: Text(
              'NIGRAAN BROADCASTING STUDIO\nVersion 1.0.0',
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

Widget settingTile(IconData icon, String title, String subtitle) {
  return Container(
    margin: const EdgeInsets.only(bottom: 10),
    decoration: BoxDecoration(
      color: cardColor,
      borderRadius: BorderRadius.circular(13),
    ),
    child: ListTile(
      leading: Icon(icon, color: redColor),
      title: Text(title,
          style: const TextStyle(
              fontWeight: FontWeight.bold, fontSize: 13)),
      subtitle: Text(subtitle,
          style: const TextStyle(color: Colors.white54, fontSize: 11)),
      trailing: const Icon(Icons.arrow_forward_ios,
          size: 14, color: Colors.white38),
      onTap: () {},
    ),
  );
}
