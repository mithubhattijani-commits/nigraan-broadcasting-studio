// Shared Phase 1 placeholder body.
// Used by every screen until ChatGPT supplies the real Phase 1 code.
import 'package:flutter/material.dart';

class PlaceholderScreen extends StatelessWidget {
  const PlaceholderScreen({
    super.key,
    required this.title,
    required this.phase,
    required this.sections,
  });

  final String title;
  final String phase;
  final List<String> sections;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: Theme.of(context).textTheme.headlineSmall),
              const SizedBox(height: 8),
              Text(phase, style: Theme.of(context).textTheme.bodyMedium),
              const SizedBox(height: 16),
              for (final section in sections)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Text('• $section'),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
