import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../core/constants/app_constants.dart';
import '../../../../core/l10n/app_strings.dart';
import '../../../photo_editor/data/photo_editor_repository.dart';
import '../../data/repositories/cinema_camera_repository_impl.dart';
import '../../domain/entities/camera_recipe.dart';
import '../../domain/entities/captured_media.dart';
import '../../domain/entities/cinema_tone.dart';
import '../../domain/entities/film_look.dart';
import '../../domain/entities/frame_format.dart';
import '../../domain/entities/pro_capture_capabilities.dart';
import '../../domain/services/color_matrix_builder.dart';
import 'cinema_camera_state.dart';

/// Outcome of stopping a recording.
///
/// [path] always points at a playable file; [warning] is non-null when the LUT
/// export or the Apple Photos upload failed but the raw footage survived.
class VideoStopResult {
  final String path;
  final String? warning;

  const VideoStopResult({required this.path, this.warning});
}

/// Outcome of a still capture. [bytes] is always safe to preview.
class PhotoCaptureResult {
  final Uint8List bytes;
  final String? filePath;
  final String? warning;

  const PhotoCaptureResult({required this.bytes, this.filePath, this.warning});
}

final cinemaCameraRepositoryProvider = Provider<CinemaCameraRepository>((ref) {
  return CinemaCameraRepository();
});

final cinemaCameraProvider =
    AsyncNotifierProvider<CinemaCameraNotifier, CinemaCameraState>(
  CinemaCameraNotifier.new,
);

class CinemaCameraNotifier extends AsyncNotifier<CinemaCameraState>
    with WidgetsBindingObserver {
  Timer? _focusIndicatorTimer;
  Timer? _recordingTimer;
  bool _disposed = false;

  bool _isSwitchingProfile = false;
  double _lastAppliedZoom = 1.0;
  bool _stabilizationActive = false;
  int _stabilizationMode = 0;

  /// True between a successful `startProRes` and the take being finalised.
  bool _proResRecording = false;

  /// True while the single-session native HEVC+Audio recorder is active.
  bool _nativeRecording = false;

  /// High-frequency DOP telemetry notifiers isolated from `CinemaCameraState`
  /// so 30–60Hz horizon tilt, audio VU meter, and live RGB scopes never trigger
  /// full-screen `CameraScreen` rebuilds (keeps UI locked at 120Hz ProMotion!).
  final ValueNotifier<double> horizonNotifier = ValueNotifier<double>(0.0);
  final ValueNotifier<double> audioPeakNotifier = ValueNotifier<double>(-60.0);
  final ValueNotifier<Map<String, dynamic>?> liveScopeNotifier =
      ValueNotifier<Map<String, dynamic>?>(null);
  final ValueNotifier<Duration> recordingDurationNotifier =
      ValueNotifier<Duration>(Duration.zero);
  final ValueNotifier<double?> editorExportProgressNotifier =
      ValueNotifier<double?>(null);

  /// Manual sliders emit dozens of values per second; the native call is
  /// coalesced so the device is not locked for configuration on every tick.
  Timer? _manualSyncTimer;
  Future<void> Function()? _pendingManualSync;
  Timer? _evBiasTimer;
  double? _pendingEvBias;
  Timer? _lookSaveTimer;
  Timer? _prefsSaveTimer;

  @override
  Future<CinemaCameraState> build() async {
    WidgetsBinding.instance.addObserver(this);
    ref.onDispose(() {
      _disposed = true;
      WidgetsBinding.instance.removeObserver(this);
      _focusIndicatorTimer?.cancel();
      _recordingTimer?.cancel();
      _manualSyncTimer?.cancel();
      _evBiasTimer?.cancel();
      _lookSaveTimer?.cancel();
      _prefsSaveTimer?.cancel();
      for (final timer in _pendingDeletes.values) {
        timer.cancel();
      }
      _pendingDeletes.clear();
      horizonNotifier.dispose();
      audioPeakNotifier.dispose();
      liveScopeNotifier.dispose();
      recordingDurationNotifier.dispose();
      editorExportProgressNotifier.dispose();
      unawaited(ref.read(cinemaCameraRepositoryProvider).nativeCameraDispose());
    });

    final repository = ref.read(cinemaCameraRepositoryProvider);

    // Subscribe before the native session starts so stabilization & DOP
    // telemetry are captured immediately.
    repository.listenToStabilization(
      _handleStabilizationChanged,
      onProResFinished: _handleProResFinished,
      onExportProgress: _handleExportProgress,
      onDopTelemetry: _handleDopTelemetry,
      onLiveScope: _handleLiveScope,
      onHardwareShutter: _handleHardwareShutter,
      onRecordingError: (message) {
        if (_disposed || !_nativeRecording) return;
        _nativeRecording = false;
        _recordingTimer?.cancel();
        _writeRecordingStopped();
        _setProError(message);
      },
    );

    // Load all local preferences in parallel for instant cold-launch camera boot
    // (gallery thumbnail is hydrated lazily right after the viewfinder is live).
    final (
      tones,
      savedPrefs,
      captureSettings,
      filmLook,
      bakeLook,
      proImaging,
      (favoriteToneIds, recipes, freeStorageMB, watermarkCfg),
    ) = await (
      repository.getAllTones(),
      repository.loadSavedPreferences(),
      repository.loadCaptureSettings(),
      repository.loadFilmLook(),
      repository.loadBakeLookIntoProRes(),
      repository.loadProImagingSettings(),
      (
        repository.loadFavoriteToneIds(),
        repository.loadCameraRecipes(),
        repository.nativeCameraStorageFreeMB(),
        repository.loadCameraWatermarkSettings(),
      ).wait,
    ).wait;

    final selectedTone = tones.firstWhere(
      (t) => t.id == savedPrefs.toneId,
      orElse: () => tones.first,
    );

    final resolution = CaptureResolution.values.firstWhere(
      (value) => value.name == captureSettings.resolution,
      orElse: () => CaptureResolution.maxSensor,
    );
    final frameRate = CaptureFrameRate.fromValue(
      captureSettings.frameRate ?? AppConstants.cinemaTargetFps,
    );
    final frameFormat = CameraFrameFormat.fromName(proImaging.frameFormat);

    final initialMatrix = selectedTone.blendedMatrix(savedPrefs.intensity);
    final initialLook = filmLook.toNative(
      lutPath: selectedTone.isLutTone ? selectedTone.lutPath : null,
      lutSize: selectedTone.isLutTone ? selectedTone.lutSize : null,
      mix: selectedTone.isLutTone ? savedPrefs.intensity.clamp(0.0, 1.0) : 0,
    );

    // Boot our 100% Native Swift Single-Session Cinema Camera Engine.
    final initMap = await repository.nativeCameraInit(<String, dynamic>{
      'mode': CinemaCaptureMode.photo.name,
      'resolution': resolution.name,
      'fps': frameRate.value,
      'position': 'back',
      'hiRes48MP': proImaging.hiRes48MP,
      'antiFlicker': proImaging.antiFlickerMode,
      'stabilizationMode': proImaging.stabilizationMode,
      'gyroflowEnabled': proImaging.gyroflowEnabled,
      'geometricDistortion': proImaging.geometricDistortion,
      'grading': <String, dynamic>{
        'liveMetal': proImaging.liveMetalPreview,
        'matrix': initialMatrix,
        'toneId': selectedTone.isCustom ? null : selectedTone.id,
        'intensity': savedPrefs.intensity,
        'look': initialLook,
        'appleLogInput': false,
        'cineLog': proImaging.cineLog,
        'lutPrecisionMaster': proImaging.lutPrecisionMaster,
        'lutDither': proImaging.lutDither,
        'focusPeaking': false,
        'zebraStripes': false,
        'falseColor': false,
        'zebraMode': proImaging.zebraMode,
        'zebraThreshold': proImaging.zebraThreshold,
        'falseColorPreLut': proImaging.falseColorPreLut,
        'peakingColor': proImaging.peakingColor,
        'peakingSensitivity': proImaging.peakingSensitivity,
        'liveScope': false,
        'frameAspectRatio': frameFormat.aspectRatio,
        'anamorphicCrop': proImaging.anamorphicCrop,
        'apertureFStop': proImaging.apertureFStop,
        'rackToBackground': false,
        'watermarkStyle': watermarkCfg.style,
        'watermarkTheme': watermarkCfg.theme,
        'watermarkDateStamp': watermarkCfg.dateStamp,
        'watermarkText': watermarkCfg.signature.isNotEmpty
            ? watermarkCfg.signature
            : (selectedTone.id == 'standard' ? '' : selectedTone.name),
        'watermarkSpec1':
            '${resolution.isMaxSensor ? '4K' : resolution.label} · ${frameRate.label}FPS',
        'watermarkSpec2': '24mm · ${selectedTone.name.toUpperCase()}',
      },
    });

    final textureId = (initMap['textureId'] as num?)?.toInt();
    final previewWidth = (initMap['previewWidth'] as num?)?.toDouble() ?? 1080.0;
    final previewHeight =
        (initMap['previewHeight'] as num?)?.toDouble() ?? 1920.0;
    final minExposure = (initMap['minExposure'] as num?)?.toDouble() ?? -2.0;
    final maxExposure = (initMap['maxExposure'] as num?)?.toDouble() ?? 2.0;
    final minZoom = (initMap['minZoom'] as num?)?.toDouble() ?? 1.0;
    final maxZoom = (initMap['maxZoom'] as num?)?.toDouble() ?? 8.0;
    final zoomLevel = (initMap['zoomLevel'] as num?)?.toDouble() ?? minZoom;
    final hasHardwareDepth = initMap['hasHardwareDepth'] == true;
    final backLenses = _parseNativeLenses(initMap['lenses']);
    final wideIdx = backLenses.indexWhere((l) => l.label == '1×');
    final initialLensIdx = wideIdx >= 0 ? wideIdx : 0;
    _lastAppliedZoom = zoomLevel;

    var initialExposureOffset = 0.0;
    if (proImaging.highlightMetering) {
      final bias = (-0.9).clamp(minExposure, maxExposure);
      unawaited(repository.nativeCameraSetExposureBias(bias));
      initialExposureOffset = bias;
    }

    final rawCaps = initMap['capabilities'];
    final capabilities = rawCaps is Map
        ? ProCaptureCapabilities.fromMap(rawCaps)
        : await _probeProCapabilities();

    unawaited(repository.setDopTelemetry(horizon: true, audio: false));
    unawaited(repository.setVolumeShutterEnabled(proImaging.volumeShutter));
    unawaited(repository.cleanupStaleTempRecordings());
    // Hydrate gallery thumbnail right after camera viewfinder renders its first frame.
    Future<void>.microtask(refreshLatestThumb);

    return CinemaCameraState(
      tones: tones,
      selectedTone: selectedTone,
      intensity: savedPrefs.intensity,
      exposureOffset: initialExposureOffset,
      minExposure: minExposure,
      maxExposure: maxExposure,
      lensDirection: CameraLensDirection.back,
      resolution: resolution,
      frameRate: frameRate,
      zoomLevel: zoomLevel,
      minZoom: minZoom,
      maxZoom: maxZoom,
      videoStabilizationActive: _stabilizationActive,
      videoStabilizationMode: _stabilizationMode,
      proCapabilities: capabilities,
      filmLook: filmLook,
      bakeLookIntoProRes: bakeLook,
      processZeroEnabled: proImaging.processZero,
      saveDngRaw: proImaging.saveDngRaw,
      nightStack: proImaging.nightStack,
      heif10Bit: proImaging.heif10Bit,
      hiRes48MP: proImaging.hiRes48MP,
      apertureFStop: proImaging.apertureFStop,
      volumeShutterEnabled: proImaging.volumeShutter,
      autoPreviewAfterCapture: proImaging.autoPreviewAfterCapture,
      timerSeconds: proImaging.timerSeconds,
      highlightMeteringEnabled: proImaging.highlightMetering,
      anamorphicCrop: proImaging.anamorphicCrop,
      anamorphicDesqueeze: proImaging.desqueeze,
      frameFormat: frameFormat,
      isAnamorphicRatio: frameFormat == CameraFrameFormat.scope239,
      directLutRecordingEnabled: proImaging.directLutRecording,
      liveMetalEnabled: proImaging.liveMetalPreview,
      liveMetalTextureId: textureId,
      previewWidth: previewWidth,
      previewHeight: previewHeight,
      hasHardwareDepth: hasHardwareDepth,
      latestGalleryThumbPath: null,
      backLenses: backLenses,
      activeBackLensIndex: initialLensIdx,
      favoriteToneIds: favoriteToneIds,
      recipes: recipes,
      freeStorageMB: freeStorageMB,
      watermarkStyle: watermarkCfg.style,
      watermarkTheme: watermarkCfg.theme,
      watermarkDateStamp: watermarkCfg.dateStamp,
      photographerSignature: watermarkCfg.signature,
      antiFlickerMode: proImaging.antiFlickerMode,
      zebraMode: proImaging.zebraMode,
      zebraThreshold: proImaging.zebraThreshold,
      falseColorPreLut: proImaging.falseColorPreLut,
      peakingColor: proImaging.peakingColor,
      peakingSensitivity: proImaging.peakingSensitivity,
      stabilizationMode: proImaging.stabilizationMode,
      geometricDistortionEnabled: proImaging.geometricDistortion,
      openGateDualGuideEnabled: proImaging.openGateDualGuide,
      videoCodec: (!capabilities.supportsProRes &&
              proImaging.videoCodec.startsWith('prores_'))
          ? 'hevc10'
          : proImaging.videoCodec,
      proResEnabled: capabilities.supportsProRes &&
          proImaging.videoCodec.startsWith('prores_'),
      bitrateTier: proImaging.bitrateTier,
      cineLogEnabled: proImaging.cineLog,
      lutPrecisionMaster: proImaging.lutPrecisionMaster,
      lutDitherEnabled: proImaging.lutDither,
      audioFormat: proImaging.audioFormat,
      audioStereo: proImaging.audioStereo,
      gyroflowEnabled: proImaging.gyroflowEnabled,
      zoomRampSpeed: proImaging.zoomRampSpeed,
      focusPullDuration: proImaging.focusPullDuration,
      iso: 400.0.clamp(capabilities.minIso, capabilities.maxIso).toDouble(),
      shutterSeconds: (proImaging.antiFlickerMode == '50hz' ? 1 / 50 : 1 / 48)
          .clamp(
            capabilities.minShutterSeconds,
            capabilities.maxShutterSeconds,
          )
          .toDouble(),
    );
  }

  /// Parses the hardware optical lens list reported by `NativeCinemaCameraEngine`
  /// (`0.5×`, `1×`, `2×`, `3×`).
  List<OpticalLensOption> _parseNativeLenses(Object? raw) {
    final options = <OpticalLensOption>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) {
          final id = item['id']?.toString() ?? '';
          final label = item['label']?.toString() ?? '1×';
          final initialZoom = (item['initialZoom'] as num?)?.toDouble() ?? 1.0;
          final focalMm = (item['focalMm'] as num?)?.toInt() ??
              (label.startsWith('0.5')
                  ? 13
                  : label == '35mm'
                      ? 35
                      : label.startsWith('2')
                          ? 48
                          : label.startsWith('3')
                              ? 77
                              : 24);
          if (id.isNotEmpty) {
            options.add(
              OpticalLensOption(
                id: id,
                label: label,
                initialZoom: initialZoom,
                focalMm: focalMm,
              ),
            );
          }
        }
      }
    }
    if (options.isEmpty) {
      options.add(const OpticalLensOption(id: 'default', label: '1×', focalMm: 24));
    }
    return options;
  }

  /// Native export progress (0…1) from `AppDelegate.finishExport`.
  void _handleExportProgress(double progress) {
    if (_disposed) return;
    editorExportProgressNotifier.value = progress;
    final current = state.valueOrNull;
    if (current == null || !current.isProcessingVideo) return;
    if (current.videoProcessingProgress != null &&
        (current.videoProcessingProgress! - progress).abs() < 0.005) {
      return;
    }
    state = AsyncData(
      current.copyWith(videoProcessingProgress: progress),
    );
  }

  void _handleStabilizationChanged(bool active, int mode) {
    _stabilizationActive = active;
    _stabilizationMode = mode;

    if (_disposed) return;
    final current = state.valueOrNull;
    if (current == null) return;
    if (current.videoStabilizationActive == active &&
        current.videoStabilizationMode == mode) {
      return;
    }

    state = AsyncData(
      current.copyWith(
        videoStabilizationActive: active,
        videoStabilizationMode: mode,
      ),
    );
  }

  void _handleDopTelemetry(double? horizonDegrees, double? audioPeakDb) {
    if (_disposed) return;
    if (horizonDegrees != null &&
        (horizonDegrees - horizonNotifier.value).abs() >= 0.25) {
      horizonNotifier.value = horizonDegrees;
    }
    if (audioPeakDb != null &&
        (audioPeakDb - audioPeakNotifier.value).abs() >= 0.8) {
      audioPeakNotifier.value = audioPeakDb;
    }
  }

  void _handleLiveScope(Map<String, dynamic> scope) {
    if (_disposed) return;
    final current = state.valueOrNull;
    if (current == null || !current.liveScopeEnabled) return;
    liveScopeNotifier.value = scope;
  }

  void _handleHardwareShutter() {
    if (_disposed) return;
    final current = state.valueOrNull;
    if (current == null || !current.volumeShutterEnabled) return;
    state = AsyncData(
      current.copyWith(hardwareShutterTick: current.hardwareShutterTick + 1),
    );
  }

  Map<String, dynamic> _liveMetalConfigFor(CinemaCameraState s) {
    final activeLensLabel = s.lensDirection == CameraLensDirection.front
        ? 'FRONT'
        : (s.backLenses.isNotEmpty
            ? s.backLenses[
                    s.activeBackLensIndex.clamp(0, s.backLenses.length - 1)]
                .focalLabel
            : '24mm');
    final spec1 = s.captureMode.isVideo
        ? '${s.resolution.isMaxSensor ? '4K' : s.resolution.label} · ${s.frameRate.label}FPS'
        : '${s.hiRes48MP ? '48MP' : '12MP'} · $activeLensLabel';
    final toneTag = s.selectedTone.id == 'standard'
        ? 'CINELENS PRO'
        : s.selectedTone.name.toUpperCase();
    final shortTone =
        toneTag.length > 14 ? toneTag.substring(0, 14).trim() : toneTag;
    final spec2 = '$activeLensLabel · $shortTone';
    final hasDraft = s.liveDraftParameters != null;
    return <String, dynamic>{
      'liveMetal': s.liveMetalEnabled || s.splitCompareEnabled ||
          (s.captureMode.isVideo && s.hasRenderableLook),
      'matrix': s.captureColorMatrix,
      'toneId': (hasDraft || s.selectedTone.isCustom) ? null : s.selectedTone.id,
      'intensity': s.intensity,
      'look': s.nativeLook,
      'appleLogInput': s.appleLogEnabled,
      'cineLog': s.cineLogEnabled,
      'lutPrecisionMaster': s.lutPrecisionMaster,
      'lutDither': s.lutDitherEnabled,
      'focusPeaking': s.focusPeakingEnabled,
      'zebraStripes': s.zebraEnabled,
      'falseColor': s.falseColorEnabled,
      'zebraMode': s.zebraMode,
      'zebraThreshold': s.zebraThreshold,
      'falseColorPreLut': s.falseColorPreLut,
      'peakingColor': s.peakingColor,
      'peakingSensitivity': s.peakingSensitivity,
      'liveScope': s.liveScopeEnabled,
      'splitCompare': s.splitCompareEnabled,
      'frameAspectRatio': s.effectiveFrameAspectRatio,
      'anamorphicCrop': s.anamorphicCrop,
      'desqueeze': s.anamorphicDesqueeze,
      'watermarkStyle': s.watermarkStyle,
      'watermarkTheme': s.watermarkTheme,
      'watermarkDateStamp': s.watermarkDateStamp,
      'watermarkText': s.photographerSignature.isNotEmpty
          ? s.photographerSignature
          : (s.selectedTone.id == 'standard' ? '' : s.selectedTone.name),
      'watermarkSpec1': spec1,
      'watermarkSpec2': spec2,
    };
  }

  void _syncLiveMetalIfActive(CinemaCameraState next) {
    unawaited(
      ref
          .read(cinemaCameraRepositoryProvider)
          .nativeCameraUpdateGrading(_liveMetalConfigFor(next)),
    );
  }

  /// Called when the native recorder finished a take Dart did not stop.
  ///
  /// iOS interrupts ProRes when the app leaves the foreground or a call comes
  /// in; the master is already closed on disk, so it is just indexed and copied
  /// into the gallery instead of being lost. No LUT is baked into the master.
  Future<void> _handleProResFinished(String path) async {
    if (!_proResRecording) return;
    _proResRecording = false;
    _recordingTimer?.cancel();
    _writeRecordingStopped();
    await _persistProResTake(path);
  }

  /// Indexes a ProRes `.mov` master and copies it to Apple Photos.
  Future<void> _persistProResTake(String path) async {
    final current = state.valueOrNull;
    final repository = ref.read(cinemaCameraRepositoryProvider);
    var savedPath = path;

    if (current != null) {
      try {
        final stored = await repository.storeVideo(
          sourcePath: path,
          toneId: current.selectedTone.id,
          toneName: current.selectedTone.name,
          intensity: current.intensity,
          isAnamorphic: current.isAnamorphicRatio,
        );
        savedPath = stored.path;
      } catch (_) {
        // The gallery index is best effort; the file still exists.
      }
    }

    try {
      await repository.saveVideoToGallery(savedPath);
    } catch (_) {
      // Apple Photos permission can be denied; the app gallery still has it.
    }
  }

  // ------------------------------------------------------- manual controls

  Future<ProCaptureCapabilities> _probeProCapabilities() async {
    final repository = ref.read(cinemaCameraRepositoryProvider);
    var capabilities = ProCaptureCapabilities.unavailable;
    for (var attempt = 0; attempt < 6; attempt++) {
      capabilities = await repository.loadProCapabilities();
      if (capabilities.available) return capabilities;
      await Future<void>.delayed(const Duration(milliseconds: 120));
    }
    return capabilities;
  }

  /// Replays the locked settings after the native session reconfigured.
  Future<void> _reapplyManualControls() async {
    final current = state.valueOrNull;
    if (current == null) return;
    final repository = ref.read(cinemaCameraRepositoryProvider);

    try {
      if (current.appleLogEnabled) {
        var logOk = false;
        try {
          logOk = await repository.setAppleLog(true);
        } catch (_) {
          logOk = false;
        }
        if (!logOk && !_disposed) {
          final latest = state.valueOrNull;
          if (latest != null && latest.appleLogEnabled) {
            final next = latest.copyWith(appleLogEnabled: false);
            state = AsyncData(next);
            _syncLiveMetalIfActive(next);
          }
        }
      }
      if (current.manualExposureEnabled) {
        await repository.setManualExposure(
          shutterSeconds: current.shutterSeconds,
          iso: current.iso,
        );
      }
      if (current.manualWhiteBalanceEnabled) {
        await repository.setManualWhiteBalance(
          kelvin: current.whiteBalanceKelvin,
          tint: current.whiteBalanceTint,
        );
      }
      if (current.manualFocusEnabled) {
        await repository.setManualFocus(current.focusPosition);
      }
    } catch (_) {
      // The new session may still be starting; the native side replays the
      // stored values on its own `didStartRunning` notification too.
    }
  }

  Future<void> setManualExposureEnabled(bool enabled) async {
    final current = state.valueOrNull;
    if (current == null) return;
    if (enabled && !current.proCapabilities.available) {
      _setProError(
          'Kontrol manual belum siap. Coba lagi setelah pratinjau hidup.');
      return;
    }

    if (current.fixedAngle) {
      await ref.read(cinemaCameraRepositoryProvider).nativeCameraSetAntiFlicker(current.antiFlickerMode);
      if (_disposed) return;
    }
    state = AsyncData(current.copyWith(manualExposureEnabled: enabled, fixedAngle: false, exposureLimited: false));
    if (!enabled) {
      await _runProAction(
        () => ref.read(cinemaCameraRepositoryProvider).setAutoExposure(),
      );
      return;
    }

    await _runProAction(
      () => ref.read(cinemaCameraRepositoryProvider).setManualExposure(
            shutterSeconds: current.shutterSeconds,
            iso: current.iso,
          ),
    );
  }

  /// Updates shutter/ISO readout AND streams live coalesced hardware updates
  /// (~22Hz on `sessionQueue`) while dragging so exposure tracks the finger in
  /// real time; [commitManualExposure] flushes the exact final value on release.
  void previewManualExposure({double? shutterSeconds, double? iso}) {
    final current = state.valueOrNull;
    if (current == null) return;
    final capabilities = current.proCapabilities;

    final nextShutter = (shutterSeconds ?? current.shutterSeconds)
        .clamp(capabilities.minShutterSeconds, capabilities.maxShutterSeconds)
        .toDouble();
    final nextIso = (iso ?? current.iso)
        .clamp(capabilities.minIso, capabilities.maxIso)
        .toDouble();
    if (nextShutter == current.shutterSeconds && nextIso == current.iso) return;

    if (current.fixedAngle) {
      unawaited(ref.read(cinemaCameraRepositoryProvider).nativeCameraSetAntiFlicker(current.antiFlickerMode));
    }
    state = AsyncData(
      current.copyWith(
        fixedAngle: false,
        exposureLimited: false,
        manualExposureEnabled: true,
        shutterSeconds: nextShutter,
        iso: nextIso,
      ),
    );
    _queueManualSync(() async {
      final latest = state.valueOrNull;
      if (_disposed || latest == null || !latest.manualExposureEnabled) return;
      await _runProAction(
        () => ref.read(cinemaCameraRepositoryProvider).setManualExposure(
              shutterSeconds: latest.shutterSeconds,
              iso: latest.iso,
            ),
      );
    });
  }

  /// Pushes the final shutter/ISO pair immediately on finger release.
  Future<void> commitManualExposure() async {
    _manualSyncTimer?.cancel();
    _manualSyncTimer = null;
    _pendingManualSync = null;
    final current = state.valueOrNull;
    if (current == null) return;

    await _runProAction(
      () => ref.read(cinemaCameraRepositoryProvider).setManualExposure(
            shutterSeconds: current.shutterSeconds,
            iso: current.iso,
          ),
    );
  }

  Future<void> setManualWhiteBalanceEnabled(bool enabled) async {
    final current = state.valueOrNull;
    if (current == null) return;
    if (enabled && !current.proCapabilities.available) {
      _setProError(
          'Kontrol manual belum siap. Coba lagi setelah pratinjau hidup.');
      return;
    }

    state = AsyncData(current.copyWith(manualWhiteBalanceEnabled: enabled));
    if (!enabled) {
      await _runProAction(
        () => ref.read(cinemaCameraRepositoryProvider).setAutoWhiteBalance(),
      );
      return;
    }

    await _runProAction(
      () => ref.read(cinemaCameraRepositoryProvider).setManualWhiteBalance(
            kelvin: current.whiteBalanceKelvin,
            tint: current.whiteBalanceTint,
          ),
    );
  }

  void previewManualWhiteBalance({int? kelvin, int? tint}) {
    final current = state.valueOrNull;
    if (current == null) return;

    final nextKelvin =
        (kelvin ?? current.whiteBalanceKelvin).clamp(1000, 14000);
    final nextTint = (tint ?? current.whiteBalanceTint).clamp(-150, 150);
    if (nextKelvin == current.whiteBalanceKelvin &&
        nextTint == current.whiteBalanceTint) {
      return;
    }

    state = AsyncData(
      current.copyWith(
        manualWhiteBalanceEnabled: true,
        whiteBalanceKelvin: nextKelvin,
        whiteBalanceTint: nextTint,
      ),
    );
    _queueManualSync(() async {
      final latest = state.valueOrNull;
      if (_disposed || latest == null || !latest.manualWhiteBalanceEnabled) {
        return;
      }
      await _runProAction(
        () => ref.read(cinemaCameraRepositoryProvider).setManualWhiteBalance(
              kelvin: latest.whiteBalanceKelvin,
              tint: latest.whiteBalanceTint,
            ),
      );
    });
  }

  /// Pushes the final Kelvin/tint pair immediately on finger release.
  Future<void> commitManualWhiteBalance() async {
    _manualSyncTimer?.cancel();
    _manualSyncTimer = null;
    _pendingManualSync = null;
    final current = state.valueOrNull;
    if (current == null) return;

    await _runProAction(
      () => ref.read(cinemaCameraRepositoryProvider).setManualWhiteBalance(
            kelvin: current.whiteBalanceKelvin,
            tint: current.whiteBalanceTint,
          ),
    );
  }

  Future<void> setManualFocusEnabled(bool enabled) async {
    final current = state.valueOrNull;
    if (current == null) return;
    if (enabled && !current.proCapabilities.available) {
      _setProError(
          'Kontrol manual belum siap. Coba lagi setelah pratinjau hidup.');
      return;
    }

    state = AsyncData(current.copyWith(manualFocusEnabled: enabled));
    if (!enabled) {
      _manualSyncTimer?.cancel();
      _manualSyncTimer = null;
      _pendingManualSync = null;
      await _runProAction(
        () => ref.read(cinemaCameraRepositoryProvider).setAutoFocus(),
      );
      return;
    }

    await _runProAction(
      () => ref
          .read(cinemaCameraRepositoryProvider)
          .setManualFocus(current.focusPosition),
    );
  }

  void previewManualFocus(double position) {
    final current = state.valueOrNull;
    if (current == null) return;

    final next = position.clamp(0.0, 1.0);
    if (next == current.focusPosition) return;

    state = AsyncData(
      current.copyWith(manualFocusEnabled: true, focusPosition: next),
    );
    _queueManualSync(
      () async {
        final latest = state.valueOrNull;
        if (_disposed || latest == null || !latest.manualFocusEnabled) return;
        await _runProAction(
          () => ref
              .read(cinemaCameraRepositoryProvider)
              .setManualFocus(latest.focusPosition),
        );
      },
    );
  }

  Future<void> commitManualFocus() async {
    _manualSyncTimer?.cancel();
    _manualSyncTimer = null;
    _pendingManualSync = null;
    final current = state.valueOrNull;
    if (current == null || !current.manualFocusEnabled) return;
    await _runProAction(
      () => ref
          .read(cinemaCameraRepositoryProvider)
          .setManualFocus(current.focusPosition),
    );
  }

  Future<void> setAppleLog(bool enabled) async {
    final current = state.valueOrNull;
    if (current == null || _nativeRecording || current.isRecordingVideo) return;
    if (enabled && !current.proCapabilities.supportsAppleLog) {
      _setProError(AppStrings.tSys(
        'Apple Log is not supported on this device.',
        'Perangkat ini belum mendukung Apple Log.',
      ));
      return;
    }

    try {
      final applied =
          await ref.read(cinemaCameraRepositoryProvider).setAppleLog(enabled);
      if (_disposed) return;
      final latest = state.valueOrNull ?? current;
      final next = latest.copyWith(
        appleLogEnabled: applied,
        videoCodec: applied && latest.videoCodec == 'hevc8' ? 'hevc10' : latest.videoCodec,
        directLutRecordingEnabled: applied ? false : latest.directLutRecordingEnabled,
        cineLogEnabled: applied ? false : latest.cineLogEnabled,
      );
      state = AsyncData(next);
      _syncLiveMetalIfActive(next);

      if (enabled && !applied) {
        _setProError(AppStrings.tSys(
          'Apple Log rejected by current format. Select 4K/30 or 1080p.',
          'Apple Log ditolak format aktif. Pilih 4K/30 atau 1080p.',
        ));
      } else {
        _clearProError();
      }
    } on PlatformException catch (error) {
      _setProError(
        error.message ??
            AppStrings.tSys(
              'Unable to enable Apple Log.',
              'Apple Log tidak dapat diaktifkan.',
            ),
      );
    }
  }

  /// Turns the native ProRes 422 recorder on/off for the next take.
  ///
  /// ProRes needs a 10-bit 4:2:2 sensor format, so the native side swaps the
  /// format only while recording. Toggling is refused mid-take because that
  /// would renegotiate the session under the writer.
  void setProResEnabled(bool enabled) {
    final current = state.valueOrNull;
    if (current == null) return;
    if (current.isRecordingVideo) {
      _setProError(AppStrings.tSys(
        'ProRes cannot be changed while recording.',
        'ProRes tidak bisa diubah saat merekam.',
      ));
      return;
    }
    if (enabled && !current.proCapabilities.supportsProRes) {
      _setProError(AppStrings.tSys(
        'This device does not support ProRes 422 (requires iPhone 13 Pro or newer).',
        'Perangkat ini tidak mendukung ProRes 422 (butuh iPhone 13 Pro ke atas).',
      ));
      return;
    }

    final nextCodec = enabled
        ? (current.videoCodec.startsWith('prores_')
            ? current.videoCodec
            : 'prores_422')
        : (current.videoCodec.startsWith('prores_')
            ? 'hevc10'
            : current.videoCodec);
    state = AsyncData(
      current.copyWith(proResEnabled: enabled, videoCodec: nextCodec),
    );
    unawaited(
      ref.read(cinemaCameraRepositoryProvider).saveVideoCodec(nextCodec),
    );
    _clearProError();
  }

  // ------------------------------------------------------------- film look

  /// Updates the film emulation strengths (grain, halation, bloom, vignette)
  /// immediately on Metal preview while debouncing SharedPreferences disk I/O.
  void setFilmLook(FilmLook look) {
    final current = state.valueOrNull;
    if (current == null || _nativeRecording || current.isRecordingVideo) return;
    final next = current.copyWith(filmLook: look);
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
    _lookSaveTimer?.cancel();
    _lookSaveTimer = Timer(const Duration(milliseconds: 350), () {
      if (_disposed) return;
      final latest = state.valueOrNull?.filmLook ?? look;
      unawaited(ref.read(cinemaCameraRepositoryProvider).saveFilmLook(latest));
    });
  }

  void setFrameFormat(CameraFrameFormat format) {
    final current = state.valueOrNull;
    if (current == null || current.isRecordingVideo) return;
    final next = current.copyWith(
      frameFormat: format,
      isAnamorphicRatio: format == CameraFrameFormat.scope239,
    );
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
    unawaited(
      ref.read(cinemaCameraRepositoryProvider).saveFrameFormat(format.name),
    );
  }

  void setSaveDngRaw(bool enabled) {
    final current = state.valueOrNull;
    if (current == null) return;
    state = AsyncData(current.copyWith(saveDngRaw: enabled));
    unawaited(ref.read(cinemaCameraRepositoryProvider).saveSaveDngRaw(enabled));
  }

  void setNightStack(bool enabled) {
    final current = state.valueOrNull;
    if (current == null) return;
    state = AsyncData(current.copyWith(nightStack: enabled));
    unawaited(ref.read(cinemaCameraRepositoryProvider).saveNightStack(enabled));
  }

  void setHeif10Bit(bool enabled) {
    final current = state.valueOrNull;
    if (current == null) return;
    state = AsyncData(current.copyWith(heif10Bit: enabled));
    unawaited(ref.read(cinemaCameraRepositoryProvider).saveHeif10Bit(enabled));
  }

  Future<void> setHiRes48MP(bool enabled) async {
    final current = state.valueOrNull;
    if (current == null || current.isRecordingVideo) return;
    state = AsyncData(current.copyWith(hiRes48MP: enabled));
    unawaited(ref.read(cinemaCameraRepositoryProvider).saveHiRes48MP(enabled));
    if (current.captureMode == CinemaCaptureMode.photo) {
      await applyCaptureProfile(mode: current.captureMode);
    }
  }

  void setVolumeShutterEnabled(bool enabled) {
    final current = state.valueOrNull;
    if (current == null) return;
    state = AsyncData(current.copyWith(volumeShutterEnabled: enabled));
    final repo = ref.read(cinemaCameraRepositoryProvider);
    unawaited(repo.saveVolumeShutter(enabled));
    unawaited(repo.setVolumeShutterEnabled(enabled));
  }

  void setAutoPreviewAfterCapture(bool enabled) {
    final current = state.valueOrNull;
    if (current == null) return;
    state = AsyncData(current.copyWith(autoPreviewAfterCapture: enabled));
    unawaited(
      ref
          .read(cinemaCameraRepositoryProvider)
          .saveAutoPreviewAfterCapture(enabled),
    );
  }

  void setZebraOptions({String? mode, double? threshold}) {
    final current = state.valueOrNull;
    if (current == null) return;
    final nextMode = mode ?? current.zebraMode;
    final nextThresh = (threshold ?? current.zebraThreshold).clamp(0.70, 0.99);
    final next = current.copyWith(
      zebraMode: nextMode,
      zebraThreshold: nextThresh,
    );
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
    unawaited(
      ref
          .read(cinemaCameraRepositoryProvider)
          .saveZebraOptions(mode: mode, threshold: threshold),
    );
  }

  void setFalseColorPreLut(bool preLut) {
    final current = state.valueOrNull;
    if (current == null) return;
    final next = current.copyWith(falseColorPreLut: preLut);
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
    unawaited(
      ref.read(cinemaCameraRepositoryProvider).saveFalseColorPreLut(preLut),
    );
  }

  void setPeakingOptions({String? color, double? sensitivity}) {
    final current = state.valueOrNull;
    if (current == null) return;
    final nextColor = color ?? current.peakingColor;
    final nextSens =
        (sensitivity ?? current.peakingSensitivity).clamp(0.25, 1.0);
    final next = current.copyWith(
      peakingColor: nextColor,
      peakingSensitivity: nextSens,
    );
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
    unawaited(
      ref
          .read(cinemaCameraRepositoryProvider)
          .savePeakingOptions(color: color, sensitivity: sensitivity),
    );
  }

  void setStabilizationMode(String mode) {
    final current = state.valueOrNull;
    if (current == null || current.isRecordingVideo) return;
    final normalized =
        (mode == 'adaptive' || mode == 'off' || mode == 'cinematic' || mode == 'extended')
            ? mode
            : 'standard';
    state = AsyncData(current.copyWith(stabilizationMode: normalized));
    final repo = ref.read(cinemaCameraRepositoryProvider);
    unawaited(repo.nativeCameraSetStabilizationMode(normalized, gyro: current.gyroflowEnabled)
        .then((_) => _refreshAfterConfiguration()));
    unawaited(repo.saveStabilizationMode(normalized));
  }

  void setGeometricDistortionEnabled(bool enabled) {
    final current = state.valueOrNull;
    if (current == null) return;
    state = AsyncData(current.copyWith(geometricDistortionEnabled: enabled));
    final repo = ref.read(cinemaCameraRepositoryProvider);
    unawaited(repo.nativeCameraSetGeometricDistortion(enabled));
    unawaited(repo.saveGeometricDistortion(enabled));
  }

  void setTorchLevel(double level) {
    final current = state.valueOrNull;
    if (current == null) return;
    final clamped = level.clamp(0.10, 1.0);
    state = AsyncData(current.copyWith(torchLevel: clamped));
    unawaited(
      ref.read(cinemaCameraRepositoryProvider).nativeCameraSetTorchLevel(clamped),
    );
  }

  void setOpenGateDualGuideEnabled(bool enabled) {
    final current = state.valueOrNull;
    if (current == null) return;
    state = AsyncData(current.copyWith(openGateDualGuideEnabled: enabled));
    unawaited(
      ref.read(cinemaCameraRepositoryProvider).saveOpenGateDualGuide(enabled),
    );
  }

  void setVideoCodec(String codec) {
    final current = state.valueOrNull;
    if (current == null || current.isRecordingVideo) return;
    final allowed = const {
      'hevc8',
      'hevc10',
      'prores_lt',
      'prores_422',
      'prores_hq',
    };
    final normalized = allowed.contains(codec) ? codec : 'hevc8';
    final isProRes = normalized.startsWith('prores_');
    if (isProRes && !current.proCapabilities.supportsProRes) {
      _setProError(
        'ProRes membutuhkan iPhone 13 Pro ke atas — gunakan 10B HEVC Main10.',
      );
      return;
    }
    state = AsyncData(
      current.copyWith(videoCodec: normalized, proResEnabled: isProRes),
    );
    _clearProError();
    unawaited(
      ref.read(cinemaCameraRepositoryProvider).saveVideoCodec(normalized),
    );
  }

  void setBitrateTier(String tier) {
    final current = state.valueOrNull;
    if (current == null || current.isRecordingVideo) return;
    final normalized =
        (tier == 'high' || tier == 'max') ? tier : 'standard';
    state = AsyncData(current.copyWith(bitrateTier: normalized));
    unawaited(
      ref.read(cinemaCameraRepositoryProvider).saveBitrateTier(normalized),
    );
  }

  Future<void> setCineLogEnabled(bool enabled) async {
    final current = state.valueOrNull;
    if (current == null || current.isRecordingVideo) return;
    final repo = ref.read(cinemaCameraRepositoryProvider);
    var nextAppleLog = current.appleLogEnabled;
    if (enabled && nextAppleLog) {
      try {
        nextAppleLog = await repo.setAppleLog(false);
      } catch (_) {}
    }
    if (_disposed) return;
    final latest = state.valueOrNull ?? current;
    final standardTone = latest.tones.firstWhere(
      (t) => t.id == 'standard',
      orElse: () => latest.selectedTone,
    );
    final nextDirectLut = enabled ? false : true;
    final next = latest.copyWith(
      cineLogEnabled: enabled,
      appleLogEnabled: enabled ? false : nextAppleLog,
      // Turning CineLog ON switches immediately to flat Log preview (Standard)
      // and MON LUT recording so the flat Log curve is instantly visible & saved.
      selectedTone: enabled ? standardTone : latest.selectedTone,
      clearLiveDraft: enabled,
      clearActiveRecipeSlot: enabled,
      directLutRecordingEnabled: nextDirectLut,
      // Auto-upgrade to 10-bit Main10 when enabling CineLog if still on 8-bit
      videoCodec: (enabled && latest.videoCodec == 'hevc8')
          ? 'hevc10'
          : latest.videoCodec,
    );
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
    unawaited(repo.saveCineLogEnabled(enabled));
    unawaited(repo.saveDirectLutRecording(nextDirectLut));
    if (enabled && latest.videoCodec == 'hevc8') {
      unawaited(repo.saveVideoCodec('hevc10'));
    }
  }

  void setLutPrecisionMaster(bool master) {
    final current = state.valueOrNull;
    if (current == null) return;
    final next = current.copyWith(lutPrecisionMaster: master);
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
    unawaited(
      ref.read(cinemaCameraRepositoryProvider).saveLutPrecisionMaster(master),
    );
  }

  void setLutDitherEnabled(bool enabled) {
    final current = state.valueOrNull;
    if (current == null) return;
    final next = current.copyWith(lutDitherEnabled: enabled);
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
    unawaited(
      ref.read(cinemaCameraRepositoryProvider).saveLutDitherEnabled(enabled),
    );
  }

  Future<void> setOffSpeedFps(int fps) async {
    final normalized = fps >= 120 ? 120 : (fps >= 60 ? 60 : 0);
    await applyCaptureProfile(offSpeedFps: normalized);
  }

  void setAudioProOptions({String? format, bool? stereo}) {
    final current = state.valueOrNull;
    if (current == null || current.isRecordingVideo) return;
    final nextFmt =
        format != null ? (format == 'lpcm24' ? 'lpcm24' : 'aac') : current.audioFormat;
    final nextStereo = stereo ?? current.audioStereo;
    state = AsyncData(
      current.copyWith(audioFormat: nextFmt, audioStereo: nextStereo),
    );
    unawaited(
      ref
          .read(cinemaCameraRepositoryProvider)
          .saveAudioProOptions(format: format, stereo: stereo),
    );
  }

  void setGyroflowEnabled(bool enabled) {
    final current = state.valueOrNull;
    if (current == null || current.isRecordingVideo) return;
    state = AsyncData(current.copyWith(gyroflowEnabled: enabled));
    if (current.stabilizationMode == 'adaptive') {
      unawaited(ref.read(cinemaCameraRepositoryProvider)
          .nativeCameraSetStabilizationMode('adaptive', gyro: enabled)
          .then((_) => _refreshAfterConfiguration()));
    }
    unawaited(
      ref.read(cinemaCameraRepositoryProvider).saveGyroflowEnabled(enabled),
    );
  }

  void setZoomRampSpeed(double speed) {
    final current = state.valueOrNull;
    if (current == null) return;
    final clamped = speed.clamp(0.0, 6.0);
    state = AsyncData(current.copyWith(zoomRampSpeed: clamped));
    unawaited(
      ref.read(cinemaCameraRepositoryProvider).saveZoomRampSpeed(clamped),
    );
  }

  Future<void> rampZoomTo(double targetZoom) async {
    final current = state.valueOrNull;
    if (current == null) return;
    final clamped = targetZoom.clamp(current.minZoom, current.maxZoom);
    final rate = current.zoomRampSpeed;
    if (rate < 0.25) {
      await setZoomLevel(clamped);
      return;
    }
    state = AsyncData(current.copyWith(zoomLevel: clamped, digitalZoom: clamped > 1.01));
    _lastAppliedZoom = clamped;
    await ref
        .read(cinemaCameraRepositoryProvider)
        .nativeCameraRampZoom(targetZoom: clamped, rate: rate);
  }

  Future<void> cancelZoomRamp() {
    return ref.read(cinemaCameraRepositoryProvider).nativeCameraCancelZoomRamp();
  }

  void setFocusPullDuration(double duration) {
    final current = state.valueOrNull;
    if (current == null) return;
    final clamped = duration.clamp(0.5, 4.0);
    state = AsyncData(current.copyWith(focusPullDuration: clamped));
    unawaited(
      ref
          .read(cinemaCameraRepositoryProvider)
          .saveFocusPullDuration(clamped),
    );
  }

  Future<void> captureFocusMarker(bool isB) async {
    final current = state.valueOrNull;
    if (current == null) return;
    final repo = ref.read(cinemaCameraRepositoryProvider);
    final pos = current.manualFocusEnabled
        ? current.focusPosition
        : await repo.nativeCameraGetFocusPosition();
    if (!current.manualFocusEnabled) {
      try {
        await repo.setManualFocus(pos);
      } catch (_) {}
    }
    if (_disposed) return;
    final latest = state.valueOrNull ?? current;
    state = AsyncData(
      latest.copyWith(
        manualFocusEnabled: true,
        focusPosition: pos,
        focusMarkerA: isB ? latest.focusMarkerA : pos,
        focusMarkerB: isB ? pos : latest.focusMarkerB,
        focusAtB: isB,
      ),
    );
  }

  Future<void> triggerFocusPullAB() async {
    final current = state.valueOrNull;
    if (current == null) return;
    final a = current.focusMarkerA;
    final b = current.focusMarkerB;
    if (a == null || b == null) return;
    final goToB = !current.focusAtB;
    final target = goToB ? b : a;
    state = AsyncData(
      current.copyWith(
        manualFocusEnabled: true,
        focusPosition: target,
        focusAtB: goToB,
      ),
    );
    await ref
        .read(cinemaCameraRepositoryProvider)
        .nativeCameraStartFocusPull(
          target: target,
          duration: current.focusPullDuration,
        );
  }

  void clearFocusMarkers() {
    final current = state.valueOrNull;
    if (current == null) return;
    state = AsyncData(current.copyWith(clearFocusMarkers: true));
  }

  void cycleTimerSeconds() {
    final current = state.valueOrNull;
    if (current == null) return;
    final next = switch (current.timerSeconds) {
      0 => 3,
      3 => 10,
      _ => 0,
    };
    state = AsyncData(current.copyWith(timerSeconds: next));
    unawaited(ref.read(cinemaCameraRepositoryProvider).saveTimerSeconds(next));
  }

  Future<bool> importCubeFromPath(String path) async {
    final current = state.valueOrNull;
    if (current == null) return false;
    final repo = ref.read(cinemaCameraRepositoryProvider);
    final added = await repo.importCubeFileFromPath(path);
    if (added == null || _disposed) return false;
    final updatedTones = await repo.getAllTones();
    final latest = state.valueOrNull ?? current;
    final next = latest.copyWith(
      tones: updatedTones,
      selectedTone: added,
      intensity: 1.0,
      clearLiveDraft: true,
    );
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
    await repo.savePreferences(toneId: added.id, intensity: 1.0);
    return true;
  }

  void setDirectLutRecordingEnabled(bool enabled) {
    final current = state.valueOrNull;
    if (current == null || current.isRecordingVideo) return;
    state = AsyncData(current.copyWith(directLutRecordingEnabled: enabled));
    unawaited(
      ref
          .read(cinemaCameraRepositoryProvider)
          .saveDirectLutRecording(enabled),
    );
  }

  Future<void> setLiveMetalEnabled(bool enabled) async {
    final current = state.valueOrNull;
    if (current == null || current.isRecordingVideo) return;
    final repo = ref.read(cinemaCameraRepositoryProvider);
    unawaited(repo.saveLiveMetalPreview(enabled));
    final next = current.copyWith(liveMetalEnabled: enabled);
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
  }

  Future<void> setDopOverlay({
    bool? focusPeaking,
    bool? zebra,
    bool? falseColor,
    bool? horizon,
    bool? audioMeter,
    bool? liveScope,
  }) async {
    final current = state.valueOrNull;
    if (current == null) return;
    final next = current.copyWith(
      focusPeakingEnabled: focusPeaking ?? current.focusPeakingEnabled,
      zebraEnabled: zebra ?? current.zebraEnabled,
      falseColorEnabled: falseColor ?? current.falseColorEnabled,
      horizonLevelEnabled: horizon ?? current.horizonLevelEnabled,
      audioMeterEnabled: audioMeter ?? current.audioMeterEnabled,
      liveScopeEnabled: liveScope ?? current.liveScopeEnabled,
    );
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);

    final repo = ref.read(cinemaCameraRepositoryProvider);
    unawaited(
      repo.setDopTelemetry(
        horizon: next.horizonLevelEnabled,
        audio: next.audioMeterEnabled && next.captureMode.isVideo,
      ),
    );
  }

  void setBakeLookIntoProRes(bool enabled) {
    final current = state.valueOrNull;
    if (current == null) return;
    if (current.isRecordingVideo) {
      _setProError('Opsi LUT ProRes tidak bisa diubah saat merekam.');
      return;
    }
    state = AsyncData(current.copyWith(bakeLookIntoProRes: enabled));
    unawaited(
      ref.read(cinemaCameraRepositoryProvider).saveBakeLookIntoProRes(enabled),
    );
  }

  void setProcessZeroEnabled(bool enabled) {
    final current = state.valueOrNull;
    if (current == null) return;
    state = AsyncData(current.copyWith(processZeroEnabled: enabled));
    unawaited(
      ref.read(cinemaCameraRepositoryProvider).saveProcessZero(enabled),
    );
  }

  void setAnamorphicCrop(bool enabled) {
    final current = state.valueOrNull;
    if (current == null || current.isRecordingVideo) return;
    final next = current.copyWith(anamorphicCrop: enabled);
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
    unawaited(
      ref.read(cinemaCameraRepositoryProvider).saveAnamorphicCrop(enabled),
    );
  }

  void setAnamorphicDesqueeze(double factor) {
    final current = state.valueOrNull;
    if (current == null || current.isRecordingVideo) return;
    final next = current.copyWith(anamorphicDesqueeze: factor);
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
    unawaited(
      ref.read(cinemaCameraRepositoryProvider).saveAnamorphicDesqueeze(factor),
    );
  }

  /// Highlight-Weighted Metering (Chiaroscuro / Leica mode): protects bright
  /// sunlit highlights with `-0.9 EV` bias so shadows fall into deep ink-black.
  Future<void> setHighlightMeteringEnabled(bool enabled) async {
    final current = state.valueOrNull;
    if (current == null) return;

    var nextOffset = current.exposureOffset;
    final repo = ref.read(cinemaCameraRepositoryProvider);
    if (!current.manualExposureEnabled) {
      final target = enabled
          ? (-0.9).clamp(current.minExposure, current.maxExposure)
          : 0.0;
      await repo.nativeCameraSetExposureBias(target);
      nextOffset = target;
    }
    if (_disposed) return;
    final latest = state.valueOrNull ?? current;
    final next = latest.copyWith(
      highlightMeteringEnabled: enabled,
      exposureOffset: nextOffset,
    );
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
    unawaited(repo.saveHighlightMetering(enabled));
  }

  /// Sets Anti-Flicker Shutter-Priority frequency (`'50hz'` | `'60hz'` | `'off'`).
  /// Default `'50hz'` eliminates indoor LED light flicker & rolling-shutter banding
  /// on 50Hz AC power grids (Indonesia/Asia/Europe) by keeping shutter quantized to
  /// `1/50`, `1/100`, `1/200`, `1/400`s while Auto-ISO glides smoothly.
  Future<void> setAntiFlickerMode(String mode) async {
    final current = state.valueOrNull;
    if (current == null) return;
    final normalized = (mode == '60hz' || mode == 'off') ? mode : '50hz';
    if (current.antiFlickerMode == normalized && !current.fixedAngle) return;

    final repo = ref.read(cinemaCameraRepositoryProvider);
    state = AsyncData(current.copyWith(antiFlickerMode: normalized, fixedAngle: false, exposureLimited: false));
    await repo.nativeCameraSetAntiFlicker(normalized);
    unawaited(repo.saveAntiFlickerMode(normalized));
  }

  /// Lock motion blur to the acquisition rate while the device meters ISO.
  Future<void> toggle180DegreeShutter() async {
    final current = state.valueOrNull;
    if (current == null || !current.proCapabilities.available || !current.captureMode.isVideo) return;
    final repo = ref.read(cinemaCameraRepositoryProvider);
    final fixed = !current.is180ShutterLocked;
    if (current.isAeAfLocked) await unlockAeAf();
    if (current.manualExposureEnabled) await setManualExposureEnabled(false);
    if (_disposed) return;
    state = AsyncData((state.valueOrNull ?? current).copyWith(
      fixedAngle: fixed,
      manualExposureEnabled: false,
      measuredAngle: 0,
      exposureLimited: false,
      shutterSeconds: current.target180ShutterSeconds,
    ));
    await repo.nativeCameraSetAntiFlicker(current.antiFlickerMode, fixedAngle: fixed);
    _refreshAfterConfiguration();
  }

  /// Handles tapping or long-pressing a focal-length pill (`13 · 24 · 35 · 48 · 77mm`).
  /// - When idle: switches to the crisp physical optical sensor (or smooth ramps on same sensor).
  /// - While recording: zooms seamlessly on the active sensor (`24 ↔ 35 ↔ 48 ↔ 77mm`,
  ///   or full `13 → 77mm` if recording started on `13mm`) with zero frame drops!
  Future<String?> selectLensOrZoom(
    int optionIndex, {
    bool smoothRamp = false,
  }) async {
    final current = state.valueOrNull;
    if (current == null ||
        optionIndex < 0 ||
        optionIndex >= current.backLenses.length) {
      return null;
    }

    final target = current.backLenses[optionIndex];
    final activeIdx =
        current.activeBackLensIndex.clamp(0, current.backLenses.length - 1);
    final activeLens = current.backLenses[activeIdx];
    final activeBaseId = activeLens.id.split('#').first;
    final targetBaseId = target.id.split('#').first;
    final isRecording =
        current.isRecordingVideo || _nativeRecording || _proResRecording;

    if (isRecording && current.zoomRampSpeed >= 0.25) smoothRamp = true;
    if (!isRecording) {
      if (smoothRamp && targetBaseId == activeBaseId) {
        final z = target.initialZoom.clamp(current.minZoom, current.maxZoom);
        state = AsyncData(
          current.copyWith(activeBackLensIndex: optionIndex, zoomLevel: z, digitalZoom: z > 1.01),
        );
        await rampZoomTo(z);
        return 'ok';
      }
      await switchBackLens(optionIndex);
      return 'ok';
    }

    // Active recording path: zoom smoothly/instantly without disrupting AVCaptureSession.
    final baseLens = current.backLenses.firstWhere(
      (l) => l.id.split('#').first == activeBaseId && !l.id.contains('#'),
      orElse: () => activeLens,
    );

    if (targetBaseId == activeBaseId) {
      final z = target.initialZoom.clamp(current.minZoom, current.maxZoom);
      state = AsyncData(
        current.copyWith(activeBackLensIndex: optionIndex, zoomLevel: z, digitalZoom: z > 1.01),
      );
      if (smoothRamp) {
        await rampZoomTo(z);
      } else {
        await setZoomLevel(z);
      }
      return 'ok';
    }

    if (target.focalMm >= baseLens.focalMm && baseLens.focalMm > 0) {
      final eqZoom = ((target.focalMm / baseLens.focalMm) * baseLens.initialZoom)
          .clamp(current.minZoom, current.maxZoom);
      state = AsyncData(
        current.copyWith(zoomLevel: eqZoom, digitalZoom: true),
      );
      if (smoothRamp) {
        await rampZoomTo(eqZoom);
      } else {
        await setZoomLevel(eqZoom);
      }
      return 'ok';
    }

    return 'wider_locked:${baseLens.focalMm}';
  }

  /// Switches directly to another physical optical back lens (`0.5×` / `1×` /
  /// `2×` / `3×`) on the single owned native `AVCaptureSession`.
  Future<void> switchBackLens(int optionIndex) async {
    final current = state.valueOrNull;
    if (current == null ||
        current.isRecordingVideo ||
        _nativeRecording ||
        _proResRecording ||
        current.isCapturing ||
        _isSwitchingProfile ||
        optionIndex < 0 ||
        optionIndex >= current.backLenses.length) {
      return;
    }
    if (current.lensDirection == CameraLensDirection.back &&
        current.activeBackLensIndex == optionIndex) {
      return;
    }

    final option = current.backLenses[optionIndex];
    final gradingTarget = current.copyWith(
      lensDirection: CameraLensDirection.back,
      activeBackLensIndex: optionIndex,
    );
    _isSwitchingProfile = true;
    try {
      final repo = ref.read(cinemaCameraRepositoryProvider);
      final cfg = await repo.nativeCameraConfigure(<String, dynamic>{
        'mode': current.captureMode.name,
        'resolution': current.resolution.name,
        'fps': current.frameRate.value,
        'offSpeedFps': current.captureMode.isVideo ? current.offSpeedFps : 0,
        'position': 'back',
        'lensId': option.id,
        'initialZoom': option.initialZoom,
        'hiRes48MP': current.hiRes48MP,
        'antiFlicker': current.antiFlickerMode,
        'stabilizationMode': current.stabilizationMode,
        'gyroflowEnabled': current.gyroflowEnabled,
        'fixedAngle': current.fixedAngle,
        'geometricDistortion': current.geometricDistortionEnabled,
        'grading': _liveMetalConfigFor(gradingTarget),
      });
      if (_disposed) return;

      final minExposure = (cfg['minExposure'] as num?)?.toDouble() ?? -2.0;
      final maxExposure = (cfg['maxExposure'] as num?)?.toDouble() ?? 2.0;
      final minZoom = (cfg['minZoom'] as num?)?.toDouble() ?? 1.0;
      final maxZoom = (cfg['maxZoom'] as num?)?.toDouble() ?? 8.0;
      final zoomLevel = (cfg['zoomLevel'] as num?)?.toDouble() ?? minZoom;
      final previewWidth =
          (cfg['previewWidth'] as num?)?.toDouble() ?? current.previewWidth;
      final previewHeight =
          (cfg['previewHeight'] as num?)?.toDouble() ?? current.previewHeight;
      final hasHardwareDepth = cfg['hasHardwareDepth'] == true;
      final rawCaps = cfg['capabilities'];
      final caps = rawCaps is Map
          ? ProCaptureCapabilities.fromMap(rawCaps)
          : current.proCapabilities;
      _lastAppliedZoom = zoomLevel;

      var nextOffset = 0.0;
      if (current.highlightMeteringEnabled && !current.manualExposureEnabled) {
        final bias = (-0.9).clamp(minExposure, maxExposure);
        unawaited(repo.nativeCameraSetExposureBias(bias));
        nextOffset = bias;
      } else if (!current.manualExposureEnabled) {
        unawaited(repo.nativeCameraSetExposureBias(0.0));
      }
      if (current.flashMode != FlashMode.off) {
        unawaited(repo.nativeCameraSetFlash('off'));
      }

      final latest = state.valueOrNull ?? current;
      state = AsyncData(
        _actualProfile(latest, cfg).copyWith(
          lensDirection: CameraLensDirection.back,
          activeBackLensIndex: optionIndex,
          flashMode: FlashMode.off,
          isAeAfLocked: false,
          exposureOffset: nextOffset,
          minExposure: minExposure,
          maxExposure: maxExposure,
          zoomLevel: zoomLevel,
          minZoom: minZoom,
          maxZoom: maxZoom,
          previewWidth: previewWidth,
          previewHeight: previewHeight,
          hasHardwareDepth: hasHardwareDepth,
          proCapabilities: caps,
          iso: latest.iso.clamp(caps.minIso, caps.maxIso).toDouble(),
          shutterSeconds: latest.shutterSeconds
              .clamp(caps.minShutterSeconds, caps.maxShutterSeconds)
              .toDouble(),
          clearFocusPoint: true,
        ),
      );
      await _reapplyManualControls();
    } finally {
      _isSwitchingProfile = false;
    }
  }

  /// Imports `.cube` files and selects the first one.
  ///
  /// Returns how many LUTs were added. The imported tone's matrix is only the
  /// preview approximation; the exact cube is used for photo, video and ProRes.
  Future<int> importCubeLuts() async {
    final current = state.valueOrNull;
    if (current == null) return 0;

    final repository = ref.read(cinemaCameraRepositoryProvider);
    final imported = await repository.importCubeLutsFromFilePicker();
    if (imported.isEmpty) return 0;

    final updatedTones = await repository.getAllTones();
    final selected = imported.first;

    final next = current.copyWith(
      tones: updatedTones,
      selectedTone: selected,
      intensity: 1.0,
      clearLiveDraft: true,
    );
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
    await repository.savePreferences(toneId: selected.id, intensity: 1.0);
    return imported.length;
  }

  /// Leading+trailing coalescer (~45ms = 22Hz) so live Shutter/ISO/WB/Focus
  /// sliders respond immediately on the first pixel moved AND track smoothly.
  void _queueManualSync(Future<void> Function() action) {
    if (_manualSyncTimer == null) {
      unawaited(action());
      _manualSyncTimer = Timer(const Duration(milliseconds: 45), () {
        _manualSyncTimer = null;
        final pending = _pendingManualSync;
        _pendingManualSync = null;
        if (pending != null) _queueManualSync(pending);
      });
      return;
    }
    _pendingManualSync = action;
  }

  Future<void> _runProAction(Future<void> Function() action) async {
    try {
      await action();
      _clearProError();
    } on PlatformException catch (error) {
      _setProError(error.message ?? 'Kamera menolak pengaturan manual ini.');
    } catch (error) {
      _setProError(_describeError(error));
    }
  }

  void _setProError(String message) {
    if (_disposed) return;
    final current = state.valueOrNull;
    if (current == null) return;
    state = AsyncData(current.copyWith(proControlError: message));
  }

  void _clearProError() {
    if (_disposed) return;
    final current = state.valueOrNull;
    if (current == null || current.proControlError == null) return;
    state = AsyncData(current.copyWith(clearProControlError: true));
  }

  // -------------------------------------------------------------- profiles

  CinemaCameraState _actualProfile(CinemaCameraState requested, Map<String, dynamic> cfg) {
    if (!requested.captureMode.isVideo) return requested.copyWith(digitalZoom: false);
    final short = (cfg['previewWidth'] as num?)?.toDouble() ?? 0;
    final long = (cfg['previewHeight'] as num?)?.toDouble() ?? 0;
    final offSpeed = (cfg['effectiveOffSpeedFps'] as num?)?.toInt() ?? 0;
    final fps = (cfg['effectiveCaptureFps'] as num?)?.toInt() ?? requested.frameRate.value;
    final resolution = short <= 0 ? requested.resolution
        : (long / short - 4 / 3).abs() < 0.05 ? CaptureResolution.openGate4x3
        : long >= 3800 ? CaptureResolution.uhd4K : CaptureResolution.fullHD;
    final rate = CaptureFrameRate.fromValue(offSpeed > 0 ? 24 : fps);
    final fallback = (requested.resolution != resolution && !requested.resolution.isMaxSensor) ||
        requested.acquisitionFps != fps || requested.offSpeedFps != offSpeed;
    _refreshAfterConfiguration();
    return requested.copyWith(
      resolution: resolution, frameRate: rate, offSpeedFps: offSpeed,
      digitalZoom: (cfg['zoomLevel'] as num? ?? 1) > 1.01,
      measuredFps: 0, measuredAngle: 0,
      sourceBits: (cfg['sourceBits'] as num?)?.toInt(),
      proControlError: fallback ? 'Camera · ${long.round()}×${short.round()} · $fps fps' : null,
      clearProControlError: !fallback,
    );
  }

  /// Highest bitrate the encoder can be pushed to without refusing the file.
  /// The stock plugin writes a very conservative stream, which is why 4K
  /// footage looked soft once you zoomed.
  int _videoBitrateFor(
    CaptureResolution resolution,
    CaptureFrameRate frameRate, {
    String bitrateTier = 'standard',
    int offSpeedFps = 0,
  }) {
    final int base;
    if (resolution == CaptureResolution.fullHD) {
      base = 30000000;
    } else if (resolution == CaptureResolution.openGate4x3) {
      base = 68000000;
    } else {
      base = 60000000;
    }
    final fpsScaled =
        (frameRate == CaptureFrameRate.fps60 || offSpeedFps >= 60)
            ? (base * 3 ~/ 2)
            : base;
    return switch (bitrateTier) {
      'high' => (fpsScaled * 3 ~/ 2).clamp(30000000, 140000000),
      'max' => (fpsScaled * 2).clamp(45000000, 180000000),
      _ => fpsScaled,
    };
  }

  /// Switches mode, resolution, frame rate, off-speed, or 48MP configuration
  /// directly on our owned single-session `NativeCinemaCameraEngine`.
  Future<void> applyCaptureProfile({
    CinemaCaptureMode? mode,
    CaptureResolution? resolution,
    CaptureFrameRate? frameRate,
    bool? hiRes48MP,
    int? offSpeedFps,
  }) async {
    final current = state.valueOrNull;
    if (current == null || _isSwitchingProfile) return;
    if (current.isRecordingVideo ||
        _nativeRecording ||
        _proResRecording ||
        current.isCapturing) {
      return;
    }

    final nextMode = mode ?? current.captureMode;
    var nextResolution = resolution ?? current.resolution;
    var nextFrameRate = frameRate ?? current.frameRate;
    var nextOffSpeed = offSpeedFps ?? current.offSpeedFps;
    if (offSpeedFps != null && nextOffSpeed >= 60 && nextResolution.isOpenGate) {
      // Off-speed 60/120fps slow-mo requires 16:9 high-speed sensor format (not 30fps Open Gate).
      nextResolution = CaptureResolution.uhd4K;
    } else if (resolution != null && nextResolution.isOpenGate) {
      nextOffSpeed = 0;
    }
    // Open Gate 4032x3024 native sensor readout caps at 30fps on iOS hardware.
    if (nextMode.isVideo &&
        nextResolution.isOpenGate &&
        nextFrameRate == CaptureFrameRate.fps60) {
      nextFrameRate = CaptureFrameRate.fps30;
    }
    if (nextOffSpeed >= 60) {
      nextFrameRate = CaptureFrameRate.fps24;
    }
    final nextHiRes = hiRes48MP ?? current.hiRes48MP;

    _isSwitchingProfile = true;
    final switched = current.copyWith(
      captureMode: nextMode,
      resolution: nextResolution,
      frameRate: nextFrameRate,
      hiRes48MP: nextHiRes,
      offSpeedFps: nextOffSpeed,
      cinematicRackedToBg: false,
    );
    state = AsyncData(switched);

    try {
      final repo = ref.read(cinemaCameraRepositoryProvider);
      final activeLens = current.backLenses.isNotEmpty
          ? current.backLenses[current.activeBackLensIndex
              .clamp(0, current.backLenses.length - 1)]
          : null;
      final cfg = await repo.nativeCameraConfigure(<String, dynamic>{
        'mode': nextMode.name,
        'resolution': nextResolution.name,
        'fps': nextFrameRate.value,
        'offSpeedFps': nextMode.isVideo ? nextOffSpeed : 0,
        'position':
            current.lensDirection == CameraLensDirection.front ? 'front' : 'back',
        if (activeLens != null &&
            current.lensDirection == CameraLensDirection.back) ...<String, dynamic>{
          'lensId': activeLens.id,
          'initialZoom': activeLens.initialZoom,
        },
        'hiRes48MP': nextHiRes,
        'antiFlicker': current.antiFlickerMode,
        'stabilizationMode': current.stabilizationMode,
        'gyroflowEnabled': current.gyroflowEnabled,
        'fixedAngle': current.fixedAngle,
        'geometricDistortion': current.geometricDistortionEnabled,
        'grading': _liveMetalConfigFor(switched),
      });
      if (_disposed) return;

      final minExposure = (cfg['minExposure'] as num?)?.toDouble() ?? -2.0;
      final maxExposure = (cfg['maxExposure'] as num?)?.toDouble() ?? 2.0;
      final minZoom = (cfg['minZoom'] as num?)?.toDouble() ?? 1.0;
      final maxZoom = (cfg['maxZoom'] as num?)?.toDouble() ?? 8.0;
      final zoomLevel = (cfg['zoomLevel'] as num?)?.toDouble() ?? minZoom;
      final previewWidth =
          (cfg['previewWidth'] as num?)?.toDouble() ?? current.previewWidth;
      final previewHeight =
          (cfg['previewHeight'] as num?)?.toDouble() ?? current.previewHeight;
      final hasHardwareDepth = cfg['hasHardwareDepth'] == true;
      final actualOffSpeed = nextMode.isVideo
          ? ((cfg['effectiveOffSpeedFps'] as num?)?.toInt() ?? 0)
          : nextOffSpeed;
      final rawCaps = cfg['capabilities'];
      final caps = rawCaps is Map
          ? ProCaptureCapabilities.fromMap(rawCaps)
          : current.proCapabilities;
      _lastAppliedZoom = zoomLevel;

      var nextOffset = 0.0;
      if (current.highlightMeteringEnabled && !current.manualExposureEnabled) {
        final bias = (-0.9).clamp(minExposure, maxExposure);
        unawaited(repo.nativeCameraSetExposureBias(bias));
        nextOffset = bias;
      } else if (!current.manualExposureEnabled) {
        unawaited(repo.nativeCameraSetExposureBias(0.0));
      }

      final latest = state.valueOrNull ?? switched;
      final synced = _actualProfile(latest, cfg).copyWith(
        captureMode: nextMode,
        hiRes48MP: nextHiRes,
        offSpeedFps: actualOffSpeed,
        isAeAfLocked: false,
        exposureOffset: nextOffset,
        minExposure: minExposure,
        maxExposure: maxExposure,
        zoomLevel: zoomLevel,
        minZoom: minZoom,
        maxZoom: maxZoom,
        previewWidth: previewWidth,
        previewHeight: previewHeight,
        hasHardwareDepth: hasHardwareDepth,
        proCapabilities: caps,
        iso: latest.iso.clamp(caps.minIso, caps.maxIso).toDouble(),
        shutterSeconds: latest.shutterSeconds
            .clamp(caps.minShutterSeconds, caps.maxShutterSeconds)
            .toDouble(),
        clearFocusPoint: true,
      );
      state = AsyncData(synced);
      await _persistCaptureSettings(synced.resolution, synced.frameRate);
      await _reapplyManualControls();

      unawaited(
        repo.setDopTelemetry(
          horizon: synced.horizonLevelEnabled,
          audio: synced.audioMeterEnabled && synced.captureMode.isVideo,
        ),
      );
    } catch (error) {
      if (!_disposed) {
        final latest = state.valueOrNull ?? current;
        state = AsyncData(
          latest.copyWith(
            captureMode: current.captureMode,
            resolution: current.resolution,
            frameRate: current.frameRate,
            hiRes48MP: current.hiRes48MP,
            offSpeedFps: current.offSpeedFps,
          ),
        );
      }
      rethrow;
    } finally {
      _isSwitchingProfile = false;
    }
  }

  Future<void> _persistCaptureSettings(
    CaptureResolution resolution,
    CaptureFrameRate frameRate,
  ) async {
    try {
      await ref.read(cinemaCameraRepositoryProvider).saveCaptureSettings(
            resolution: resolution.name,
            frameRate: frameRate.value,
          );
    } catch (_) {
      // Preferences are best effort; the session already runs correctly.
    }
  }

  Future<void> setCaptureMode(CinemaCaptureMode mode) {
    return applyCaptureProfile(mode: mode);
  }

  Future<void> setResolution(CaptureResolution resolution) {
    return applyCaptureProfile(resolution: resolution);
  }

  Future<void> setFrameRate(CaptureFrameRate frameRate) {
    return applyCaptureProfile(frameRate: frameRate);
  }

  // ------------------------------------------------------------------ zoom

  Future<void> setZoomLevel(double target) async {
    final current = state.valueOrNull;
    if (current == null) return;

    final clamped = target.clamp(current.minZoom, current.maxZoom);
    if ((clamped - current.zoomLevel).abs() > 0.001) {
      state = AsyncData(current.copyWith(zoomLevel: clamped, digitalZoom: clamped > 1.01));
    }
    if ((clamped - _lastAppliedZoom).abs() < 0.004) return;

    _lastAppliedZoom = clamped;
    unawaited(
      ref.read(cinemaCameraRepositoryProvider).nativeCameraSetZoom(clamped),
    );
  }

  Future<void> resetZoom() =>
      setZoomLevel(state.valueOrNull?.activeLensInitialZoom ?? 1.0);

  // ------------------------------------------------------------ tones etc.

  void selectTone(CinemaTone tone) {
    final current = state.valueOrNull;
    if (current == null || _nativeRecording || current.isRecordingVideo) return;

    final next = current.copyWith(
      selectedTone: tone,
      clearLiveDraft: true,
      clearActiveRecipeSlot: true,
    );
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
    ref.read(cinemaCameraRepositoryProvider).savePreferences(
          toneId: tone.id,
          intensity: current.intensity,
        );
  }

  void setIntensity(double value) {
    final current = state.valueOrNull;
    if (current == null || _nativeRecording || current.isRecordingVideo) return;

    final clamped = value.clamp(0.0, 1.0);
    // A leftover custom-tone draft would otherwise keep the viewfinder on the
    // draft matrix, making the intensity slider look dead.
    final next = current.copyWith(intensity: clamped, clearLiveDraft: true);
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
    _prefsSaveTimer?.cancel();
    _prefsSaveTimer = Timer(const Duration(milliseconds: 350), () {
      if (_disposed) return;
      final latest = state.valueOrNull;
      if (latest == null) return;
      unawaited(
        ref.read(cinemaCameraRepositoryProvider).savePreferences(
              toneId: latest.selectedTone.id,
              intensity: latest.intensity,
            ),
      );
    });
  }

  void updateLiveCustomDraft(CustomGradeParameters? draft) {
    final current = state.valueOrNull;
    if (current == null) return;
    final next = draft == null
        ? current.copyWith(clearLiveDraft: true)
        : current.copyWith(liveDraftParameters: draft);
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
  }

  Future<void> createAndSelectCustomTone({
    required String name,
    required String filmReference,
    required int accentColorHex,
    required CustomGradeParameters parameters,
  }) async {
    final current = state.valueOrNull;
    if (current == null) return;

    final newTone = CinemaTone(
      id: 'custom_${DateTime.now().millisecondsSinceEpoch}',
      name: name.trim().toUpperCase(),
      filmReference: filmReference.trim().isEmpty
          ? 'Custom 24fps LUT'
          : filmReference.trim(),
      description:
          'Custom preset (Exp ${parameters.exposure.toStringAsFixed(1)}, Con ${parameters.contrast.toStringAsFixed(2)}, Sat ${parameters.saturation.toStringAsFixed(2)})',
      accentColorHex: accentColorHex,
      matrix: ColorMatrixBuilder.build(parameters),
      isCustom: true,
    );

    final repository = ref.read(cinemaCameraRepositoryProvider);
    await repository.saveCustomTone(newTone);
    final updatedTones = await repository.getAllTones();
    if (_disposed) return;
    final latest = state.valueOrNull ?? current;
    final next = latest.copyWith(
      tones: updatedTones,
      selectedTone: newTone,
      intensity: 1.0,
      clearLiveDraft: true,
    );
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
    await repository.savePreferences(toneId: newTone.id, intensity: 1.0);
  }

  Future<void> deleteCustomTone(String toneId) async {
    final current = state.valueOrNull;
    if (current == null) return;

    final repository = ref.read(cinemaCameraRepositoryProvider);
    await repository.deleteCustomTone(toneId);
    final updatedTones = await repository.getAllTones();
    if (_disposed) return;
    final latest = state.valueOrNull ?? current;

    final wasActive = latest.selectedTone.id == toneId;
    final fallbackTone = wasActive ? updatedTones.first : latest.selectedTone;
    final next = latest.copyWith(
      tones: updatedTones,
      selectedTone: fallbackTone,
    );
    state = AsyncData(next);
    if (wasActive) {
      _syncLiveMetalIfActive(next);
      unawaited(
        repository.savePreferences(
          toneId: fallbackTone.id,
          intensity: latest.intensity,
        ),
      );
    }
  }

  String getToneJsonString(CinemaTone tone) {
    return ref
        .read(cinemaCameraRepositoryProvider)
        .buildPresetJsonString([tone]);
  }

  Future<void> exportSingleTone(CinemaTone tone,
      {Rect? shareOriginRect}) async {
    await ref.read(cinemaCameraRepositoryProvider).exportTonesViaShareSheet(
      [tone],
      shareOriginRect: shareOriginRect,
    );
  }

  Future<void> exportAllCustomTones({Rect? shareOriginRect}) async {
    final current = state.valueOrNull;
    if (current == null) return;
    final customTones = current.tones.where((t) => t.isCustom).toList();
    await ref.read(cinemaCameraRepositoryProvider).exportTonesViaShareSheet(
          customTones,
          shareOriginRect: shareOriginRect,
        );
  }

  Future<int> importTonesFromFile() async {
    final current = state.valueOrNull;
    if (current == null) return 0;

    final repository = ref.read(cinemaCameraRepositoryProvider);
    final imported = await repository.importTonesFromFilePicker();
    if (imported.isEmpty || _disposed) return 0;

    final updatedTones = await repository.getAllTones();
    if (_disposed) return 0;
    final latest = state.valueOrNull ?? current;
    final newlySelected = imported.first;
    final next = latest.copyWith(
      tones: updatedTones,
      selectedTone: newlySelected,
      intensity: 1.0,
      clearLiveDraft: true,
    );
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
    await repository.savePreferences(toneId: newlySelected.id, intensity: 1.0);
    return imported.length;
  }

  Future<int> importTonesFromJsonText(String rawJson) async {
    final current = state.valueOrNull;
    if (current == null) return 0;

    final repository = ref.read(cinemaCameraRepositoryProvider);
    final imported = await repository.importTonesFromJsonString(rawJson);
    if (imported.isEmpty || _disposed) return 0;

    final updatedTones = await repository.getAllTones();
    if (_disposed) return 0;
    final latest = state.valueOrNull ?? current;
    final newlySelected = imported.first;
    final next = latest.copyWith(
      tones: updatedTones,
      selectedTone: newlySelected,
      intensity: 1.0,
      clearLiveDraft: true,
    );
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
    await repository.savePreferences(toneId: newlySelected.id, intensity: 1.0);
    return imported.length;
  }

  void toggleAnamorphicRatio() {
    final current = state.valueOrNull;
    if (current == null || current.isRecordingVideo) return;
    final next =
        current.copyWith(isAnamorphicRatio: !current.isAnamorphicRatio);
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
  }

  void toggleGrid() {
    final current = state.valueOrNull;
    if (current == null) return;
    state = AsyncData(current.copyWith(showGrid: !current.showGrid));
  }

  Future<void> cycleFlashMode() async {
    final current = state.valueOrNull;
    if (current == null || current.lensDirection == CameraLensDirection.front) {
      return;
    }

    final nextMode = switch (current.flashMode) {
      FlashMode.off => FlashMode.auto,
      FlashMode.auto => FlashMode.torch,
      _ => FlashMode.off,
    };

    await ref
        .read(cinemaCameraRepositoryProvider)
        .nativeCameraSetFlash(nextMode.name);
    if (_disposed) return;
    final latest = state.valueOrNull ?? current;
    state = AsyncData(latest.copyWith(flashMode: nextMode));
  }

  Future<void> setExposureOffset(double offset) async {
    final current = state.valueOrNull;
    if (current == null) return;

    final clamped = offset.clamp(current.minExposure, current.maxExposure);
    if ((clamped - current.exposureOffset).abs() > 0.005) {
      state = AsyncData(current.copyWith(exposureOffset: clamped));
    }
    if (_evBiasTimer == null) {
      unawaited(
        ref
            .read(cinemaCameraRepositoryProvider)
            .nativeCameraSetExposureBias(clamped),
      );
      _evBiasTimer = Timer(const Duration(milliseconds: 33), () {
        _evBiasTimer = null;
        final pending = _pendingEvBias;
        _pendingEvBias = null;
        if (pending != null && !_disposed) {
          unawaited(
            ref
                .read(cinemaCameraRepositoryProvider)
                .nativeCameraSetExposureBias(pending),
          );
        }
      });
    } else {
      _pendingEvBias = clamped;
    }
  }

  Future<void> setFocusPoint(
    Offset normalizedPoint,
    Offset screenTapPosition,
  ) async {
    final current = state.valueOrNull;
    if (current == null) return;

    final wantsFocus = !current.manualFocusEnabled;
    final wantsExposure = !current.manualExposureEnabled;
    if (!wantsFocus && !wantsExposure) return;

    await ref
        .read(cinemaCameraRepositoryProvider)
        .nativeCameraSetFocusPoint(
          x: normalizedPoint.dx,
          y: normalizedPoint.dy,
          focus: wantsFocus,
          exposure: wantsExposure,
        );

    if (_disposed) return;
    final nowState = state.valueOrNull ?? current;
    state = AsyncData(
      nowState.copyWith(
        focusPoint: screenTapPosition,
        lastFocusNormalized: normalizedPoint,
        isAeAfLocked: false,
      ),
    );
    _focusIndicatorTimer?.cancel();
    _focusIndicatorTimer = Timer(const Duration(milliseconds: 1400), () {
      final latest = state.valueOrNull;
      if (latest != null && !latest.isAeAfLocked) {
        state = AsyncData(latest.copyWith(clearFocusPoint: true));
      }
    });
  }

  /// Long-Press AE/AF Lock on the viewfinder: locks focus & exposure solidly
  /// at the tapped subject until the user taps again or taps the lock badge.
  Future<void> lockAeAf(
    Offset normalizedPoint,
    Offset screenTapPosition,
  ) async {
    final current = state.valueOrNull;
    if (current == null) return;
    _focusIndicatorTimer?.cancel();
    await ref.read(cinemaCameraRepositoryProvider).nativeCameraSetAeAfLock(
          locked: true,
          x: normalizedPoint.dx,
          y: normalizedPoint.dy,
        );
    if (_disposed) return;
    final latest = state.valueOrNull ?? current;
    state = AsyncData(
      latest.copyWith(
        isAeAfLocked: true,
        focusPoint: screenTapPosition,
        lastFocusNormalized: normalizedPoint,
      ),
    );
  }

  Future<void> unlockAeAf() async {
    final current = state.valueOrNull;
    if (current == null || !current.isAeAfLocked) return;
    await ref.read(cinemaCameraRepositoryProvider).nativeCameraSetAeAfLock(
          locked: false,
          x: 0.5,
          y: 0.5,
        );
    if (_disposed) return;
    final latest = state.valueOrNull ?? current;
    state = AsyncData(
      latest.copyWith(isAeAfLocked: false, clearFocusPoint: true),
    );
  }

  void toggleFavoriteTone(String toneId) {
    final current = state.valueOrNull;
    if (current == null || toneId == 'standard') return;
    final nextFavs = Set<String>.from(current.favoriteToneIds);
    if (nextFavs.contains(toneId)) {
      nextFavs.remove(toneId);
    } else {
      nextFavs.add(toneId);
    }
    state = AsyncData(current.copyWith(favoriteToneIds: nextFavs));
    unawaited(
      ref.read(cinemaCameraRepositoryProvider).saveFavoriteToneIds(nextFavs),
    );
  }

  void toggleSplitCompare() {
    final current = state.valueOrNull;
    if (current == null) return;
    final next = current.copyWith(
      splitCompareEnabled: !current.splitCompareEnabled,
    );
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
  }

  void toggleZenMode() {
    final current = state.valueOrNull;
    if (current == null) return;
    state = AsyncData(current.copyWith(zenModeEnabled: !current.zenModeEnabled));
  }

  void cycleTimelapseInterval() {
    final current = state.valueOrNull;
    if (current == null || current.isRecordingVideo) return;
    const steps = <double>[0.0, 1.0, 2.0, 5.0, 10.0];
    final idx = steps.indexWhere((s) => (s - current.timelapseInterval).abs() < 0.1);
    final next = steps[(idx + 1) % steps.length];
    state = AsyncData(current.copyWith(timelapseInterval: next));
  }

  void setTimelapseInterval(double seconds) {
    final current = state.valueOrNull;
    if (current == null || current.isRecordingVideo) return;
    state = AsyncData(current.copyWith(timelapseInterval: seconds.clamp(0.0, 30.0)));
  }

  void setCameraWatermark({
    String? style,
    String? theme,
    bool? dateStamp,
  }) {
    final current = state.valueOrNull;
    if (current == null) return;
    final next = current.copyWith(
      watermarkStyle: style ?? current.watermarkStyle,
      watermarkTheme: theme ?? current.watermarkTheme,
      watermarkDateStamp: dateStamp ?? current.watermarkDateStamp,
    );
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
    unawaited(
      ref.read(cinemaCameraRepositoryProvider).saveCameraWatermarkSettings(
            style: style,
            theme: theme,
            dateStamp: dateStamp,
          ),
    );
  }

  Future<void> setPhotographerSignature(String signature) async {
    final current = state.valueOrNull;
    if (current == null) return;
    final trimmed = signature.trim();
    final next = current.copyWith(photographerSignature: trimmed);
    state = AsyncData(next);
    _syncLiveMetalIfActive(next);
    await ref
        .read(cinemaCameraRepositoryProvider)
        .savePhotographerSignature(trimmed);
  }

  Future<void> togglePauseVideoRecording() async {
    final current = state.valueOrNull;
    if (current == null || !current.isRecordingVideo) return;
    final repo = ref.read(cinemaCameraRepositoryProvider);
    if (current.isRecordingPaused) {
      await repo.nativeCameraResumeVideo();
      if (_disposed) return;
      final latest = state.valueOrNull ?? current;
      state = AsyncData(latest.copyWith(isRecordingPaused: false));
    } else {
      await repo.nativeCameraPauseVideo();
      if (_disposed) return;
      final latest = state.valueOrNull ?? current;
      state = AsyncData(latest.copyWith(isRecordingPaused: true));
    }
  }

  void _refreshAfterConfiguration() {
    Future<void>.delayed(const Duration(milliseconds: 450), () {
      if (!_disposed) unawaited(refreshStorageInfo());
    });
  }

  Future<void> refreshStorageInfo() async {
    if (_disposed) return;
    final info =
        await ref.read(cinemaCameraRepositoryProvider).nativeCameraHealthInfo();
    final current = state.valueOrNull;
    if (_disposed || current == null) return;
    final data = info.data;
    final stab = (data['stabilization'] as num?)?.toInt();
    state = AsyncData(
      current.copyWith(
        sourceBits: (data['sourceBits'] as num?)?.toInt(),
        measuredFps: (data['measuredFps'] as num?)?.toDouble(),
        measuredAngle: (data['angle'] as num?)?.toDouble(),
        exposureLimited: data['limited'] == true,
        videoStabilizationActive: stab == null ? null : stab > 0,
        videoStabilizationMode: stab,
        freeStorageMB: info.freeMB > 0 ? info.freeMB : current.freeStorageMB,
        thermalState: info.thermalState,
        droppedFrames: info.droppedFrames,
      ),
    );
  }

  /// Resets any active `C1`–`C4` recipe cleanly back to Standard Photo/Video defaults.
  Future<void> resetRecipeToStandard() async {
    final current = state.valueOrNull;
    if (current == null ||
        current.isRecordingVideo ||
        _nativeRecording ||
        _proResRecording ||
        _isSwitchingProfile) {
      return;
    }
    final stdTone = current.tones.firstWhere(
      (t) => t.id == 'standard',
      orElse: () => current.tones.first,
    );
    final repo = ref.read(cinemaCameraRepositoryProvider);
    selectTone(stdTone);
    setIntensity(1.0);
    setFrameFormat(CameraFrameFormat.full);
    setProcessZeroEnabled(false);
    setNightStack(false);
    setHeif10Bit(false);
    unawaited(repo.saveHiRes48MP(false));
    await setHighlightMeteringEnabled(false);
    if (current.manualExposureEnabled) {
      await setManualExposureEnabled(false);
    }
    if (current.manualWhiteBalanceEnabled) {
      await setManualWhiteBalanceEnabled(false);
    }
    if (current.manualFocusEnabled) {
      await setManualFocusEnabled(false);
    }
    await setExposureOffset(0.0);
    if (current.hiRes48MP ||
        current.captureMode != CinemaCaptureMode.photo ||
        current.resolution != CaptureResolution.uhd4K ||
        current.frameRate != CaptureFrameRate.fps24) {
      await applyCaptureProfile(
        mode: CinemaCaptureMode.photo,
        resolution: CaptureResolution.uhd4K,
        frameRate: CaptureFrameRate.fps24,
        hiRes48MP: false,
      );
    }
    final latest = state.valueOrNull;
    if (!_disposed && latest != null) {
      state = AsyncData(latest.copyWith(clearActiveRecipeSlot: true));
    }
  }

  /// Recalls a saved Fujifilm-style recipe (`C1`–`C4`) in 1 tap.
  /// Tapping the already-active recipe slot toggles it OFF back to Standard!
  /// Returns `true` when activated, `false` when toggled off.
  Future<bool> applyRecipe(int slot) async {
    final current = state.valueOrNull;
    if (current == null ||
        current.isRecordingVideo ||
        _nativeRecording ||
        _proResRecording ||
        _isSwitchingProfile) {
      return false;
    }
    if (current.activeRecipeSlot == slot) {
      await resetRecipeToStandard();
      return false;
    }
    final recipe = current.recipes.firstWhere(
      (r) => r.slot == slot,
      orElse: () => CameraRecipe.defaults.first,
    );
    final targetTone = current.tones.firstWhere(
      (t) => t.id == recipe.toneId,
      orElse: () => current.selectedTone,
    );
    final targetMode =
        recipe.isVideo ? CinemaCaptureMode.video24fps : CinemaCaptureMode.photo;
    final targetRes = CaptureResolution.values.firstWhere(
      (r) => r.name == recipe.resolutionName,
      orElse: () =>
          recipe.isVideo ? CaptureResolution.uhd4K : CaptureResolution.maxSensor,
    );
    final targetFps = CaptureFrameRate.fromValue(recipe.fps);
    final targetFrame = recipe.frameFormat;
    final repo = ref.read(cinemaCameraRepositoryProvider);

    selectTone(targetTone);
    setIntensity(recipe.intensity);
    setFrameFormat(targetFrame);
    setProcessZeroEnabled(recipe.processZero);
    setNightStack(recipe.nightStack);
    setHeif10Bit(recipe.heif10Bit);
    unawaited(repo.saveHiRes48MP(recipe.hiRes48MP));
    await setHighlightMeteringEnabled(recipe.highlightMetering);

    final needsSessionRebuild = targetMode != current.captureMode ||
        targetRes != current.resolution ||
        (recipe.isVideo && targetFps != current.frameRate) ||
        recipe.hiRes48MP != current.hiRes48MP;
    if (needsSessionRebuild) {
      await applyCaptureProfile(
        mode: targetMode,
        resolution: targetRes,
        frameRate: recipe.isVideo ? targetFps : current.frameRate,
        hiRes48MP: recipe.hiRes48MP,
      );
    }
    final latest = state.valueOrNull;
    if (!_disposed && latest != null) {
      state = AsyncData(latest.copyWith(activeRecipeSlot: slot));
    }
    return true;
  }

  /// Overwrites recipe slot `C1`–`C4` with the current camera configuration.
  Future<CameraRecipe?> saveCurrentToRecipe(int slot, {String? name}) async {
    final current = state.valueOrNull;
    if (current == null) return null;
    final cleanName = (name != null && name.trim().isNotEmpty)
        ? name.trim().toUpperCase()
        : current.selectedTone.name.toUpperCase().split(' ').take(2).join(' ');
    final updatedRecipe = CameraRecipe(
      slot: slot,
      name: cleanName,
      isVideo: current.captureMode.isVideo,
      toneId: current.selectedTone.id,
      intensity: current.intensity,
      frameFormatName: current.frameFormat.name,
      resolutionName: current.resolution.name,
      fps: current.frameRate.value,
      processZero: current.processZeroEnabled,
      nightStack: current.nightStack,
      hiRes48MP: current.hiRes48MP,
      heif10Bit: current.heif10Bit,
      highlightMetering: current.highlightMeteringEnabled,
    );
    final nextList = current.recipes
        .map((r) => r.slot == slot ? updatedRecipe : r)
        .toList(growable: false);
    state = AsyncData(
      current.copyWith(recipes: nextList, activeRecipeSlot: slot),
    );
    await ref.read(cinemaCameraRepositoryProvider).saveCameraRecipes(nextList);
    return updatedRecipe;
  }

  Future<void> switchCamera() async {
    final current = state.valueOrNull;
    if (current == null ||
        current.isRecordingVideo ||
        _nativeRecording ||
        _proResRecording ||
        current.isCapturing ||
        _isSwitchingProfile) {
      return;
    }

    final targetDirection = current.lensDirection == CameraLensDirection.back
        ? CameraLensDirection.front
        : CameraLensDirection.back;
    final gradingTarget = current.copyWith(lensDirection: targetDirection);

    _isSwitchingProfile = true;
    try {
      final repo = ref.read(cinemaCameraRepositoryProvider);
      final activeLens = current.backLenses.isNotEmpty
          ? current.backLenses[current.activeBackLensIndex
              .clamp(0, current.backLenses.length - 1)]
          : null;
      final cfg = await repo.nativeCameraConfigure(<String, dynamic>{
        'mode': current.captureMode.name,
        'resolution': current.resolution.name,
        'fps': current.frameRate.value,
        'offSpeedFps': current.captureMode.isVideo ? current.offSpeedFps : 0,
        'position':
            targetDirection == CameraLensDirection.front ? 'front' : 'back',
        if (targetDirection == CameraLensDirection.back &&
            activeLens != null) ...<String, dynamic>{
          'lensId': activeLens.id,
          'initialZoom': activeLens.initialZoom,
        },
        'hiRes48MP': current.hiRes48MP,
        'antiFlicker': current.antiFlickerMode,
        'stabilizationMode': current.stabilizationMode,
        'gyroflowEnabled': current.gyroflowEnabled,
        'fixedAngle': current.fixedAngle,
        'geometricDistortion': current.geometricDistortionEnabled,
        'grading': _liveMetalConfigFor(gradingTarget),
      });
      if (_disposed) return;

      final minExposure = (cfg['minExposure'] as num?)?.toDouble() ?? -2.0;
      final maxExposure = (cfg['maxExposure'] as num?)?.toDouble() ?? 2.0;
      final minZoom = (cfg['minZoom'] as num?)?.toDouble() ?? 1.0;
      final maxZoom = (cfg['maxZoom'] as num?)?.toDouble() ?? 8.0;
      final zoomLevel = (cfg['zoomLevel'] as num?)?.toDouble() ?? minZoom;
      final previewWidth =
          (cfg['previewWidth'] as num?)?.toDouble() ?? current.previewWidth;
      final previewHeight =
          (cfg['previewHeight'] as num?)?.toDouble() ?? current.previewHeight;
      final hasHardwareDepth = cfg['hasHardwareDepth'] == true;
      final rawCaps = cfg['capabilities'];
      final caps = rawCaps is Map
          ? ProCaptureCapabilities.fromMap(rawCaps)
          : current.proCapabilities;
      _lastAppliedZoom = zoomLevel;

      var nextOffset = 0.0;
      if (current.highlightMeteringEnabled && !current.manualExposureEnabled) {
        final bias = (-0.9).clamp(minExposure, maxExposure);
        unawaited(repo.nativeCameraSetExposureBias(bias));
        nextOffset = bias;
      } else if (!current.manualExposureEnabled) {
        unawaited(repo.nativeCameraSetExposureBias(0.0));
      }
      if (current.flashMode != FlashMode.off) {
        unawaited(repo.nativeCameraSetFlash('off'));
      }

      final latest = state.valueOrNull ?? current;
      state = AsyncData(
        _actualProfile(latest, cfg).copyWith(
          lensDirection: targetDirection,
          flashMode: FlashMode.off,
          isAeAfLocked: false,
          exposureOffset: nextOffset,
          minExposure: minExposure,
          maxExposure: maxExposure,
          zoomLevel: zoomLevel,
          minZoom: minZoom,
          maxZoom: maxZoom,
          previewWidth: previewWidth,
          previewHeight: previewHeight,
          hasHardwareDepth: hasHardwareDepth,
          proCapabilities: caps,
          iso: latest.iso.clamp(caps.minIso, caps.maxIso).toDouble(),
          shutterSeconds: latest.shutterSeconds
              .clamp(caps.minShutterSeconds, caps.maxShutterSeconds)
              .toDouble(),
          clearFocusPoint: true,
        ),
      );
      await _reapplyManualControls();
    } finally {
      _isSwitchingProfile = false;
    }
  }

  Future<PhotoCaptureResult?> captureAndSavePhoto() async {
    final current = state.valueOrNull;
    if (current == null || current.isCapturing || _isSwitchingProfile) {
      return null;
    }

    state = AsyncData(current.copyWith(isCapturing: true));

    try {
      final repository = ref.read(cinemaCameraRepositoryProvider);
      final toneId =
          current.selectedTone.isCustom ? null : current.selectedTone.id;

      final gradedBytes = await repository.nativeCameraCapturePhoto(
        <String, dynamic>{
          'matrix': current.captureColorMatrix,
          'toneId': toneId,
          'intensity': current.intensity,
          'look': current.nativeLook,
          'anamorphic': current.isAnamorphicRatio,
          'anamorphicCrop': current.anamorphicCrop,
          'frameAspectRatio': current.effectiveFrameAspectRatio,
          'desqueeze': current.anamorphicDesqueeze,
          'appleLogInput': current.appleLogEnabled,
          'cineLog': current.cineLogEnabled,
          'processZero': current.processZeroEnabled,
          'saveDngRaw': current.saveDngRaw,
          'nightStack': current.nightStack,
          'heif10Bit': current.heif10Bit,
          'hiRes48MP': current.hiRes48MP,
          'portraitMode': false,
          'watermarkStyle': current.watermarkStyle,
          'watermarkTheme': current.watermarkTheme,
          'watermarkDateStamp': current.watermarkDateStamp,
          'watermarkText': current.photographerSignature.isNotEmpty
              ? current.photographerSignature
              : (current.selectedTone.id == 'standard'
                  ? ''
                  : current.selectedTone.name),
          'quality': 0.96,
        },
      );

      String? warning;
      String? storedPath;
      try {
        final stored = await repository.storePhoto(
          jpegBytes: gradedBytes,
          toneId: current.selectedTone.id,
          toneName: current.selectedTone.name,
          intensity: current.intensity,
          isAnamorphic: current.isAnamorphicRatio,
        );
        storedPath = stored.path;
      } catch (error) {
        warning = AppStrings.tSys(
          'Photo not added to CineLens gallery: ${_describeError(error)}',
          'Foto tidak masuk galeri CineLens: ${_describeError(error)}',
        );
      }

      // When 10-bit HEIF is enabled, native Swift (`renderGradedStill`) already
      // saves the single true 10-bit Display P3 `.heic` master (with automatic
      // JPEG fallback) directly to Apple Photos — skip the duplicate 8-bit JPEG
      // copy so Apple Photos never receives 2 copies of the same shot!
      if (!current.heif10Bit) {
        try {
          await repository.saveImageToIosGallery(gradedBytes);
        } catch (error) {
          final message = AppStrings.tSys(
            'Failed to save to Apple Photos: ${_describeError(error)}',
            'Gagal menyimpan ke Apple Photos: ${_describeError(error)}',
          );
          warning = warning == null ? message : '$warning · $message';
        }
      }

      final latest = state.valueOrNull ?? current;
      state = AsyncData(
        latest.copyWith(
          isCapturing: false,
          latestGalleryThumbPath: storedPath ?? latest.latestGalleryThumbPath,
        ),
      );
      return PhotoCaptureResult(
        bytes: gradedBytes,
        filePath: storedPath,
        warning: warning,
      );
    } catch (e) {
      final latest = state.valueOrNull ?? current;
      state = AsyncData(latest.copyWith(isCapturing: false));
      rethrow;
    }
  }

  // ------------------------------------------------------- video recording

  Future<void> startVideo24fpsRecording() async {
    final current = state.valueOrNull;
    if (current == null || current.isRecordingVideo || _nativeRecording || current.isProcessingVideo || _isSwitchingProfile) {
      return;
    }

    // Unified single-session Native Swift recorder for BOTH HEVC Display P3 AND
    // ProRes 422 `.mov` — eliminates dual AVCaptureSession audio collisions,
    // delegate hijacking, and unstoppable ProRes hangs!
    final useProRes = current.isProResVideoCodec &&
        current.proCapabilities.supportsProRes;
    final effectiveCodec = useProRes
        ? (current.videoCodec.startsWith('prores_')
            ? current.videoCodec
            : 'prores_422')
        : (current.videoCodec.startsWith('prores_')
            ? 'hevc10'
            : current.videoCodec);
    final burnLut = current.isBurnLutForVideoRecording;
    final effectiveOffSpeed =
        current.timelapseInterval > 0 ? 0 : current.offSpeedFps;
    final playbackFps =
        effectiveOffSpeed >= 60 ? 24 : current.frameRate.value;

    final repo = ref.read(cinemaCameraRepositoryProvider);
    _proResRecording = false;
    _nativeRecording = true;
    recordingDurationNotifier.value = Duration.zero;
    try {
      await repo.nativeCameraStartVideo(<String, dynamic>{
        'fps': playbackFps,
        'bitrate': _videoBitrateFor(
          current.resolution,
          current.frameRate,
          bitrateTier: current.bitrateTier,
          offSpeedFps: effectiveOffSpeed,
        ),
        'videoCodec': effectiveCodec,
        'proRes': useProRes,
        'burnLut': burnLut,
        'offSpeedFps': effectiveOffSpeed,
        'audioFormat': current.audioFormat,
        'audioStereo': current.audioStereo,
        'cineLog': current.cineLogEnabled,
        'gyroflowEnabled': current.gyroflowEnabled,
        'timelapseInterval': current.timelapseInterval,
        'grading': _liveMetalConfigFor(current),
      });
    } catch (error) {
      _nativeRecording = false;
      _recordingTimer?.cancel();
      recordingDurationNotifier.value = Duration.zero;
      _writeRecordingStopped();
      rethrow;
    }

    if (_disposed || !_nativeRecording) return;
    final latest = state.valueOrNull ?? current;
    state = AsyncData(
      latest.copyWith(
        isRecordingVideo: true,
        isRecordingPaused: false,
        isProcessingVideo: false,
        recordingDuration: Duration.zero,
        droppedFrames: 0,
      ),
    );
    _startRecordingClock();
    unawaited(refreshStorageInfo());
  }

  void _startRecordingClock() {
    _recordingTimer?.cancel();
    recordingDurationNotifier.value = Duration.zero;
    var ticks = 0;
    _recordingTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
      final latest = state.valueOrNull;
      if (latest != null &&
          latest.isRecordingVideo &&
          !latest.isRecordingPaused) {
        recordingDurationNotifier.value =
            recordingDurationNotifier.value + const Duration(milliseconds: 100);
        ticks++;
        // Include actual shutter and frame cadence in the recording HUD.
        // during recording so overheat or drop warnings surface live on HUD.
        if (ticks % 10 == 0) {
          unawaited(refreshStorageInfo());
        }
      }
    });
  }

  /// Stops the active recording cleanly and indexes/saves the file.
  Future<VideoStopResult?> stopVideo24fpsRecording() async {
    final current = state.valueOrNull;
    if (current == null) return null;

    final isProResTake = _proResRecording;
    final isNativeTake = _nativeRecording;
    if (!current.isRecordingVideo && !isProResTake && !isNativeTake) {
      return null;
    }

    _recordingTimer?.cancel();
    recordingDurationNotifier.value = Duration.zero;
    if (!_disposed) {
      final wasProRes =
          isProResTake || (current.proResEnabled && current.proCapabilities.supportsProRes);
      state = AsyncData(
        current.copyWith(
          isRecordingVideo: false,
          isRecordingPaused: false,
          isProcessingVideo: true,
          recordingDuration: Duration.zero,
          videoProcessingLabel:
              wasProRes ? 'Finalizing ProRes...' : 'Saving HEVC...',
          clearVideoProcessingProgress: true,
        ),
      );
    }

    if (isProResTake) return _finishProResTake(current);
    return _finishNativeVideoTake(current);
  }

  /// Stops the native ProRes take and indexes the ungraded `.mov` master.
  Future<VideoStopResult?> _finishProResTake(CinemaCameraState current) async {
    _proResRecording = false;

    final repository = ref.read(cinemaCameraRepositoryProvider);
    String? path;
    try {
      path = await repository.stopProResRecording();
    } catch (error) {
      _writeRecordingStopped();
      _setProError(_describeError(error));
      return null;
    }

    if (path == null || path.isEmpty) {
      _writeRecordingStopped();
      return null;
    }

    String finalPath = path;
    String? warning;
    if (current.bakeLookIntoProRes && current.hasRenderableLook) {
      try {
        finalPath = await repository.bakeLookIntoProRes(
          path: finalPath,
          colorMatrix: current.captureColorMatrix,
          look: current.nativeLook,
          appleLogInput: current.appleLogEnabled,
          desqueeze: current.anamorphicDesqueeze,
          toneId:
              current.selectedTone.isCustom ? null : current.selectedTone.id,
          intensity: current.intensity,
        );
      } catch (error) {
        warning = AppStrings.tSys(
          'Failed to bake look into ProRes: ${_describeError(error)}',
          'Look gagal dibakar ke ProRes: ${_describeError(error)}',
        );
      }
    }
    var savedPath = finalPath;
    try {
      final stored = await repository.storeVideo(
        sourcePath: finalPath,
        toneId: current.selectedTone.id,
        toneName: current.selectedTone.name,
        intensity: current.intensity,
        isAnamorphic: current.isAnamorphicRatio,
      );
      savedPath = stored.path;
    } catch (error) {
      warning = AppStrings.tSys(
        'ProRes not added to CineLens gallery: ${_describeError(error)}',
        'ProRes tidak masuk galeri CineLens: ${_describeError(error)}',
      );
    }

    try {
      await repository.saveVideoToGallery(savedPath);
    } catch (error) {
      final photosFail = AppStrings.tSys(
        'Not saved to Apple Photos: ${_describeError(error)}',
        'Tidak tersimpan ke Apple Photos: ${_describeError(error)}',
      );
      warning = warning == null ? photosFail : '$warning · $photosFail';
    }

    _writeRecordingStopped();
    return VideoStopResult(path: savedPath, warning: warning);
  }

  void _writeRecordingStopped() {
    final latest = state.valueOrNull;
    if (_disposed || latest == null) return;
    state = AsyncData(
      latest.copyWith(
        isRecordingVideo: false,
        isRecordingPaused: false,
        isProcessingVideo: false,
        recordingDuration: Duration.zero,
        videoProcessingLabel: AppStrings.tSys(
          'Processing 24fps video...',
          'Memproses video 24fps...',
        ),
        clearVideoProcessingProgress: true,
      ),
    );
    unawaited(refreshStorageInfo());
  }

  bool _cameraPausedForRoute = false;

  void pauseCameraSession() {
    if (_disposed) return;
    _cameraPausedForRoute = true;
    unawaited(ref.read(cinemaCameraRepositoryProvider).nativeCameraPause());
  }

  void resumeCameraSession() {
    if (_disposed) return;
    _cameraPausedForRoute = false;
    unawaited(ref.read(cinemaCameraRepositoryProvider).nativeCameraResume());
  }

  bool _isBackgrounded = false;

  @override
  void didChangeAppLifecycleState(AppLifecycleState lifecycleState) {
    switch (lifecycleState) {
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        if (_isBackgrounded) return;
        _isBackgrounded = true;
        unawaited(_handleBackgroundTransition());
      case AppLifecycleState.resumed:
        _isBackgrounded = false;
        if (!_cameraPausedForRoute) {
          unawaited(
            ref.read(cinemaCameraRepositoryProvider).nativeCameraResume(),
          );
        }
      case AppLifecycleState.inactive:
        break;
    }
  }

  Future<void> _handleBackgroundTransition() async {
    // Always flush/finalize any active recording BEFORE pausing AVCaptureSession!
    await _abandonInterruptedRecording();
    if (!_disposed) {
      await ref.read(cinemaCameraRepositoryProvider).nativeCameraPause();
    }
  }

  Future<void> _abandonInterruptedRecording() async {
    final current = state.valueOrNull;
    if (current == null || (!current.isRecordingVideo && !_nativeRecording)) return;

    _recordingTimer?.cancel();
    _writeRecordingStopped();

    if (_proResRecording) {
      _proResRecording = false;
      try {
        final path = await ref
            .read(cinemaCameraRepositoryProvider)
            .stopProResRecording();
        if (path != null && path.isNotEmpty) {
          await _persistProResTake(path);
        }
      } catch (_) {}
      return;
    }

    if (_nativeRecording) {
      _nativeRecording = false;
      try {
        final path = await ref
            .read(cinemaCameraRepositoryProvider)
            .nativeCameraStopVideo();
        if (path.isNotEmpty) {
          await _persistProResTake(path);
        }
      } catch (_) {}
    }
  }

  Future<VideoStopResult?> _finishNativeVideoTake(
    CinemaCameraState current,
  ) async {
    _nativeRecording = false;
    final repository = ref.read(cinemaCameraRepositoryProvider);
    String path;
    try {
      path = await repository.nativeCameraStopVideo();
    } catch (error) {
      _writeRecordingStopped();
      _setProError(_describeError(error));
      return null;
    }
    if (path.isEmpty) {
      _writeRecordingStopped();
      return null;
    }

    var savedPath = path;
    String? warning;
    try {
      final stored = await repository.storeVideo(
        sourcePath: path,
        toneId: current.selectedTone.id,
        toneName: current.selectedTone.name,
        intensity: current.intensity,
        isAnamorphic: current.isAnamorphicRatio,
      );
      savedPath = stored.path;
      final report = await repository.captureInfo(savedPath);
      final drops = (report['drops'] as num?)?.toInt() ?? 0;
      final counters = report['counters'];
      final gaps = counters is Map ? counters['ptsGaps'] ?? 0 : 0;
      final audio = counters is Map ? counters['audioDrop'] ?? 0 : 0;
      if (report['hasAudio'] == false && current.timelapseInterval <= 0 && current.offSpeedFps == 0) {
        warning = AppStrings.tSys('No audio track', 'Trek audio tidak tersedia');
      }
      if (drops > 0 || gaps != 0 || audio != 0) {
        warning = [if (warning != null) warning, 'DROP $drops · PTS gaps $gaps · Audio $audio'].join(' · ');
      }
    } catch (error) {
      warning = 'Gallery save failed: ${_describeError(error)}';
    }
    try {
      await repository.saveVideoToGallery(savedPath);
    } catch (error) {
      warning = warning == null
          ? 'Apple Photos save failed: ${_describeError(error)}'
          : '$warning · Apple Photos failed';
    }
    _writeRecordingStopped();
    return VideoStopResult(path: savedPath, warning: warning);
  }

  final Map<String, Timer> _pendingDeletes = <String, Timer>{};
  final Set<String> _hiddenMediaKeys = <String>{};
  String? _lastPendingDeletePath;

  String? consumeLastPendingDeletePath() {
    final p = _lastPendingDeletePath;
    _lastPendingDeletePath = null;
    return p;
  }

  static String _mediaKey(String path) {
    final parts = path.split(RegExp(r'[/\\]'));
    return parts.isEmpty ? path : parts.last;
  }

  /// Loads the local gallery index (excluding items currently in the 3.5s
  /// deferred-delete undo window). Used by the gallery screen.
  Future<List<CapturedMedia>> loadCapturedMedia() async {
    final items =
        await ref.read(cinemaCameraRepositoryProvider).loadCapturedMedia();
    if (_hiddenMediaKeys.isEmpty) return items;
    return items
        .where((m) => !_hiddenMediaKeys.contains(_mediaKey(m.path)))
        .toList();
  }

  Future<bool> toggleCapturedMediaFavorite({
    String? id,
    String? path,
  }) {
    return ref
        .read(cinemaCameraRepositoryProvider)
        .toggleCapturedMediaFavorite(id: id, path: path);
  }

  Future<void> deleteCapturedMediaByPath({
    String? id,
    String? path,
  }) async {
    await ref
        .read(cinemaCameraRepositoryProvider)
        .deleteCapturedMediaByPath(id: id, path: path);
    await refreshLatestThumb();
  }

  /// Soft-hides a freshly deleted photo/video for 3.5 seconds so the user can
  /// tap "Undo", then permanently removes it from disk + index if not undone.
  void scheduleDeferredDelete({
    String? id,
    required String path,
    VoidCallback? onCommitted,
  }) {
    final key = _mediaKey(path);
    _pendingDeletes.remove(key)?.cancel();
    _hiddenMediaKeys.add(key);
    _lastPendingDeletePath = path;
    unawaited(refreshLatestThumb());
    _pendingDeletes[key] = Timer(const Duration(milliseconds: 3600), () {
      _pendingDeletes.remove(key);
      _hiddenMediaKeys.remove(key);
      unawaited(
        deleteCapturedMediaByPath(id: id, path: path).then((_) {
          onCommitted?.call();
        }),
      );
    });
  }

  /// Cancels a pending deferred delete during the Undo window.
  void cancelDeferredDelete(String path) {
    final key = _mediaKey(path);
    _pendingDeletes.remove(key)?.cancel();
    _hiddenMediaKeys.remove(key);
    if (_lastPendingDeletePath == path) _lastPendingDeletePath = null;
    unawaited(refreshLatestThumb());
  }

  Future<void> deleteCapturedMedia(CapturedMedia media) async {
    await ref.read(cinemaCameraRepositoryProvider).deleteCapturedMedia(media);
    await refreshLatestThumb();
  }

  Future<void> deleteCapturedMediaBatch(List<CapturedMedia> items) async {
    await ref
        .read(cinemaCameraRepositoryProvider)
        .deleteCapturedMediaBatch(items);
    await refreshLatestThumb();
  }

  Future<void> refreshLatestThumb() async {
    final items = await loadCapturedMedia();
    if (_disposed) return;
    final current = state.valueOrNull;
    if (current == null) return;
    final thumb = items.where((m) => !m.isVideo).map((m) => m.path).firstOrNull;
    state = AsyncData(current.copyWith(latestGalleryThumbPath: thumb ?? ''));
  }

  /// Opens the iOS photo picker and indexes everything the user selected.
  ///
  /// The native side copies the files into the app media folder, so this works
  /// without photo-library permission (PHPicker runs out of process). Returns
  /// the entries that were added, newest first.
  Future<List<CapturedMedia>> importFromPhotoLibrary({int limit = 40}) async {
    final picker = ref.read(photoEditorRepositoryProvider);
    final files = await picker.importFromPhotoLibrary(limit: limit);
    if (files.isEmpty) return const <CapturedMedia>[];

    final repository = ref.read(cinemaCameraRepositoryProvider);
    final imported = <CapturedMedia>[];
    for (final file in files) {
      try {
        imported.add(
          await repository.indexImportedMedia(
            path: file.path,
            isVideo: file.isVideo,
          ),
        );
      } catch (_) {
        // A single unreadable item must not abort the whole import.
      }
    }
    return imported;
  }

  /// Saves an existing gallery entry back to Apple Photos.
  Future<void> saveMediaToPhotos(CapturedMedia media) async {
    final repository = ref.read(cinemaCameraRepositoryProvider);
    if (media.isVideo) {
      await repository.saveVideoToGallery(media.path);
      return;
    }
    final bytes = await File(media.path).readAsBytes();
    await repository.saveImageToIosGallery(bytes);
  }

  String _describeError(Object error) {
    final text = error.toString();
    return text.startsWith('Exception: ') ? text.substring(11) : text;
  }
}
