// test/release_b_motion_lut_test.dart

import 'package:cinelens_ios/features/cinema_camera/data/datasources/cinema_tones_preset_source.dart';
import 'package:cinelens_ios/features/cinema_camera/data/repositories/cinema_camera_repository_impl.dart';
import 'package:cinelens_ios/features/cinema_camera/domain/entities/pro_capture_capabilities.dart';
import 'package:cinelens_ios/features/cinema_camera/presentation/providers/cinema_camera_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('v3.14.0 PRO Release B — Cinema Motion, 10-Bit Log & LUT Precision', () {
    const source = CinemaTonesPresetSource();
    final tones = source.getHollywoodTones();

    test('CinemaCameraState Rilis B defaults enable 65-cubed LUT precision & dither', () {
      final state = CinemaCameraState(
        tones: tones,
        selectedTone: tones.first,
      );

      expect(state.videoCodec, 'hevc8');
      expect(state.bitrateTier, 'standard');
      expect(state.cineLogEnabled, isFalse);
      expect(state.lutPrecisionMaster, isTrue);
      expect(state.lutDitherEnabled, isTrue);
      expect(state.offSpeedFps, 0);
      expect(state.focusMarkerA, isNull);
      expect(state.focusMarkerB, isNull);
      expect(state.focusAtB, isFalse);
      expect(state.focusPullDuration, closeTo(1.5, 1e-6));
      expect(state.zoomRampSpeed, closeTo(2.0, 1e-6));
      expect(state.audioFormat, 'aac');
      expect(state.audioStereo, isFalse);
      expect(state.gyroflowEnabled, isFalse);
      expect(state.isTenBitVideoCodec, isFalse);
      expect(state.slowMoLabel, '');
    });

    test('isBurnLutForVideoRecording aligns MON LUT vs REC LUT across codecs & CineLog', () {
      final lookTone = tones.firstWhere((t) => t.id != 'standard');

      // Normal HEVC with look -> bakes LUT by default
      final normalLut = CinemaCameraState(
        tones: tones,
        selectedTone: lookTone,
        videoCodec: 'hevc10',
      );
      expect(normalLut.isTenBitVideoCodec, isTrue);
      expect(normalLut.isBurnLutForVideoRecording, isTrue);
      expect(normalLut.videoCodecShortLabel, '10B');

      // CineLog active + directLutRecording OFF -> Monitor-Only LUT (writes flat CineLog)
      final cineLogMon = normalLut.copyWith(
        cineLogEnabled: true,
        directLutRecordingEnabled: false,
      );
      expect(cineLogMon.isBurnLutForVideoRecording, isFalse);
      expect(cineLogMon.isGpuGradingActive, isTrue);

      // CineLog + Direct LUT Recording ON -> REC LUT
      final cineLogRec = cineLogMon.copyWith(directLutRecordingEnabled: true);
      expect(cineLogRec.isBurnLutForVideoRecording, isTrue);

      // ProRes LT / HQ follow bakeLookIntoProRes
      final proResLt = normalLut.copyWith(
        videoCodec: 'prores_lt',
        proResEnabled: true,
        bakeLookIntoProRes: false,
      );
      expect(proResLt.videoCodecShortLabel, 'PRORES LT');
      expect(proResLt.isProResVideoCodec, isTrue);
      expect(proResLt.isBurnLutForVideoRecording, isFalse);

      final proResHqBake = proResLt.copyWith(
        videoCodec: 'prores_hq',
        bakeLookIntoProRes: true,
      );
      expect(proResHqBake.videoCodecShortLabel, 'PRORES HQ');
      expect(proResHqBake.isBurnLutForVideoRecording, isTrue);
    });

    test('Slow-Mo labels, Focus Pull A/B copyWith & ProCaptureCapabilities flags', () {
      final caps = ProCaptureCapabilities.fromMap(<Object?, Object?>{
        'available': true,
        'deviceName': 'Back Dual/Triple Camera',
        'supportsProRes': true,
        'supportsSlowMo120': true,
        'supportsHevc10': true,
      });
      expect(caps.supportsSlowMo120, isTrue);
      expect(caps.supportsHevc10, isTrue);

      final s = CinemaCameraState(
        tones: tones,
        selectedTone: tones.first,
        proCapabilities: caps,
        offSpeedFps: 60,
        focusMarkerA: 0.22,
        focusMarkerB: 0.84,
        focusAtB: true,
        focusPullDuration: 2.5,
        zoomRampSpeed: 0.8,
        audioFormat: 'lpcm24',
        audioStereo: true,
        gyroflowEnabled: true,
      );
      expect(s.slowMoLabel, 'SLOW 2.5×');
      expect(s.copyWith(offSpeedFps: 120).slowMoLabel, 'SLOW 5×');
      expect(s.copyWith(clearFocusMarkers: true).focusMarkerA, isNull);
      expect(s.copyWith(clearFocusMarkers: true).focusMarkerB, isNull);
      expect(s.audioFormat, 'lpcm24');
      expect(s.audioStereo, isTrue);
      expect(s.gyroflowEnabled, isTrue);
    });

    test('remainingStorageLabel scales accurately with Bitrate Tier & ProRes variants', () {
      final base = CinemaCameraState(
        tones: tones,
        selectedTone: tones.first,
        resolution: CaptureResolution.uhd4K,
        freeStorageMB: 6700, // 20m at 335 MB/min (STD)
      );
      expect(base.remainingStorageLabel, '20m');

      final maxTier = base.copyWith(bitrateTier: 'max'); // 2.25x = 753.75 MB/min -> 8m
      expect(maxTier.remainingStorageLabel, '8m');

      final proResLt = base.copyWith(
        videoCodec: 'prores_lt',
        proResEnabled: true,
        freeStorageMB: 16320, // 2400 * 0.68 = 1632 MB/min -> 10m
      );
      expect(proResLt.remainingStorageLabel, '10m');
    });

    test('gcsvSidecarPath swaps video extension to .gcsv deterministically', () {
      expect(
        CinemaCameraRepositoryImpl.gcsvSidecarPath('/tmp/CINELENS_REC_123.mov'),
        '/tmp/CINELENS_REC_123.gcsv',
      );
      expect(
        CinemaCameraRepositoryImpl.gcsvSidecarPath('/docs/video_999.mp4'),
        '/docs/video_999.gcsv',
      );
    });
  });
}
