import 'package:cinelens_ios/features/cinema_camera/data/datasources/cinema_tones_preset_source.dart';
import 'package:cinelens_ios/features/cinema_camera/data/repositories/cinema_camera_repository_impl.dart';
import 'package:cinelens_ios/features/cinema_camera/presentation/providers/cinema_camera_state.dart';
import 'package:cinelens_ios/features/cinema_camera/presentation/widgets/viewfinder_geometry.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Monitor and record transforms are independent', () {
    final tones = const CinemaTonesPresetSource().getHollywoodTones();
    final camera = CinemaCameraState(
      captureMode: CinemaCaptureMode.video24fps,
      tones: tones,
      selectedTone: tones.firstWhere((t) => t.id != 'standard'),
      directLutRecordingEnabled: false,
    );
    expect(camera.recordingLookLabel, '709 CLEAN');
    expect(camera.isGpuGradingActive, isTrue);
    expect(camera.copyWith(cineLogEnabled: true).recordingLookLabel, 'CINELOG');
    expect(
        camera.copyWith(appleLogEnabled: true).recordingLookLabel, 'APPLE LOG');
    expect(camera.copyWith(directLutRecordingEnabled: true).recordingLookLabel,
        '709 + LOOK');
    expect(
        camera
            .copyWith(videoCodec: 'prores_hq', bakeLookIntoProRes: true)
            .recordingLookLabel,
        '709 + LOOK');
  });

  test('Focus maps to sensor and ignores the letterbox and crop', () {
    final g = ViewfinderGeometry(
        viewport: const Size(1000, 500),
        sensor: const Size(1600, 900),
        fit: BoxFit.contain,
        desqueeze: 1,
        aspect: 2.39);
    expect(g.normalized(const Offset(500, 250)), const Offset(0.5, 0.5));
    expect(g.normalized(const Offset(5, 250)), isNull);
    expect(g.normalized(const Offset(500, 10)), isNull);
    expect(g.frame.width / g.frame.height, closeTo(2.39, 1e-6));
    final cover = ViewfinderGeometry(
        viewport: const Size(1000, 500),
        sensor: const Size(1600, 900),
        fit: BoxFit.cover,
        desqueeze: 1,
        aspect: 0);
    expect(cover.normalized(const Offset(500, 0))!.dy, closeTo(1 / 18, 1e-6));
    final anamorphic = ViewfinderGeometry(
        viewport: const Size(1600, 900),
        sensor: const Size(1600, 900),
        fit: BoxFit.contain,
        desqueeze: 1.5,
        aspect: 0);
    expect(anamorphic.normalized(const Offset(800, 150))!.dy, closeTo(0, 1e-6));
    expect(anamorphic.normalized(const Offset(800, 130)), isNull);
  });

  test('Video diagnostics keep the original basename', () {
    expect(CinemaCameraRepository.captureInfoPath('/dir.a/clip.1.mov'),
        '/dir.a/clip.1.capture.json');
  });
}
