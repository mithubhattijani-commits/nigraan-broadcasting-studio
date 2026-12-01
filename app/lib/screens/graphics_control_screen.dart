import 'package:flutter/material.dart';
import '../services/cloud_error.dart';
import '../services/graphics_service.dart';
import '../services/reporter_service.dart';
import 'reporter_screen.dart';

class GraphicsControlScreen extends StatefulWidget {
  final GraphicsService service;

  /// Reporter panel service (v1.0.1). Null = reporter entry hidden
  /// (the Graphics screen itself never grows a second copy of the
  /// reporter fields — the Reporter screen owns them).
  final ReporterService? reporterService;

  const GraphicsControlScreen({
    super.key,
    required this.service,
    this.reporterService,
  });

  @override
  State<GraphicsControlScreen> createState() =>
      _GraphicsControlScreenState();
}

class _GraphicsControlScreenState
    extends State<GraphicsControlScreen> {
  final tickerController = TextEditingController();
  final breakingController = TextEditingController();
  final reporterController = TextEditingController();
  final locationController = TextEditingController();

  bool loading = true;
  bool saving = false;
  String? errorMessage;

  @override
  void initState() {
    super.initState();
    loadSettings();
  }

  Future<void> loadSettings() async {
    try {
      final data = await widget.service.getGraphics();

      if (!mounted) return;

      // The server's `reporter` is EITHER the legacy name string
      // OR the v1.0.1 reporter-settings object (audit 1.6):
      // assigning the object to a String field throws and blanks
      // the whole screen. Type-check first; from the object, use
      // its `name` (and `location` when the top-level one is empty).
      final reporter = data['reporter'];
      final reporterName = reporter is String
          ? reporter
          : reporter is Map
              ? (reporter['name']?.toString() ?? '')
              : '';
      final reporterLocation = reporter is Map
          ? (reporter['location']?.toString() ?? '')
          : '';
      tickerController.text = data['ticker']?.toString() ?? '';
      breakingController.text = data['breaking']?.toString() ?? '';
      reporterController.text = reporterName;
      final location = data['location']?.toString() ?? '';
      locationController.text =
          location.isNotEmpty ? location : reporterLocation;

      setState(() {
        loading = false;
        errorMessage = null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        loading = false;
        errorMessage = friendlyCloudError(error);
      });
    }
  }

  Future<void> saveSettings() async {
    setState(() {
      saving = true;
      errorMessage = null;
    });

    try {
      await widget.service.saveGraphics(
        ticker: tickerController.text,
        breaking: breakingController.text,
        reporter: reporterController.text,
        location: locationController.text,
      );

      if (!mounted) return;

      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Graphics settings saved successfully.'),
        ),
      );
    } catch (error) {
      if (!mounted) return;
      setState(() {
        errorMessage = friendlyCloudError(error);
      });
    } finally {
      if (mounted) {
        setState(() => saving = false);
      }
    }
  }

  Widget buildField(
    String title,
    TextEditingController controller, {
    int lines = 1,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: TextField(
        controller: controller,
        maxLines: lines,
        decoration: InputDecoration(
          labelText: title,
          border: const OutlineInputBorder(),
        ),
      ),
    );
  }

  @override
  void dispose() {
    tickerController.dispose();
    breakingController.dispose();
    reporterController.dispose();
    locationController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Professional News Graphics'),
      ),
      body: loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                const Text(
                  'Nigraan TV Graphics Control',
                  style: TextStyle(
                    fontSize: 21,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 20),

                buildField('Urdu News Ticker', tickerController),
                buildField(
                  'Breaking News Headline',
                  breakingController,
                  lines: 2,
                ),
                buildField('Reporter Name', reporterController),
                buildField('Reporter Location', locationController),

                if (errorMessage != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Text(
                      errorMessage!,
                      style: const TextStyle(color: Colors.red),
                    ),
                  ),

                FilledButton.icon(
                  onPressed: saving ? null : saveSettings,
                  icon: const Icon(Icons.save),
                  label: Text(
                    saving ? 'Saving...' : 'Save Graphics',
                  ),
                ),

                const SizedBox(height: 12),

                OutlinedButton.icon(
                  onPressed: loadSettings,
                  icon: const Icon(Icons.refresh),
                  label: const Text('Refresh Settings'),
                ),

                // Reporter panel (v1.0.1) — its own screen; this
                // screen keeps only the legacy ticker/breaking/
                // reporter/location text fields.
                if (widget.reporterService != null) ...[
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => ReporterScreen(
                            service: widget.reporterService!,
                          ),
                        ),
                      );
                    },
                    icon: const Icon(Icons.person),
                    label: const Text('Reporter photo & settings'),
                  ),
                ],
              ],
            ),
    );
  }
}
