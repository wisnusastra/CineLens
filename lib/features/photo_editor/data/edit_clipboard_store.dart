// lib/features/photo_editor/data/edit_clipboard_store.dart

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import '../../cinema_camera/domain/entities/film_look.dart';
import '../domain/entities/photo_edit.dart';

/// Snapshot copied via Lightroom-style "Copy Settings" and pasted onto another
/// photo or video in the gallery. Persisted in [SharedPreferences] so it
/// survives closing and reopening the app.
class CopiedEditSettings {
  final PhotoEdit edit;
  final String toneId;
  final double toneIntensity;
  final bool stockEffects;
  final FilmLook film;

  const CopiedEditSettings({
    required this.edit,
    required this.toneId,
    required this.toneIntensity,
    required this.stockEffects,
    required this.film,
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
        'edit': edit.toJson(),
        'toneId': toneId,
        'toneIntensity': toneIntensity,
        'stockEffects': stockEffects,
        'film': film.toJson(),
      };

  static CopiedEditSettings? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final rawEdit = raw['edit'];
    final editMap = rawEdit is Map
        ? rawEdit.map((k, v) => MapEntry(k.toString(), v))
        : const <String, dynamic>{};
    final stockEffects = raw['stockEffects'] != false;
    final rawFilm = raw['film'];
    final film = rawFilm is Map
        ? FilmLook.fromJson(
            rawFilm.map((k, v) => MapEntry(k.toString(), v)),
          )
        : FilmLook.neutral.copyWith(useStockEffects: stockEffects);
    return CopiedEditSettings(
      edit: PhotoEdit.fromJson(editMap),
      toneId: raw['toneId'] is String ? raw['toneId'] as String : 'standard',
      toneIntensity: raw['toneIntensity'] is num
          ? (raw['toneIntensity'] as num).toDouble().clamp(0.0, 1.0)
          : 1.0,
      stockEffects: stockEffects,
      film: film,
    );
  }
}

/// Non-destructive Lightroom-style sidecar memory for one edited photo or video.
///
/// Keyed by file basename (immune to iOS sandbox UUID rotations across app
/// updates/restarts). When [isBakedOutput] is true, [originalFileName] points
/// back to the untouched original media so reopening the edited item restores
/// every slider/curve/LUT non-destructively without double-grading!
class MediaEditMemory {
  final String? originalFileName;
  final bool isBakedOutput;
  final PhotoEdit edit;
  final String toneId;
  final double toneIntensity;
  final bool stockEffects;
  final FilmLook film;
  final int updatedAtMs;

  const MediaEditMemory({
    required this.originalFileName,
    required this.isBakedOutput,
    required this.edit,
    required this.toneId,
    required this.toneIntensity,
    required this.stockEffects,
    required this.film,
    required this.updatedAtMs,
  });

  CopiedEditSettings toCopiedSettings() => CopiedEditSettings(
        edit: edit,
        toneId: toneId,
        toneIntensity: toneIntensity,
        stockEffects: stockEffects,
        film: film,
      );

  Map<String, dynamic> toJson() => <String, dynamic>{
        'originalFileName': originalFileName,
        'isBakedOutput': isBakedOutput,
        'edit': edit.toJson(),
        'toneId': toneId,
        'toneIntensity': toneIntensity,
        'stockEffects': stockEffects,
        'film': film.toJson(),
        'updatedAtMs': updatedAtMs,
      };

  static MediaEditMemory? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final copied = CopiedEditSettings.tryParse(raw);
    if (copied == null) return null;
    final orig = raw['originalFileName'];
    return MediaEditMemory(
      originalFileName: orig is String && orig.isNotEmpty ? orig : null,
      isBakedOutput: raw['isBakedOutput'] == true,
      edit: copied.edit,
      toneId: copied.toneId,
      toneIntensity: copied.toneIntensity,
      stockEffects: copied.stockEffects,
      film: copied.film,
      updatedAtMs: (raw['updatedAtMs'] as num?)?.toInt() ?? 0,
    );
  }
}

/// Persists Copy/Paste edit settings, per-media non-destructive edit memory,
/// and user-created Lightroom edit presets in [SharedPreferences].
class EditClipboardStore {
  EditClipboardStore._();

  static const String _prefPresetsKey = 'cinelens_editor_saved_presets_v1';
  static const String _prefClipboardKey = 'cinelens_editor_clipboard_v1';
  static const String _prefMediaEditsKey = 'cinelens_media_edit_memory_v1';
  static const int _maxMediaMemories = 300;

  static CopiedEditSettings? _clipboard;

  static CopiedEditSettings? get clipboard => _clipboard;
  static bool get hasClipboard => _clipboard != null;

  /// Normalizes any full path to its basename so edit memories survive iOS
  /// app-container UUID rotations on app restart/update.
  static String fileKey(String path) {
    final parts = path.split(RegExp(r'[/\\]'));
    return parts.isEmpty ? path : parts.last;
  }

  /// Resolves [originalFileName] inside the same gallery folder as [mediaPath].
  static String? resolveSiblingPath(
    String mediaPath,
    String? originalFileName,
  ) {
    if (originalFileName == null || originalFileName.isEmpty) return null;
    final dir = File(mediaPath).parent.path;
    final candidate = '$dir${Platform.pathSeparator}$originalFileName';
    if (File(candidate).existsSync()) return candidate;
    return null;
  }

  static void copy(CopiedEditSettings settings) {
    _clipboard = settings;
    unawaited(_persistClipboard(settings));
  }

  static Future<void> _persistClipboard(CopiedEditSettings settings) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefClipboardKey, jsonEncode(settings.toJson()));
    } catch (_) {
      // Best effort; in-memory clipboard is already updated.
    }
  }

  static Future<CopiedEditSettings?> loadClipboard() async {
    if (_clipboard != null) return _clipboard;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefClipboardKey);
      if (raw == null || raw.isEmpty) return null;
      final parsed = CopiedEditSettings.tryParse(jsonDecode(raw));
      if (parsed != null) _clipboard = parsed;
      return parsed;
    } catch (_) {
      return null;
    }
  }

  static Future<Map<String, MediaEditMemory>> _loadAllMediaEdits() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefMediaEditsKey);
      if (raw == null || raw.isEmpty) return <String, MediaEditMemory>{};
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, MediaEditMemory>{};
      final out = <String, MediaEditMemory>{};
      decoded.forEach((key, value) {
        if (key is String && key.isNotEmpty) {
          final mem = MediaEditMemory.tryParse(value);
          if (mem != null) out[key] = mem;
        }
      });
      return out;
    } catch (_) {
      return <String, MediaEditMemory>{};
    }
  }

  static Future<void> _persistMediaEdits(
    Map<String, MediaEditMemory> map,
  ) async {
    try {
      var trimmed = map;
      if (map.length > _maxMediaMemories) {
        final entries = map.entries.toList()
          ..sort((a, b) => b.value.updatedAtMs.compareTo(a.value.updatedAtMs));
        trimmed = Map<String, MediaEditMemory>.fromEntries(
          entries.take(_maxMediaMemories),
        );
      }
      final prefs = await SharedPreferences.getInstance();
      final encoded = trimmed.map((k, v) => MapEntry(k, v.toJson()));
      await prefs.setString(_prefMediaEditsKey, jsonEncode(encoded));
    } catch (_) {
      // Best effort persistence.
    }
  }

  static Future<Set<String>> loadEditedFileKeys() async {
    final all = await _loadAllMediaEdits();
    return all.keys.toSet();
  }

  static Future<MediaEditMemory?> loadMediaEdit(String mediaPath) async {
    final key = fileKey(mediaPath);
    if (key.isEmpty) return null;
    final all = await _loadAllMediaEdits();
    return all[key];
  }

  static Future<void> saveMediaEdit(
    String mediaPath,
    MediaEditMemory memory,
  ) async {
    final key = fileKey(mediaPath);
    if (key.isEmpty) return;
    final all = await _loadAllMediaEdits();
    all[key] = memory;
    await _persistMediaEdits(all);
  }

  static Future<void> clearMediaEdit(String mediaPath) async {
    final key = fileKey(mediaPath);
    if (key.isEmpty) return;
    final all = await _loadAllMediaEdits();
    if (all.remove(key) != null) {
      await _persistMediaEdits(all);
    }
  }

  static Future<List<SavedEditPreset>> loadPresets() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefPresetsKey);
    if (raw == null || raw.isEmpty) return const <SavedEditPreset>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const <SavedEditPreset>[];
      return decoded
          .map(SavedEditPreset.tryParse)
          .whereType<SavedEditPreset>()
          .toList();
    } catch (_) {
      return const <SavedEditPreset>[];
    }
  }

  static Future<List<SavedEditPreset>> savePreset(SavedEditPreset preset) async {
    final existing = await loadPresets();
    final updated = <SavedEditPreset>[
      preset,
      ...existing.where((p) => p.id != preset.id),
    ];
    await _persist(updated);
    return updated;
  }

  static Future<List<SavedEditPreset>> deletePreset(String id) async {
    final existing = await loadPresets();
    final updated = existing.where((p) => p.id != id).toList();
    await _persist(updated);
    return updated;
  }

  static Future<void> _persist(List<SavedEditPreset> presets) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _prefPresetsKey,
      jsonEncode(presets.map((p) => p.toJson()).toList()),
    );
  }
}
