import 'package:cinelens_ios/core/licensing/license_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('LicenseVerifier', () {
    test('computes deterministic 8-char Base32 signatures and validates keys', () {
      const serial = 'W5N9';
      final sig = LicenseVerifier.computeSignature('FNDR', serial);
      expect(sig.length, 8);

      final key = 'CINE-FNDR-$serial-${sig.substring(0, 4)}-${sig.substring(4)}';
      expect(LicenseVerifier.verifyKey(key), LicenseTier.founder);
      expect(
        LicenseVerifier.verifyKey('  ${key.toLowerCase().replaceAll('-', ' ')}  '),
        LicenseTier.founder,
      );
    });

    test('supports PROX and STUD tiers and rejects tampered keys', () {
      final proSig = LicenseVerifier.computeSignature('PROX', 'K7M2');
      final proKey = 'CINE-PROX-K7M2-${proSig.substring(0, 4)}-${proSig.substring(4)}';
      expect(LicenseVerifier.verifyKey(proKey), LicenseTier.pro);

      final studSig = LicenseVerifier.computeSignature('STUD', '9P4Q');
      final studKey = 'CINE-STUD-9P4Q-${studSig.substring(0, 4)}-${studSig.substring(4)}';
      expect(LicenseVerifier.verifyKey(studKey), LicenseTier.studio);

      // Tamper 1 char in signature
      final badChar = proSig[0] == 'A' ? 'B' : 'A';
      final tampered = 'CINE-PROX-K7M2-$badChar${proSig.substring(1, 4)}-${proSig.substring(4)}';
      expect(LicenseVerifier.verifyKey(tampered), isNull);

      // Tamper tier code with same signature
      final swappedTier = 'CINE-FNDR-K7M2-${proSig.substring(0, 4)}-${proSig.substring(4)}';
      expect(LicenseVerifier.verifyKey(swappedTier), isNull);

      expect(LicenseVerifier.verifyKey(''), isNull);
      expect(LicenseVerifier.verifyKey('FAKE-KEY-1234-5678-9999'), isNull);
    });

    test('matches exact Python keygen golden vectors (cross-language parity)', () {
      expect(
        LicenseVerifier.verifyKey('CINE-FNDR-W5N9-PGGX-NWNX'),
        LicenseTier.founder,
      );
      expect(
        LicenseVerifier.verifyKey('CINE-PROX-K7M2-8BUY-AE35'),
        LicenseTier.pro,
      );
      expect(
        LicenseVerifier.verifyKey('CINE-STUD-9P4Q-A49Q-LHFW'),
        LicenseTier.studio,
      );
    });
  });
}
