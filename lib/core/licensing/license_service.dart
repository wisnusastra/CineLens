// lib/core/licensing/license_service.dart

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Crowdfunding & commercial license tiers for CineLens.
enum LicenseTier {
  free,
  pro,
  founder,
  studio;

  bool get isProUnlocked => this != LicenseTier.free;

  String get code => switch (this) {
        LicenseTier.free => 'FREE',
        LicenseTier.pro => 'PROX',
        LicenseTier.founder => 'FNDR',
        LicenseTier.studio => 'STUD',
      };

  String get badgeLabel => switch (this) {
        LicenseTier.free => 'FREE',
        LicenseTier.pro => 'PRO LICENSE',
        LicenseTier.founder => 'FOUNDER PASS',
        LicenseTier.studio => 'STUDIO PASS',
      };

  static LicenseTier? fromCode(String code) => switch (code.toUpperCase()) {
        'PROX' => LicenseTier.pro,
        'FNDR' => LicenseTier.founder,
        'STUD' => LicenseTier.studio,
        _ => null,
      };
}

class LicenseState {
  final LicenseTier tier;
  final String? licenseKey;
  final String? holderName;

  const LicenseState({
    this.tier = LicenseTier.free,
    this.licenseKey,
    this.holderName,
  });

  bool get isPro => tier.isProUnlocked;
  bool get isFounder => tier == LicenseTier.founder || tier == LicenseTier.studio;

  LicenseState copyWith({
    LicenseTier? tier,
    String? licenseKey,
    String? holderName,
    bool clearKey = false,
  }) {
    return LicenseState(
      tier: tier ?? this.tier,
      licenseKey: clearKey ? null : (licenseKey ?? this.licenseKey),
      holderName: clearKey ? null : (holderName ?? this.holderName),
    );
  }
}

/// Offline signed license key validator for CineLens (zero server cost).
///
/// Format: `CINE-<TIER>-<SER1>-<SER2>-<SIG1><SIG2>`
/// Example: `CINE-FNDR-A7K2-9M4P-X8Q3`
/// - `<TIER>` is `PROX`, `FNDR`, or `STUD`
/// - `<SER1>-<SER2>` is an 8-char Base32 unique serial
/// - `<SIG>` is an 8-char (40-bit) keyed checksum computed from `TIER + SERIAL`
class LicenseVerifier {
  LicenseVerifier._();

  static const String lynkStoreUrl = 'https://lynk.id/wisnu135';
  static const String _alphabet = '23456789ABCDEFGHJKLMNPQRSTUVWXYZ';
  static const String _signingSecret = 'CLNS_WSN135_APPSTORE_2026_V1';

  /// 8 built-in film stocks always free for every user.
  static const Set<String> freeToneIds = <String>{
    'standard',
    'kodak_portra_400',
    'kodak_gold_200',
    'fuji_pro_400h',
    'cinestill_800t',
    'teal_orange',
    'kodak_trix_400',
    'ilford_hp5',
  };

  static bool isToneFree(String toneId, {bool isCustom = false, bool isLut = false}) {
    if (isCustom || isLut) return false;
    return freeToneIds.contains(toneId);
  }

  /// Normalizes user input (uppercase, strips spaces/extra dashes).
  static String normalize(String raw) {
    final clean = raw.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
    if (clean.length != 20) return raw.trim().toUpperCase();
    return '${clean.substring(0, 4)}-'
        '${clean.substring(4, 8)}-'
        '${clean.substring(8, 12)}-'
        '${clean.substring(12, 16)}-'
        '${clean.substring(16, 20)}';
  }

  /// Computes a deterministic 40-bit (8-character Base32) keyed signature using
  /// 32-bit portable ARX mixing (identical in Dart & Python, JS-safe).
  static String computeSignature(String tierCode, String serial8) {
    final payload = '$_signingSecret|$tierCode|$serial8|CINELENS';
    int h1 = 0x51A3C92D;
    int h2 = 0x7B4E10F5;
    for (var round = 0; round < 6; round++) {
      for (var i = 0; i < payload.length; i++) {
        final c = payload.codeUnitAt(i);
        h1 = ((h1 ^ (c + round * 31 + i * 17)) * 0x01000193) & 0xFFFFFFFF;
        h1 = (((h1 << 13) | (h1 >>> 19)) ^ (h2 >>> 7)) & 0xFFFFFFFF;
        h2 = ((h2 ^ (h1 + c * 13 + i * 29)) * 0x85EBCA6B) & 0xFFFFFFFF;
        h2 = (((h2 << 11) | (h2 >>> 21)) + 0x27D4EB2F) & 0xFFFFFFFF;
      }
      // Cross-mix
      final tmp = h1;
      h1 = (h1 ^ ((h2 << 7) | (h2 >>> 25))) & 0xFFFFFFFF;
      h2 = (h2 ^ ((tmp << 17) | (tmp >>> 15))) & 0xFFFFFFFF;
    }

    // Extract 40 bits (8 x 5-bit Base32 chars): 32 bits from h1 + low 8 bits from h2.
    final buf = StringBuffer();
    for (var i = 0; i < 6; i++) {
      final idx = (h1 >>> (i * 5)) & 0x1F;
      buf.write(_alphabet[idx]);
    }
    final top2 = (h1 >>> 30) & 0x03;
    final low3 = h2 & 0x07;
    buf.write(_alphabet[(top2 << 3) | low3]);
    buf.write(_alphabet[(h2 >>> 3) & 0x1F]);
    return buf.toString();
  }

  /// Verifies a key string and returns its unlocked [LicenseTier] or `null`.
  static LicenseTier? verifyKey(String rawKey) {
    final clean = rawKey.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
    if (clean.length != 20) return null;
    if (!clean.startsWith('CINE')) return null;

    final tierCode = clean.substring(4, 8);
    final tier = LicenseTier.fromCode(tierCode);
    if (tier == null) return null;

    final serial = clean.substring(8, 12);
    final sig = clean.substring(12, 20);
    // Validate alphabet membership
    for (var i = 0; i < serial.length; i++) {
      if (!_alphabet.contains(serial[i])) return null;
    }
    final expected = computeSignature(tierCode, serial);
    return sig == expected ? tier : null;
  }
}

class LicenseNotifier extends StateNotifier<LicenseState> {
  static const String _prefKey = 'cinelens_license_key_v1';
  static const String _prefHolder = 'cinelens_license_holder_v1';

  LicenseNotifier() : super(const LicenseState()) {
    _restore();
  }

  Future<void> _restore() async {
    final prefs = await SharedPreferences.getInstance();
    final savedKey = prefs.getString(_prefKey);
    final holder = prefs.getString(_prefHolder);
    if (savedKey != null && savedKey.isNotEmpty) {
      final tier = LicenseVerifier.verifyKey(savedKey);
      if (tier != null) {
        state = LicenseState(
          tier: tier,
          licenseKey: LicenseVerifier.normalize(savedKey),
          holderName: holder,
        );
      }
    }
  }

  /// Attempts to activate a license key. Returns the unlocked [LicenseTier] on
  /// success, or `null` if invalid.
  Future<LicenseTier?> activate(String rawKey, {String? holderName}) async {
    final tier = LicenseVerifier.verifyKey(rawKey);
    if (tier == null) return null;
    final normalized = LicenseVerifier.normalize(rawKey);
    final cleanHolder = holderName?.trim();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefKey, normalized);
    if (cleanHolder != null && cleanHolder.isNotEmpty) {
      await prefs.setString(_prefHolder, cleanHolder);
    }
    state = LicenseState(
      tier: tier,
      licenseKey: normalized,
      holderName: (cleanHolder != null && cleanHolder.isNotEmpty)
          ? cleanHolder
          : state.holderName,
    );
    return tier;
  }

  Future<void> deactivate() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_prefKey);
    await prefs.remove(_prefHolder);
    state = const LicenseState();
  }
}

final licenseProvider = StateNotifierProvider<LicenseNotifier, LicenseState>(
  (ref) => LicenseNotifier(),
);
