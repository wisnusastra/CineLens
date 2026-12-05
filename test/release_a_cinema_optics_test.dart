// test/release_a_cinema_optics_test.dart

import 'package:cinelens_ios/features/cinema_camera/data/datasources/cinema_tones_preset_source.dart';
import 'package:cinelens_ios/features/cinema_camera/presentation/providers/cinema_camera_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('v3.13.0 PRO Release A — Cinema Sensor & Optics Pro', () {
    const source = CinemaTonesPresetSource();
    final tones = source.getHollywoodTones();

    test('CaptureResolution.openGate4x3 metadata & helper flags', () {
      expect(CaptureResolution.values, contains(CaptureResolution.openGate4x3));
      expect(CaptureResolution.openGate4x3.isOpenGate, isTrue);
      expect(CaptureResolution.openGate4x3.isMaxSensor, isFalse);
      expect(CaptureResolution.openGate4x3.label, '4:3 OG');
      expect(CaptureResolution.uhd4K.isOpenGate, isFalse);
      expect(CaptureResolution.fullHD.isOpenGate, isFalse);
      expect(CaptureResolution.maxSensor.isMaxSensor, isTrue);
    });

    test('CinemaCameraState Rilis A defaults are safe & cinema-ready', () {
      final state = CinemaCameraState(
        tones: tones,
        selectedTone: tones.first,
      );

      expect(state.zebraMode, 'highlight');
      expect(state.zebraThreshold, closeTo(0.90, 1e-6));
      expect(state.falseColorPreLut, isFalse);
      expect(state.peakingColor, 'amber');
      expect(state.peakingSensitivity, closeTo(0.65, 1e-6));
      expect(state.stabilizationMode, 'standard');
      expect(state.geometricDistortionEnabled, isTrue);
      expect(state.torchLevel, closeTo(1.0, 1e-6));
      expect(state.openGateDualGuideEnabled, isTrue);
      expect(state.thermalState, 0);
      expect(state.droppedFrames, 0);
    });

    test('CinemaCameraState.copyWith updates all Rilis A controls cleanly', () {
      final base = CinemaCameraState(
        tones: tones,
        selectedTone: tones.first,
      );

      final updated = base.copyWith(
        resolution: CaptureResolution.openGate4x3,
        frameRate: CaptureFrameRate.fps24,
        zebraMode: 'skin',
        zebraThreshold: 0.85,
        falseColorPreLut: true,
        peakingColor: 'green',
        peakingSensitivity: 0.95,
        stabilizationMode: 'off',
        geometricDistortionEnabled: false,
        torchLevel: 0.35,
        openGateDualGuideEnabled: false,
        thermalState: 2,
        droppedFrames: 4,
      );

      expect(updated.resolution, CaptureResolution.openGate4x3);
      expect(updated.resolution.isOpenGate, isTrue);
      expect(updated.zebraMode, 'skin');
      expect(updated.zebraThreshold, closeTo(0.85, 1e-6));
      expect(updated.falseColorPreLut, isTrue);
      expect(updated.peakingColor, 'green');
      expect(updated.peakingSensitivity, closeTo(0.95, 1e-6));
      expect(updated.stabilizationMode, 'off');
      expect(updated.geometricDistortionEnabled, isFalse);
      expect(updated.torchLevel, closeTo(0.35, 1e-6));
      expect(updated.openGateDualGuideEnabled, isFalse);
      expect(updated.thermalState, 2);
      expect(updated.droppedFrames, 4);
    });

    test('remainingStorageLabel accounts for Open Gate 4:3 HEVC & ProRes bitrates', () {
      final ogHevc = CinemaCameraState(
        tones: tones,
        selectedTone: tones.first,
        resolution: CaptureResolution.openGate4x3,
        freeStorageMB: 4950, // ~10m at 495 MB/min
      );
      expect(ogHevc.remainingStorageLabel, '10m');

      final ogProRes = ogHevc.copyWith(
        proResEnabled: true,
        freeStorageMB: 34000, // ~10m at 3400 MB/min
      );
      expect(ogProRes.remainingStorageLabel, '10m');

      final ogLong = ogHevc.copyWith(
        freeStorageMB: 49500, // 100m = 1h 40m
      );
      expect(ogLong.remainingStorageLabel, '1h 40m');

      final ogLow = ogHevc.copyWith(freeStorageMB: 100);
      expect(ogLow.remainingStorageLabel, '<1m');
    });
  });
}
