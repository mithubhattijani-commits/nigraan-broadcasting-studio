/// Reporter panel (v1.0.1) — the cloud Graphics Control's
/// reporter block: photo, name, background (AI remove / replace /
/// manual chroma key), name font, and position/size.
///
/// Adapted from Jaani's News Maker reporter section
/// (`news_maker_screen.dart` Point #43 + the reporter panel):
/// the same controls, but this reporter is a CLOUD graphics
/// control, not a video editor — there is no project, no timeline
/// and no Teleprompter here. The finished photo is uploaded to
/// POST /api/graphics/reporter/photo and the settings are saved
/// with PUT /api/graphics (`reporter` object, contract §2).
///
/// Photo + name ribbon are ONE block in the preview: drag moves
/// them together, the corner handle resizes them together, and
/// Hide/Show + Reset act on the whole block.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../models/reporter_settings.dart';
import '../news/element_override.dart';
import '../news/reporter_overlay.dart';
import '../services/cloud_error.dart';
import '../services/logo_key_service.dart';
import '../services/reporter_service.dart';

/// The 5 Jaani BG-replace colours (black / white / navy / green /
/// dark-red).
const List<(String label, int argb)> kReporterReplaceColors = [
  ('Black', 0xFF000000),
  ('White', 0xFFFFFFFF),
  ('Navy', 0xFF0A1E46),
  ('Green', 0xFF00B140),
  ('Dark red', 0xFF7A0C0C),
];

/// Name-font options (Jaani `UrduFonts` ids — the server stores
/// the id; it renders the plate with its own font regardless).
const List<(String id, String label)> kReporterFonts = [
  ('jameel_kasheeda', 'Jameel Noori Nastaleeq'),
  ('noto_nastaliq_urdu', 'Noto Nastaliq Urdu'),
  ('gulzar', 'Gulzar'),
  ('noto_naskh_arabic', 'Noto Naskh Arabic'),
];

/// Chroma-key swatch presets (common screen colours).
const List<int> kChromaSwatches = [
  0xFF00B140,
  0xFF00FF00,
  0xFF0000FF,
  0xFFFFFFFF,
  0xFF000000,
  0xFFFF0000,
  0xFFFFFF00,
  0xFF00FFFF,
];

class ReporterScreen extends StatefulWidget {
  const ReporterScreen({super.key, required this.service});

  final ReporterService service;

  @override
  State<ReporterScreen> createState() => _ReporterScreenState();
}

class _ReporterScreenState extends State<ReporterScreen> {
  final _nameController = TextEditingController();
  final _locationController = TextEditingController();
  final _hexController = TextEditingController();

  ReporterSettings _settings = ReporterSettings.defaults;
  ElementOverride _override = ElementOverride.identity;

  bool _loading = true;
  bool _busy = false;
  bool _photoConfigured = false;
  String? _status;
  String? _error;

  /// Working photo on this device (picked / cutout / keyed copy).
  /// Null = no local photo yet (the server may still have one).
  String? _localPhotoPath;

  /// Un-keyed source kept for Remove key / undo (Jaani
  /// `reporterKeySourcePath` — on-device only, never synced).
  String? _keySourcePath;

  // Manual chroma-key state (Jaani Point #43).
  int? _keyColor;
  double _tolerance = 0.30;
  bool _eyedropperArmed = false;
  int _pickerColor = 0xFF00B140;
  double _hue = 120;

  // Preview selection.
  bool _selected = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final loaded = await widget.service.loadReporterSettings();
      if (!mounted) return;
      final settings = loaded.settings;
      final offset = ReporterSettings.toJaaniOffset(
        settings.positionX,
        settings.positionY,
      );
      setState(() {
        _settings = settings;
        _photoConfigured = loaded.photoConfigured;
        _nameController.text = settings.name;
        _locationController.text = settings.location;
        _keyColor = settings.keyColor;
        _tolerance = settings.keyTolerance;
        _override = ElementOverride(
          dx: offset.dx,
          dy: offset.dy,
          // v1.0.2 (audit 1.10): no clamp here — the model range
          // is 0.2–4.0 and clamping to 0.5–2.0 silently lost a
          // saved scale (e.g. 3.0) on the next save.
          scale: settings.scale,
          hidden: settings.hidden,
        );
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = friendlyCloudError(e);
      });
    }
  }

  void _setBusy(bool value, {String? status}) {
    if (!mounted) return;
    setState(() {
      _busy = value;
      if (status != null) _status = status;
      if (value) _error = null;
    });
  }

  void _fail(Object e) {
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = friendlyCloudError(e);
    });
  }

  ReporterSettings get _currentSettings {
    final pos = ReporterSettings.fromJaaniOffset(_override);
    return _settings.copyWith(
      name: _nameController.text,
      location: _locationController.text,
      positionX: pos.x,
      positionY: pos.y,
      scale: _override.scale,
      hidden: _override.hidden,
      keyColor: _keyColor,
      clearKeyColor: _keyColor == null,
      keyTolerance: _tolerance,
    );
  }

  // ------------------------------------------------------------------
  // Photo
  // ------------------------------------------------------------------

  Future<void> _pickPhoto() async {
    _setBusy(true, status: 'Picking photo…');
    try {
      final path = await widget.service.pickPhoto();
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = null;
        if (path != null) {
          _localPhotoPath = path;
          _keySourcePath = null;
          _keyColor = null;
          _settings = _settings.copyWith(
            bgMode: 'none',
            bgRemoved: false,
            clearReplaceColor: true,
            clearKeyColor: true,
          );
        }
      });
    } catch (e) {
      _fail(e);
    }
  }

  Future<void> _removeLocalPhoto() async {
    setState(() {
      _localPhotoPath = null;
      _keySourcePath = null;
      _keyColor = null;
      _settings = _settings.copyWith(
        bgMode: 'none',
        bgRemoved: false,
        clearReplaceColor: true,
        clearKeyColor: true,
      );
    });
  }

  Future<void> _removeServerPhoto() async {
    _setBusy(true, status: 'Removing server photo…');
    try {
      await widget.service.deleteReporterPhoto();
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = 'Reporter photo removed from the server.';
        _photoConfigured = false;
        _settings = _settings.copyWith(clearPhoto: true);
      });
    } catch (e) {
      _fail(e);
    }
  }

  // ------------------------------------------------------------------
  // Background: AI remove / replace
  // ------------------------------------------------------------------

  Future<void> _bgRemove() async {
    final photo = _localPhotoPath;
    if (photo == null) {
      setState(() => _error = 'Pick a photo first.');
      return;
    }
    _setBusy(true, status: 'Removing background…');
    try {
      final cutout = await reporterRemoveBackground(
        photo,
        onProgress: (p) {
          if (mounted) {
            setState(() => _status =
                'Downloading the AI model — ${(p * 100).round()}%…');
          }
        },
        onDownloadComplete: () {
          if (mounted) {
            setState(() => _status = 'Background is being removed…');
          }
        },
      );
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = 'Background removed.';
        _localPhotoPath = cutout;
        _settings = _settings.copyWith(
          bgMode: 'remove',
          bgRemoved: true,
          clearReplaceColor: true,
          clearKeyColor: true,
        );
        _keyColor = null;
      });
    } catch (e) {
      _fail(e);
    }
  }

  Future<void> _bgReplace({int? colorArgb, String? bgImagePath}) async {
    final photo = _localPhotoPath;
    if (photo == null) {
      setState(() => _error = 'Pick a photo first.');
      return;
    }
    _setBusy(true, status: 'Changing the background…');
    try {
      final out = await reporterReplaceBackground(
        photo,
        colorArgb: colorArgb,
        bgImagePath: bgImagePath,
        onProgress: (p) {
          if (mounted) {
            setState(() => _status =
                'Downloading the AI model — ${(p * 100).round()}%…');
          }
        },
        onDownloadComplete: () {
          if (mounted) {
            setState(() => _status = 'Changing the background…');
          }
        },
      );
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = 'Background replaced.';
        _localPhotoPath = out;
        _settings = _settings.copyWith(
          bgMode: 'replace',
          bgRemoved: false,
          replaceColor: colorArgb != null
              ? LogoKeyService.displayHex(colorArgb)
              : null,
          clearReplaceColor: colorArgb == null,
          clearKeyColor: true,
        );
        _keyColor = null;
      });
    } catch (e) {
      _fail(e);
    }
  }

  Future<void> _bgReplaceWithPhoto() async {
    final path = await widget.service.pickPhoto();
    if (path == null) return;
    await _bgReplace(bgImagePath: path);
  }

  // ------------------------------------------------------------------
  // Background: manual chroma key
  // ------------------------------------------------------------------

  Future<void> _autoKey() async {
    final photo = _localPhotoPath;
    if (photo == null) {
      setState(() => _error = 'Pick a photo first.');
      return;
    }
    _setBusy(true, status: 'Detecting background colour…');
    try {
      final color = await widget.service.detectBackgroundColor(photo);
      if (!mounted) return;
      setState(() {
        _busy = false;
        if (color == null) {
          _error = 'No solid background detected — pick a colour.';
        } else {
          _keyColor = color;
          _pickerColor = color;
          _hexController.text = LogoKeyService.displayHex(color);
          _status =
              'Detected ${LogoKeyService.displayHex(color)} — tap Apply key.';
        }
      });
    } catch (e) {
      _fail(e);
    }
  }

  void _armEyedropper() {
    setState(() {
      _eyedropperArmed = !_eyedropperArmed;
      _status = _eyedropperArmed ? 'Tap the photo to pick a colour…' : null;
    });
  }

  Future<void> _pickFromPhoto(Offset fraction) async {
    final photo = _localPhotoPath;
    if (photo == null) return;
    final color = await LogoKeyService.sampleImagePixel(
      File(photo),
      fraction.dx,
      fraction.dy,
    );
    if (!mounted || color == null) return;
    setState(() {
      _keyColor = color;
      _pickerColor = color;
      _eyedropperArmed = false;
      _hexController.text = LogoKeyService.displayHex(color);
      _status =
          'Picked ${LogoKeyService.displayHex(color)} — tap Apply key.';
    });
  }

  Future<void> _applyKey() async {
    final photo = _localPhotoPath;
    final key = _keyColor;
    if (photo == null || key == null) {
      setState(() => _error = 'Pick a key colour first.');
      return;
    }
    _setBusy(true, status: 'Keying out the background…');
    try {
      final keyed = await widget.service.chromaKeyPhoto(
        photo,
        keyArgb: key,
        tolerance: _tolerance,
      );
      if (!mounted) return;
      setState(() {
        _busy = false;
        if (keyed == null) {
          _error = 'Keying failed — try another colour.';
        } else {
          _keySourcePath = photo;
          _localPhotoPath = keyed;
          _status = 'Background keyed out.';
          _settings = _settings.copyWith(
            bgMode: 'chroma',
            bgRemoved: false,
            clearReplaceColor: true,
            keyColor: key,
            keyTolerance: _tolerance,
          );
        }
      });
    } catch (e) {
      _fail(e);
    }
  }

  void _removeKey() {
    if (_keySourcePath == null) return;
    setState(() {
      _localPhotoPath = _keySourcePath;
      _keySourcePath = null;
      _keyColor = null;
      _settings = _settings.copyWith(
        bgMode: 'none',
        clearKeyColor: true,
      );
      _status = 'Key removed — original photo restored.';
    });
  }

  void _applyHue(double hue) {
    final color = HSVColor.fromAHSV(1.0, hue, 0.9, 0.9).toColor();
    setState(() {
      _hue = hue;
      _pickerColor = color.toARGB32();
      _keyColor = color.toARGB32();
      _hexController.text =
          LogoKeyService.displayHex(color.toARGB32());
    });
  }

  void _applyHex(String hex) {
    final cleaned = hex.replaceAll('#', '').trim();
    if (cleaned.length != 6) return;
    final value = int.tryParse(cleaned, radix: 16);
    if (value == null) return;
    final argb = 0xFF000000 | value;
    setState(() {
      _pickerColor = argb;
      _keyColor = argb;
    });
  }

  // ------------------------------------------------------------------
  // Upload + save
  // ------------------------------------------------------------------

  Future<void> _uploadAndSave() async {
    _setBusy(true, status: 'Saving reporter…');
    try {
      var settings = _currentSettings;
      final photo = _localPhotoPath;
      if (photo != null) {
        setState(() => _status = 'Uploading photo…');
        final meta = await widget.service.uploadPhoto(
          File(photo),
          name: settings.name,
        );
        settings = settings.copyWith(photo: meta);
        _photoConfigured = true;
      }
      await widget.service.saveReporterSettings(settings);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _settings = settings;
        // Audit 1.20: say only what was proven — the PUT stored
        // the settings on the server, not that the live stream is
        // already using them.
        _status = 'Reporter saved to the server.';
      });
    } catch (e) {
      _fail(e);
    }
  }

  // ------------------------------------------------------------------
  // Preview geometry (1280×720 reference, contract §1.6 rule 3)
  // ------------------------------------------------------------------

  ({Rect photo, Rect plate}) _blockRects(Size preview) {
    final scale = _override.scale;
    final sx = preview.width / 1280;
    final sy = preview.height / 720;
    final pos = ReporterSettings.fromJaaniOffset(_override);
    final photoW = 232 * scale * sx;
    final photoH = 251 * scale * sy;
    final plateH = 42 * scale * sy;
    final left = pos.x * preview.width;
    final top = pos.y * preview.height;
    return (
      photo: Rect.fromLTWH(left, top, photoW, photoH),
      plate: Rect.fromLTWH(left, top + photoH, photoW, plateH),
    );
  }

  void _dragBlock(Offset delta, Size preview) {
    final pos = ReporterSettings.fromJaaniOffset(_override);
    final nx = (pos.x + delta.dx / preview.width)
        .clamp(0.0, 1.0);
    final ny = (pos.y + delta.dy / preview.height)
        .clamp(0.0, 1.0);
    final offset = ReporterSettings.toJaaniOffset(nx, ny);
    setState(() {
      _override = _override.copyWith(dx: offset.dx, dy: offset.dy);
    });
  }

  void _resizeBlock(Offset delta, Size preview) {
    final scale = (_override.scale + delta.dx / preview.width * 2)
        .clamp(0.2, 4.0);
    setState(() {
      _override = _override.copyWith(scale: scale);
    });
  }

  @override
  void dispose() {
    _nameController.dispose();
    _locationController.dispose();
    _hexController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Reporter')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                _previewCard(),
                const SizedBox(height: 16),
                _section('Photo', [
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: _busy ? null : _pickPhoto,
                          icon: const Icon(Icons.photo),
                          label: Text(
                            _localPhotoPath == null
                                ? 'Attach photo'
                                : 'Change photo',
                          ),
                        ),
                      ),
                      if (_localPhotoPath != null) ...[
                        const SizedBox(width: 8),
                        OutlinedButton.icon(
                          onPressed: _busy ? null : _removeLocalPhoto,
                          icon: const Icon(Icons.delete_outline),
                          label: const Text('Remove'),
                        ),
                      ],
                    ],
                  ),
                  if (_photoConfigured) ...[
                    const SizedBox(height: 8),
                    OutlinedButton.icon(
                      onPressed: _busy ? null : _removeServerPhoto,
                      icon: const Icon(Icons.cloud_off),
                      label: const Text('Remove photo from server'),
                    ),
                  ],
                  if (_settings.bgRemoved)
                    const Padding(
                      padding: EdgeInsets.only(top: 8),
                      child: Text(
                        'Background removed (AI cutout).',
                        style: TextStyle(color: Colors.greenAccent),
                      ),
                    ),
                ]),
                _section('Name & location', [
                  TextField(
                    controller: _nameController,
                    decoration: const InputDecoration(
                      labelText: 'Reporter name',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _locationController,
                    decoration: const InputDecoration(
                      labelText: 'Location',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String>(
                    // v1.0.2 (audit 1.9): an unknown font id from
                    // the server falls back to the default — the
                    // dropdown throws when its value is not among
                    // the items. fromJson already falls back; this
                    // is belt and braces.
                    initialValue: kReporterFontIds.contains(
                      _settings.fontId,
                    )
                        ? _settings.fontId
                        : kReporterDefaultFontId,
                    dropdownColor: const Color(0xFF202A3A),
                    decoration: const InputDecoration(
                      labelText: 'Name font',
                      border: OutlineInputBorder(),
                    ),
                    items: kReporterFonts
                        .map((f) => DropdownMenuItem(
                              value: f.$1,
                              child: Text(f.$2),
                            ))
                        .toList(),
                    onChanged: (value) {
                      if (value == null) return;
                      setState(() {
                        _settings =
                            _settings.copyWith(fontId: value);
                      });
                    },
                  ),
                  SwitchListTile(
                    title: const Text('Show name plate'),
                    value: _settings.showName,
                    onChanged: (value) {
                      setState(() {
                        _settings =
                            _settings.copyWith(showName: value);
                      });
                    },
                  ),
                ]),
                _section('Background — AI', [
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          onPressed:
                              _busy || _localPhotoPath == null
                                  ? null
                                  : _bgRemove,
                          icon: const Icon(Icons.auto_fix_high),
                          label: const Text('Remove background'),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  const Text('Replace background with:'),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    children: kReporterReplaceColors.map((c) {
                      return ChoiceChip(
                        label: Text(c.$1),
                        avatar: CircleAvatar(
                          backgroundColor: Color(c.$2),
                          radius: 8,
                        ),
                        selected: _settings.replaceColor ==
                            LogoKeyService.displayHex(c.$2),
                        onSelected: (_) {
                          if (!_busy) _bgReplace(colorArgb: c.$2);
                        },
                      );
                    }).toList(),
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    onPressed:
                        _busy || _localPhotoPath == null
                            ? null
                            : _bgReplaceWithPhoto,
                    icon: const Icon(Icons.image),
                    label: const Text('Replace with photo'),
                  ),
                ]),
                _section('Background — manual chroma key', [
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: _busy ? null : _autoKey,
                          icon: const Icon(Icons.auto_awesome),
                          label: const Text('Auto key'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: _busy ? null : _armEyedropper,
                          icon: const Icon(Icons.colorize),
                          label: Text(
                            _eyedropperArmed
                                ? 'Tap the photo…'
                                : 'Pick colour',
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      // 120 px eyedropper box: the picked colour.
                      Container(
                        width: 120,
                        height: 120,
                        decoration: BoxDecoration(
                          color: Color(_pickerColor),
                          border: Border.all(color: Colors.white54),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        alignment: Alignment.center,
                        child: Text(
                          LogoKeyService.displayHex(_pickerColor),
                          style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                            shadows: [
                              Shadow(color: Colors.black, blurRadius: 4),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          children: [
                            TextField(
                              controller: _hexController,
                              decoration: const InputDecoration(
                                labelText: 'Hex (#RRGGBB)',
                                border: OutlineInputBorder(),
                              ),
                              onSubmitted: _applyHex,
                            ),
                            const SizedBox(height: 8),
                            Slider(
                              value: _hue,
                              min: 0,
                              max: 360,
                              divisions: 36,
                              label: 'Hue ${_hue.round()}°',
                              onChanged: _applyHue,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 6,
                    children: kChromaSwatches.map((c) {
                      return GestureDetector(
                        onTap: () {
                          setState(() {
                            _pickerColor = c;
                            _keyColor = c;
                            _hexController.text =
                                LogoKeyService.displayHex(c);
                          });
                        },
                        child: Container(
                          width: 32,
                          height: 32,
                          decoration: BoxDecoration(
                            color: Color(c),
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: _keyColor == c
                                  ? Colors.white
                                  : Colors.white24,
                              width: _keyColor == c ? 2 : 1,
                            ),
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      const Text('Tolerance'),
                      Expanded(
                        child: Slider(
                          value: _tolerance,
                          min: 0.05,
                          max: 0.60,
                          divisions: 55,
                          label: '${(_tolerance * 100).round()}%',
                          onChanged: (v) {
                            setState(() => _tolerance = v);
                          },
                        ),
                      ),
                      Text('${(_tolerance * 100).round()}%'),
                    ],
                  ),
                  if (_keyColor != null)
                    Text(
                      'Keyed colour '
                      '${LogoKeyService.displayHex(_keyColor!)}',
                      style: const TextStyle(color: Colors.white70),
                    ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: _busy || _keyColor == null
                              ? null
                              : _applyKey,
                          icon: const Icon(Icons.check),
                          label: const Text('Apply key'),
                        ),
                      ),
                      if (_keySourcePath != null) ...[
                        const SizedBox(width: 8),
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: _busy ? null : _removeKey,
                            icon: const Icon(Icons.undo),
                            label: const Text('Remove key'),
                          ),
                        ),
                      ],
                    ],
                  ),
                ]),
                _section('Position', [
                  Row(
                    children: [
                      const Text('Size'),
                      Expanded(
                        child: Slider(
                          value: _override.scale,
                          // v1.0.2 (audit 1.10): the model range is
                          // 0.2–4.0; the old 0.5–2.0 slider silently
                          // re-saved a clamped scale.
                          min: 0.2,
                          max: 4.0,
                          divisions: 38,
                          label: '${_override.scale.toStringAsFixed(2)}×',
                          onChanged: (v) {
                            setState(() {
                              _override =
                                  _override.copyWith(scale: v);
                            });
                          },
                        ),
                      ),
                      Text('${_override.scale.toStringAsFixed(2)}×'),
                    ],
                  ),
                  Row(
                    children: [
                      const Text('Left / Right'),
                      Expanded(
                        child: Slider(
                          value: _override.dx,
                          // v1.0.2 (audit 1.10): full offset range —
                          // the old ±0.3 silently lost saved
                          // positions outside that window.
                          min: ReporterSettings.kReporterDxMin,
                          max: ReporterSettings.kReporterDxMax,
                          divisions: 100,
                          label: _override.dx.toStringAsFixed(2),
                          onChanged: (v) {
                            setState(() {
                              _override =
                                  _override.copyWith(dx: v);
                            });
                          },
                        ),
                      ),
                      Text(_override.dx.toStringAsFixed(2)),
                    ],
                  ),
                  Row(
                    children: [
                      const Text('Up / Down'),
                      Expanded(
                        child: Slider(
                          value: _override.dy,
                          min: ReporterSettings.kReporterDyMin,
                          max: ReporterSettings.kReporterDyMax,
                          divisions: 100,
                          label: _override.dy.toStringAsFixed(2),
                          onChanged: (v) {
                            setState(() {
                              _override =
                                  _override.copyWith(dy: v);
                            });
                          },
                        ),
                      ),
                      Text(_override.dy.toStringAsFixed(2)),
                    ],
                  ),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () {
                            setState(() {
                              _override = _override.copyWith(
                                hidden: !_override.hidden,
                              );
                            });
                          },
                          icon: Icon(
                            _override.hidden
                                ? Icons.visibility_off
                                : Icons.visibility,
                          ),
                          label: Text(
                            _override.hidden ? 'Show' : 'Hide',
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () {
                            setState(() {
                              _override = ElementOverride.identity;
                            });
                          },
                          icon: const Icon(Icons.restart_alt),
                          label: const Text('Reset'),
                        ),
                      ),
                    ],
                  ),
                ]),
                if (_status != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Text(
                      _status!,
                      style: const TextStyle(color: Colors.greenAccent),
                    ),
                  ),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Text(
                      _error!,
                      style: const TextStyle(color: Colors.redAccent),
                    ),
                  ),
                FilledButton.icon(
                  onPressed: _busy ? null : _uploadAndSave,
                  icon: const Icon(Icons.cloud_upload),
                  label: Text(_busy ? 'Saving…' : 'Upload & save reporter'),
                ),
                const SizedBox(height: 8),
                const Text(
                  'The photo is uploaded as a transparent PNG when '
                  'its background was removed or keyed; the server '
                  'overlays it on the live stream with its alpha '
                  'channel.',
                  style: TextStyle(color: Colors.white54, fontSize: 11),
                ),
              ],
            ),
    );
  }

  Widget _section(String title, List<Widget> children) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 10),
          ...children,
        ],
      ),
    );
  }

  /// 16:9 preview: tap to select the block, drag to move it,
  /// drag the corner handle to resize it. Photo + ribbon move
  /// as ONE block.
  Widget _previewCard() {
    return LayoutBuilder(
      builder: (context, constraints) {
        final preview = Size(constraints.maxWidth, constraints.maxWidth * 9 / 16);
        final rects = _blockRects(preview);
        return GestureDetector(
          onTap: () => setState(() => _selected = !_selected),
          child: Container(
            width: preview.width,
            height: preview.height,
            decoration: BoxDecoration(
              color: Colors.black,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: _selected ? Colors.amber : Colors.white24,
              ),
            ),
            child: Stack(
              children: [
                const Center(
                  child: Text(
                    'PREVIEW',
                    style: TextStyle(color: Colors.white24),
                  ),
                ),
                if (!_override.hidden)
                  Positioned(
                    left: rects.photo.left,
                    top: rects.photo.top,
                    width: rects.photo.width,
                    height:
                        rects.photo.height + rects.plate.height,
                    child: GestureDetector(
                      onTap: () => setState(() => _selected = true),
                      onPanUpdate: (details) =>
                          _dragBlock(details.delta, preview),
                      onTapDown: (details) {
                        if (!_eyedropperArmed) return;
                        // details.localPosition is relative to
                        // this block (photo at 0,0); the
                        // eyedropper samples the photo itself.
                        final fx = (details.localPosition.dx /
                                rects.photo.width)
                            .clamp(0.0, 1.0);
                        final fy = (details.localPosition.dy /
                                rects.photo.height)
                            .clamp(0.0, 1.0);
                        unawaited(_pickFromPhoto(Offset(fx, fy)));
                      },
                      child: Stack(
                        children: [
                          ReporterOverlay(
                            photoRect: Rect.fromLTWH(
                              0,
                              0,
                              rects.photo.width,
                              rects.photo.height,
                            ),
                            plateRect: Rect.fromLTWH(
                              0,
                              rects.photo.height,
                              rects.plate.width,
                              rects.plate.height,
                            ),
                            photoPath: _localPhotoPath ?? '',
                            name: _settings.showName
                                ? _nameController.text
                                : '',
                          ),
                          if (_selected)
                            Positioned(
                              right: 0,
                              bottom: 0,
                              child: GestureDetector(
                                onPanUpdate: (details) =>
                                    _resizeBlock(
                                        details.delta, preview),
                                child: Container(
                                  width: 28,
                                  height: 28,
                                  decoration: BoxDecoration(
                                    color: Colors.amber,
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: const Icon(
                                    Icons.open_in_full,
                                    size: 16,
                                    color: Colors.black,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                if (_eyedropperArmed)
                  const Positioned(
                    left: 8,
                    top: 8,
                    child: Text(
                      'Eyedropper: tap the photo',
                      style: TextStyle(
                        color: Colors.amber,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}
