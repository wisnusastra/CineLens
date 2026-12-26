import 'dart:ui';
import '../../domain/entities/camera_recipe.dart';
import '../../domain/entities/cinema_tone.dart';
import '../../domain/entities/film_look.dart';
import '../../domain/entities/frame_format.dart';
import '../../domain/entities/pro_capture_capabilities.dart';
import '../../domain/services/color_matrix_builder.dart';

/// Camera lens facing direction (native Swift engine, zero plugin dependency).
enum CameraLensDirection { back, front }

/// Flash / torch control mode.
enum FlashMode { off, auto, always, torch }

enum CinemaCaptureMode {
  photo,
  video24fps;

  bool get isVideo => this == CinemaCaptureMode.video24fps;

  bool get isPhoto => this == CinemaCaptureMode.photo;
}

/// One back camera focal-length choice (`0.5×`, `1×`, `2×` 48mm optical crop,
/// `3×`). Switching optical lenses keeps full sensor sharpness & real optical
/// compression instead of blurry digital crop.
class OpticalLensOption {
  final String id;
  final String label;
  final double initialZoom;
  final int focalMm;

  const OpticalLensOption({
    required this.id,
    required this.label,
    this.initialZoom = 1.0,
    this.focalMm = 24,
  });

  String get focalLabel => '${focalMm}mm';
}

/// Output resolution offered to the user.
enum CaptureResolution {
  fullHD('1080p', 'Full HD 1920×1080'),
  uhd4K('4K', 'Ultra HD 3840×2160'),
  openGate4x3('4:3 OG', 'Open Gate 4032×3024'),
  maxSensor('MAX', 'Sensor penuh (foto)');

  const CaptureResolution(this.label, this.description);

  final String label;
  final String description;

  bool get isMaxSensor => this == CaptureResolution.maxSensor;
  bool get isOpenGate => this == CaptureResolution.openGate4x3;
}

/// Recording frame rate. The iOS plugin resolves the closest rate the active
/// format actually supports, so an unsupported combination (for example
/// 4K60 on older hardware) silently falls back instead of failing.
enum CaptureFrameRate {
  fps24(24, '24', 'Cinema'),
  fps25(25, '25', 'PAL'),
  fps30(30, '30', 'Standard'),
  fps60(60, '60', 'Smooth');

  const CaptureFrameRate(this.value, this.label, this.description);

  final int value;
  final String label;
  final String description;

  static CaptureFrameRate fromValue(int? value) {
    return CaptureFrameRate.values.firstWhere(
      (rate) => rate.value == value,
      orElse: () => CaptureFrameRate.fps24,
    );
  }
}

class CinemaCameraState {
  final List<CinemaTone> tones;
  final CinemaTone selectedTone;
  final double intensity;
  final CinemaCaptureMode captureMode;
  final bool isAnamorphicRatio;
  final bool showGrid;
  final FlashMode flashMode;
  final double exposureOffset;
  final double minExposure;
  final double maxExposure;
  final CameraLensDirection lensDirection;
  final bool isCapturing;
  final bool isRecordingVideo;
  final bool isProcessingVideo;
  final Duration recordingDuration;
  final Offset? focusPoint;
  final CustomGradeParameters? liveDraftParameters;
  final CaptureResolution resolution;
  final CaptureFrameRate frameRate;
  final double zoomLevel;
  final double minZoom;
  final double maxZoom;

  /// Whether iOS actually stabilised the current capture session. Filled from
  /// the native side, because a requested mode can be rejected by a format
  /// (for example cinematic stabilisation at 4K).
  final bool videoStabilizationActive;

  /// `AVCaptureVideoStabilizationMode` raw value: 0 off, 1 standard,
  /// 2 cinematic.
  final int videoStabilizationMode;

  /// Hardware limits for the manual controls, reported by the native side.
  final ProCaptureCapabilities proCapabilities;

  /// When these flags are off, iOS keeps running its own automatic exposure,
  /// white balance and focus. Turning one on locks only that subsystem.
  final bool manualExposureEnabled;
  final double shutterSeconds;
  final double iso;
  final bool manualWhiteBalanceEnabled;
  final int whiteBalanceKelvin;
  final int whiteBalanceTint;
  final bool manualFocusEnabled;
  final double focusPosition;

  /// True while the device streams Apple Log instead of tone-mapped sRGB.
  final bool appleLogEnabled;

  /// Records Apple ProRes 422 masters through the native recorder instead of
  /// the plugin's H.264/HEVC encoder. Only meaningful when
  /// [ProCaptureCapabilities.supportsProRes] is true.
  final bool proResEnabled;

  /// Film emulation (grain, halation, bloom, vignette) applied to stills and
  /// clips. Imported `.cube` LUTs use [FilmLook.lutMix] from here too.
  final FilmLook filmLook;

  /// When on, a ProRes take is re-encoded with the tone + effects burned in.
  /// Off by default: a ProRes master is normally kept flat for grading.
  final bool bakeLookIntoProRes;

  /// Process Zero Bayer RAW still capture (bypasses Apple Smart HDR shadow
  /// lifting so directional shadows stay velvety ink-black & organic).
  final bool processZeroEnabled;

  /// Highlight-weighted exposure metering (biases exposure to protect sunlit
  /// highlights & deepen shadows like Leica/Ricoh chiaroscuro mode).
  final bool highlightMeteringEnabled;

  /// True when anamorphic mode crops output to real 2.39:1 instead of baking
  /// dead black letterbox bars.
  final bool anamorphicCrop;

  /// Horizontal desqueeze factor for external anamorphic lenses (1.0, 1.33, 1.55).
  final double anamorphicDesqueeze;

  /// Physical back camera lenses discovered on this device (0.5x, 1x, 2x/3x).
  final List<OpticalLensOption> backLenses;

  /// Index inside [backLenses] currently active when using the rear camera.
  final int activeBackLensIndex;

  /// Vintage / cinema frame aspect ratio (FULL, 1:1, 4:5, 6:7, 3:2, 16:9, 2.39:1, 65:24).
  final CameraFrameFormat frameFormat;

  /// Also writes original 12-bit Bayer `.dng` negative when shooting Process Zero RAW.
  final bool saveDngRaw;
  final bool nightStack;
  final bool heif10Bit;
  final bool hiRes48MP;
  final double apertureFStop;
  final bool cinematicRackedToBg;
  final Offset lastFocusNormalized;
  final bool volumeShutterEnabled;
  final bool autoPreviewAfterCapture;
  final int timerSeconds;
  final int hardwareShutterTick;

  /// Tahap 2 Cinema Pro: Live Metal 3D LUT Viewfinder (`FlutterTexture`),
  /// Direct-to-Disk HEVC Video LUT Recording, and Real-Time DOP Overlays.
  final bool liveMetalEnabled;
  final int? liveMetalTextureId;
  final double previewWidth;
  final double previewHeight;
  final bool hasHardwareDepth;
  final bool directLutRecordingEnabled;
  final bool focusPeakingEnabled;
  final bool zebraEnabled;
  final bool falseColorEnabled;
  final String zebraMode;          // 'highlight' | 'skin' | 'midGrey'
  final double zebraThreshold;     // 0.75..0.95
  final bool falseColorPreLut;
  final String peakingColor;       // 'amber' | 'red' | 'green' | 'white'
  final double peakingSensitivity; // 0.35 | 0.65 | 0.95
  final String stabilizationMode;  // 'off' | 'standard' | 'cinematic' | 'extended'
  final bool geometricDistortionEnabled;
  final double torchLevel;         // 0.1..1.0
  final bool openGateDualGuideEnabled;
  final int thermalState;          // 0=nominal, 1=fair, 2=serious, 3=critical
  final bool fixedAngle;
  final bool exposureLimited;
  final int sourceBits;
  final double measuredFps;
  final double measuredAngle;
  final bool digitalZoom;
  final int droppedFrames;
  final bool horizonLevelEnabled;
  final bool audioMeterEnabled;
  final bool liveScopeEnabled;
  final double horizonDegrees;
  final double audioPeakDb;
  final Map<String, dynamic>? liveScopeData;
  final String? latestGalleryThumbPath;

  /// Text under the processing spinner, e.g. "Membakar look ke ProRes...".
  final String? videoProcessingLabel;

  /// Native export progress (0…1), or null while it is still unknown. Kept as a
  /// real percentage so a long save never looks like an endless spinner.
  final double? videoProcessingProgress;

  /// Last refusal from the native controls, shown inside the pro panel so a
  /// rejected setting is never silent.
  final String? proControlError;

  // v3.4 Pro Camera Ergonomics & Controls
  final bool isAeAfLocked;
  final bool isRecordingPaused;
  final double timelapseInterval;
  final double freeStorageMB;
  final bool splitCompareEnabled;
  final bool zenModeEnabled;
  final Set<String> favoriteToneIds;
  final List<CameraRecipe> recipes;
  final int? activeRecipeSlot;

  // v3.5 Camera Auto-Watermark Frame (with auto iPhone device detection + EXIF)
  final String watermarkStyle;
  final String watermarkTheme;
  final bool watermarkDateStamp;
  final String photographerSignature;

  // v3.8 Anti-Flicker Shutter-Priority Auto-ISO (`'50hz'` | `'60hz'` | `'off'`)
  final String antiFlickerMode;

  // v3.14.0 PRO Rilis B — Cinema Motion, 10-Bit Log & LUT Precision
  final String videoCodec;         // 'hevc8' | 'hevc10' | 'prores_lt' | 'prores_422' | 'prores_hq'
  final String bitrateTier;        // 'standard' | 'high' | 'max'
  final bool cineLogEnabled;
  final bool lutPrecisionMaster;   // true = 65³ + 1D Shadow Shaper, false = 33³ Fast
  final bool lutDitherEnabled;     // Temporal blue-noise dither on 8-bit outputs
  final int offSpeedFps;           // 0 = normal, 60 = 2.5x Slow-Mo (60->24), 120 = 5x Slow-Mo (120->24)
  final double? focusMarkerA;
  final double? focusMarkerB;
  final bool focusAtB;
  final double focusPullDuration;  // 0.8 | 1.5 | 2.5s
  final double zoomRampSpeed;      // 0.0 (instant) | 0.8 | 2.0 | 4.5
  final String audioFormat;        // 'aac' | 'lpcm24'
  final bool audioStereo;
  final bool gyroflowEnabled;

  const CinemaCameraState({
    required this.tones,
    required this.selectedTone,
    this.intensity = 1.0,
    this.captureMode = CinemaCaptureMode.photo,
    this.isAnamorphicRatio = false,
    this.showGrid = true,
    this.flashMode = FlashMode.off,
    this.exposureOffset = 0.0,
    this.minExposure = -2.0,
    this.maxExposure = 2.0,
    this.lensDirection = CameraLensDirection.back,
    this.isCapturing = false,
    this.isRecordingVideo = false,
    this.isProcessingVideo = false,
    this.recordingDuration = Duration.zero,
    this.focusPoint,
    this.liveDraftParameters,
    this.resolution = CaptureResolution.maxSensor,
    this.frameRate = CaptureFrameRate.fps24,
    this.zoomLevel = 1.0,
    this.minZoom = 1.0,
    this.maxZoom = 8.0,
    this.videoStabilizationActive = false,
    this.videoStabilizationMode = 0,
    this.proCapabilities = ProCaptureCapabilities.unavailable,
    this.manualExposureEnabled = false,
    this.shutterSeconds = 1 / 48,
    this.iso = 400,
    this.manualWhiteBalanceEnabled = false,
    this.whiteBalanceKelvin = 5600,
    this.whiteBalanceTint = 0,
    this.manualFocusEnabled = false,
    this.focusPosition = 0.5,
    this.appleLogEnabled = false,
    this.proResEnabled = false,
    this.filmLook = const FilmLook(),
    this.bakeLookIntoProRes = false,
    this.processZeroEnabled = false,
    this.highlightMeteringEnabled = false,
    this.anamorphicCrop = false,
    this.anamorphicDesqueeze = 1.0,
    this.backLenses = const <OpticalLensOption>[],
    this.activeBackLensIndex = 0,
    this.frameFormat = CameraFrameFormat.full,
    this.saveDngRaw = false,
    this.nightStack = false,
    this.heif10Bit = false,
    this.hiRes48MP = false,
    this.apertureFStop = 2.2,
    this.cinematicRackedToBg = false,
    this.lastFocusNormalized = const Offset(0.5, 0.5),
    this.volumeShutterEnabled = true,
    this.autoPreviewAfterCapture = true,
    this.timerSeconds = 0,
    this.hardwareShutterTick = 0,
    this.liveMetalEnabled = false,
    this.liveMetalTextureId,
    this.previewWidth = 1080.0,
    this.previewHeight = 1920.0,
    this.hasHardwareDepth = false,
    this.directLutRecordingEnabled = true,
    this.focusPeakingEnabled = false,
    this.zebraEnabled = false,
    this.falseColorEnabled = false,
    this.zebraMode = 'highlight',
    this.zebraThreshold = 0.90,
    this.falseColorPreLut = false,
    this.peakingColor = 'amber',
    this.peakingSensitivity = 0.65,
    this.stabilizationMode = 'standard',
    this.geometricDistortionEnabled = true,
    this.torchLevel = 1.0,
    this.openGateDualGuideEnabled = true,
    this.thermalState = 0,
    this.fixedAngle = false,
    this.exposureLimited = false,
    this.sourceBits = 0,
    this.measuredFps = 0,
    this.measuredAngle = 0,
    this.digitalZoom = false,
    this.droppedFrames = 0,
    this.horizonLevelEnabled = true,
    this.audioMeterEnabled = true,
    this.liveScopeEnabled = false,
    this.horizonDegrees = 0.0,
    this.audioPeakDb = -60.0,
    this.liveScopeData,
    this.latestGalleryThumbPath,
    this.videoProcessingLabel,
    this.videoProcessingProgress,
    this.proControlError,
    this.isAeAfLocked = false,
    this.isRecordingPaused = false,
    this.timelapseInterval = 0.0,
    this.freeStorageMB = 0.0,
    this.splitCompareEnabled = false,
    this.zenModeEnabled = false,
    this.favoriteToneIds = const <String>{},
    this.recipes = CameraRecipe.defaults,
    this.activeRecipeSlot,
    this.watermarkStyle = 'none',
    this.watermarkTheme = 'white',
    this.watermarkDateStamp = false,
    this.photographerSignature = '',
    this.antiFlickerMode = '50hz',
    this.videoCodec = 'hevc8',
    this.bitrateTier = 'standard',
    this.cineLogEnabled = false,
    this.lutPrecisionMaster = true,
    this.lutDitherEnabled = false,
    this.offSpeedFps = 0,
    this.focusMarkerA,
    this.focusMarkerB,
    this.focusAtB = false,
    this.focusPullDuration = 1.5,
    this.zoomRampSpeed = 2.0,
    this.audioFormat = 'aac',
    this.audioStereo = false,
    this.gyroflowEnabled = false,
  });

  /// Matrix the live preview uses.
  ///
  /// For an imported `.cube` tone this is the least-squares approximation, so
  /// the viewfinder keeps moving in real time while exports use the exact LUT.
  List<double> get activeColorMatrix {
    if (liveDraftParameters != null) {
      return ColorMatrixBuilder.build(liveDraftParameters!);
    }
    return selectedTone.blendedMatrix(intensity);
  }

  /// Matrix handed to the native renderer.
  ///
  /// An imported LUT must not be approximated on export: the cube is applied
  /// there, so the matrix is neutral.
  List<double> get captureColorMatrix {
    if (liveDraftParameters != null) {
      return ColorMatrixBuilder.build(liveDraftParameters!);
    }
    if (selectedTone.isLutTone) return CinemaTone.identityMatrix;
    return selectedTone.blendedMatrix(intensity);
  }

  /// Active framing aspect ratio (`0.0` = full native sensor).
  double get effectiveFrameAspectRatio => frameFormat.isFramed
      ? frameFormat.aspectRatio
      : (isAnamorphicRatio ? 2.39 : 0.0);

  int get acquisitionFps => offSpeedFps >= 60 ? offSpeedFps : frameRate.value;

  double get target180ShutterSeconds => 0.5 / acquisitionFps;

  bool get is180ShutterLocked => fixedAngle && !manualExposureEnabled && captureMode.isVideo;

  String get shutterAngleLabel => measuredAngle > 0
      ? '${measuredAngle.round()}°'
      : '180°';

  String get antiFlickerLabel => switch (antiFlickerMode) {
        '60hz' => '60Hz',
        'off' => 'OFF',
        _ => '50Hz',
      };

  /// Payload for `AppDelegate.FilmEffects.from` & `ImportedLut.from`.
  Map<String, dynamic> get nativeLook {
    final tone = selectedTone;
    final hasDraft = liveDraftParameters != null;
    final effectiveLook = highlightMeteringEnabled && filmLook.shadowDepth < 0.35
        ? filmLook.copyWith(shadowDepth: 0.42)
        : filmLook;
    return effectiveLook.toNative(
      lutPath: (!hasDraft && tone.isLutTone) ? tone.lutPath : null,
      lutSize: (!hasDraft && tone.isLutTone) ? tone.lutSize : null,
      mix: (!hasDraft && tone.isLutTone) ? intensity.clamp(0.0, 1.0) : 0,
    );
  }

  /// True when the current look is worth baking into a video master.
  bool get hasRenderableLook =>
      liveDraftParameters != null ||
      selectedTone.isLutTone ||
      (selectedTone.id != 'standard' && intensity > 0.01) ||
      !filmLook.copyWith(useStockEffects: false).isNeutral ||
      highlightMeteringEnabled;

  /// Label used by the viewfinder chips, e.g. `4K · 24FPS`.
  String get qualityLabel => '${resolution.label} · ${frameRate.value}FPS';

  /// Human readable stabilisation mode, e.g. `CINEMATIC`.
  String get stabilizationLabel {
    if (!videoStabilizationActive) return 'OFF';
    return videoStabilizationMode >= 3 ? 'EXT' : (videoStabilizationMode == 2 ? 'CINE' : 'STD');
  }

  /// Shutter speed as photographers read it: `1/48`, or `0.5s` when slow.
  String get shutterLabel {
    if (shutterSeconds <= 0) return '1/48';
    final denominator = 1 / shutterSeconds;
    if (denominator >= 1) return '1/${denominator.round()}';
    return '${shutterSeconds.toStringAsFixed(1)}s';
  }

  /// Compact pro readout for the viewfinder, e.g. `1/48 · ISO 400`.
  String get exposureHudLabel => '$shutterLabel · ISO ${iso.round()}';

  String get whiteBalanceLabel => '$whiteBalanceKelvin K';

  /// Whether any manual subsystem is overriding iOS auto behaviour.
  bool get isManualCaptureActive =>
      manualExposureEnabled ||
      manualWhiteBalanceEnabled ||
      manualFocusEnabled ||
      appleLogEnabled;

  /// Base zoom factor of the active physical lens (`1.0`, `1.46` for 35mm, `2.0` for 48mm).
  double get activeLensInitialZoom {
    if (lensDirection == CameraLensDirection.back && backLenses.isNotEmpty) {
      final idx = activeBackLensIndex.clamp(0, backLenses.length - 1);
      return backLenses[idx].initialZoom.clamp(minZoom, maxZoom);
    }
    return minZoom;
  }

  bool get isZoomed => (zoomLevel - activeLensInitialZoom).abs() > 0.02;

  /// True when the native Metal GPU texture already has color grading or log monitor
  /// transform baked into the preview pixels (so Dart skips `ColorFiltered`).
  bool get isGpuGradingActive =>
      liveMetalEnabled || splitCompareEnabled || cineLogEnabled || appleLogEnabled ||
      (captureMode.isVideo && hasRenderableLook);

  bool get isTimelapseArmed => captureMode.isVideo && timelapseInterval > 0.0;

  bool get isTenBitVideoCodec =>
      videoCodec == 'hevc10' || videoCodec.startsWith('prores_');

  bool get isProResVideoCodec =>
      proResEnabled || videoCodec.startsWith('prores_');

  /// Single source of truth for whether the active video stream burns the Film LUT
  /// into the recorded `.mov` (`REC LUT`) vs monitoring only (`MON LUT`).
  bool get isBurnLutForVideoRecording {
    if (isProResVideoCodec) return bakeLookIntoProRes && hasRenderableLook;
    return directLutRecordingEnabled && hasRenderableLook;
  }

  String get recordingLookLabel {
    if (isBurnLutForVideoRecording) return '709 + LOOK';
    if (appleLogEnabled) return 'APPLE LOG';
    if (cineLogEnabled) return 'CINELOG';
    return '709 CLEAN';
  }

  String get slowMoLabel => offSpeedFps >= 120
      ? 'SLOW 5×'
      : (offSpeedFps >= 60 ? 'SLOW 2.5×' : '');

  String get videoCodecShortLabel => switch (videoCodec) {
        'hevc10' => '10B',
        'prores_lt' => 'PRORES LT',
        'prores_422' => 'PRORES 422',
        'prores_hq' => 'PRORES HQ',
        _ => '',
      };

  /// SMPTE timecode formatted as `HH:MM:SS:FF` at the active recording FPS.
  String get smpteTimecode {
    final totalMs = recordingDuration.inMilliseconds;
    final hours = (totalMs ~/ 3600000) % 100;
    final minutes = (totalMs ~/ 60000) % 60;
    final seconds = (totalMs ~/ 1000) % 60;
    final frames = ((totalMs % 1000) * frameRate.value) ~/ 1000;
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(hours)}:${two(minutes)}:${two(seconds)}:${two(frames)}';
  }

  /// Estimated remaining video recording time based on free iPhone storage.
  String get remainingStorageLabel {
    if (freeStorageMB <= 0) return '';
    final double mbPerMin;
    if (isProResVideoCodec) {
      final base = resolution.isOpenGate ? 3400.0 : 2400.0;
      mbPerMin = switch (videoCodec) {
        'prores_lt' => base * 0.68,
        'prores_hq' => base * 1.48,
        _ => base,
      };
    } else {
      final double baseHevc;
      if (resolution == CaptureResolution.fullHD) {
        baseHevc = 165.0;
      } else if (resolution == CaptureResolution.openGate4x3) {
        baseHevc = 495.0;
      } else {
        baseHevc = 335.0;
      }
      final tierMult = switch (bitrateTier) {
        'high' => 1.55,
        'max' => 2.25,
        _ => 1.0,
      };
      mbPerMin = baseHevc * tierMult;
    }
    final mins = (freeStorageMB / mbPerMin).floor();
    if (mins < 1) return '<1m';
    if (mins >= 60) {
      final h = mins ~/ 60;
      final m = mins % 60;
      return '${h}h${m > 0 ? '${m}m' : ''}';
    }
    return '${mins}m';
  }

  /// Returns tones with `standard` first, then pinned Favorites (`★`), then the rest.
  List<CinemaTone> get orderedTones {
    if (favoriteToneIds.isEmpty) return tones;
    final standard = <CinemaTone>[];
    final favs = <CinemaTone>[];
    final rest = <CinemaTone>[];
    for (final t in tones) {
      if (t.id == 'standard') {
        standard.add(t);
      } else if (favoriteToneIds.contains(t.id)) {
        favs.add(t);
      } else {
        rest.add(t);
      }
    }
    return <CinemaTone>[...standard, ...favs, ...rest];
  }

  Size get previewSize => Size(previewWidth, previewHeight);

  CinemaCameraState copyWith({
    List<CinemaTone>? tones,
    CinemaTone? selectedTone,
    double? intensity,
    CinemaCaptureMode? captureMode,
    bool? isAnamorphicRatio,
    bool? showGrid,
    FlashMode? flashMode,
    double? exposureOffset,
    double? minExposure,
    double? maxExposure,
    CameraLensDirection? lensDirection,
    bool? isCapturing,
    bool? isRecordingVideo,
    bool? isProcessingVideo,
    Duration? recordingDuration,
    Offset? focusPoint,
    bool clearFocusPoint = false,
    CustomGradeParameters? liveDraftParameters,
    bool clearLiveDraft = false,
    CaptureResolution? resolution,
    CaptureFrameRate? frameRate,
    double? zoomLevel,
    double? minZoom,
    double? maxZoom,
    bool? videoStabilizationActive,
    int? videoStabilizationMode,
    ProCaptureCapabilities? proCapabilities,
    bool? manualExposureEnabled,
    double? shutterSeconds,
    double? iso,
    bool? manualWhiteBalanceEnabled,
    int? whiteBalanceKelvin,
    int? whiteBalanceTint,
    bool? manualFocusEnabled,
    double? focusPosition,
    bool? appleLogEnabled,
    bool? proResEnabled,
    FilmLook? filmLook,
    bool? bakeLookIntoProRes,
    bool? processZeroEnabled,
    bool? highlightMeteringEnabled,
    bool? anamorphicCrop,
    double? anamorphicDesqueeze,
    List<OpticalLensOption>? backLenses,
    int? activeBackLensIndex,
    CameraFrameFormat? frameFormat,
    bool? saveDngRaw,
    bool? nightStack,
    bool? heif10Bit,
    bool? hiRes48MP,
    double? apertureFStop,
    bool? cinematicRackedToBg,
    Offset? lastFocusNormalized,
    bool? volumeShutterEnabled,
    bool? autoPreviewAfterCapture,
    int? timerSeconds,
    int? hardwareShutterTick,
    bool? liveMetalEnabled,
    int? liveMetalTextureId,
    bool clearLiveMetalTexture = false,
    double? previewWidth,
    double? previewHeight,
    bool? hasHardwareDepth,
    bool? directLutRecordingEnabled,
    bool? focusPeakingEnabled,
    bool? zebraEnabled,
    bool? falseColorEnabled,
    String? zebraMode,
    double? zebraThreshold,
    bool? falseColorPreLut,
    String? peakingColor,
    double? peakingSensitivity,
    String? stabilizationMode,
    bool? geometricDistortionEnabled,
    double? torchLevel,
    bool? openGateDualGuideEnabled,
    int? thermalState,
    bool? fixedAngle,
    bool? exposureLimited,
    int? sourceBits,
    double? measuredFps,
    double? measuredAngle,
    bool? digitalZoom,
    int? droppedFrames,
    bool? horizonLevelEnabled,
    bool? audioMeterEnabled,
    bool? liveScopeEnabled,
    double? horizonDegrees,
    double? audioPeakDb,
    Map<String, dynamic>? liveScopeData,
    String? latestGalleryThumbPath,
    String? videoProcessingLabel,
    double? videoProcessingProgress,
    bool clearVideoProcessingProgress = false,
    String? proControlError,
    bool clearProControlError = false,
    bool? isAeAfLocked,
    bool? isRecordingPaused,
    double? timelapseInterval,
    double? freeStorageMB,
    bool? splitCompareEnabled,
    bool? zenModeEnabled,
    Set<String>? favoriteToneIds,
    List<CameraRecipe>? recipes,
    int? activeRecipeSlot,
    bool clearActiveRecipeSlot = false,
    String? watermarkStyle,
    String? watermarkTheme,
    bool? watermarkDateStamp,
    String? photographerSignature,
    String? antiFlickerMode,
    String? videoCodec,
    String? bitrateTier,
    bool? cineLogEnabled,
    bool? lutPrecisionMaster,
    bool? lutDitherEnabled,
    int? offSpeedFps,
    double? focusMarkerA,
    double? focusMarkerB,
    bool clearFocusMarkers = false,
    bool? focusAtB,
    double? focusPullDuration,
    double? zoomRampSpeed,
    String? audioFormat,
    bool? audioStereo,
    bool? gyroflowEnabled,
  }) {
    return CinemaCameraState(
      tones: tones ?? this.tones,
      selectedTone: selectedTone ?? this.selectedTone,
      intensity: intensity ?? this.intensity,
      captureMode: captureMode ?? this.captureMode,
      isAnamorphicRatio: isAnamorphicRatio ?? this.isAnamorphicRatio,
      showGrid: showGrid ?? this.showGrid,
      flashMode: flashMode ?? this.flashMode,
      exposureOffset: exposureOffset ?? this.exposureOffset,
      minExposure: minExposure ?? this.minExposure,
      maxExposure: maxExposure ?? this.maxExposure,
      lensDirection: lensDirection ?? this.lensDirection,
      isCapturing: isCapturing ?? this.isCapturing,
      isRecordingVideo: isRecordingVideo ?? this.isRecordingVideo,
      isProcessingVideo: isProcessingVideo ?? this.isProcessingVideo,
      recordingDuration: recordingDuration ?? this.recordingDuration,
      focusPoint: clearFocusPoint ? null : (focusPoint ?? this.focusPoint),
      liveDraftParameters: clearLiveDraft
          ? null
          : (liveDraftParameters ?? this.liveDraftParameters),
      resolution: resolution ?? this.resolution,
      frameRate: frameRate ?? this.frameRate,
      zoomLevel: zoomLevel ?? this.zoomLevel,
      minZoom: minZoom ?? this.minZoom,
      maxZoom: maxZoom ?? this.maxZoom,
      videoStabilizationActive:
          videoStabilizationActive ?? this.videoStabilizationActive,
      videoStabilizationMode:
          videoStabilizationMode ?? this.videoStabilizationMode,
      proCapabilities: proCapabilities ?? this.proCapabilities,
      manualExposureEnabled:
          manualExposureEnabled ?? this.manualExposureEnabled,
      shutterSeconds: shutterSeconds ?? this.shutterSeconds,
      iso: iso ?? this.iso,
      manualWhiteBalanceEnabled:
          manualWhiteBalanceEnabled ?? this.manualWhiteBalanceEnabled,
      whiteBalanceKelvin: whiteBalanceKelvin ?? this.whiteBalanceKelvin,
      whiteBalanceTint: whiteBalanceTint ?? this.whiteBalanceTint,
      manualFocusEnabled: manualFocusEnabled ?? this.manualFocusEnabled,
      focusPosition: focusPosition ?? this.focusPosition,
      appleLogEnabled: appleLogEnabled ?? this.appleLogEnabled,
      proResEnabled: proResEnabled ?? this.proResEnabled,
      filmLook: filmLook ?? this.filmLook,
      bakeLookIntoProRes: bakeLookIntoProRes ?? this.bakeLookIntoProRes,
      processZeroEnabled: processZeroEnabled ?? this.processZeroEnabled,
      highlightMeteringEnabled:
          highlightMeteringEnabled ?? this.highlightMeteringEnabled,
      anamorphicCrop: anamorphicCrop ?? this.anamorphicCrop,
      anamorphicDesqueeze: anamorphicDesqueeze ?? this.anamorphicDesqueeze,
      backLenses: backLenses ?? this.backLenses,
      activeBackLensIndex: activeBackLensIndex ?? this.activeBackLensIndex,
      frameFormat: frameFormat ?? this.frameFormat,
      saveDngRaw: saveDngRaw ?? this.saveDngRaw,
      nightStack: nightStack ?? this.nightStack,
      heif10Bit: heif10Bit ?? this.heif10Bit,
      hiRes48MP: hiRes48MP ?? this.hiRes48MP,
      apertureFStop: apertureFStop ?? this.apertureFStop,
      cinematicRackedToBg: cinematicRackedToBg ?? this.cinematicRackedToBg,
      lastFocusNormalized: lastFocusNormalized ?? this.lastFocusNormalized,
      volumeShutterEnabled: volumeShutterEnabled ?? this.volumeShutterEnabled,
      autoPreviewAfterCapture:
          autoPreviewAfterCapture ?? this.autoPreviewAfterCapture,
      timerSeconds: timerSeconds ?? this.timerSeconds,
      hardwareShutterTick: hardwareShutterTick ?? this.hardwareShutterTick,
      liveMetalEnabled: liveMetalEnabled ?? this.liveMetalEnabled,
      liveMetalTextureId: clearLiveMetalTexture
          ? null
          : (liveMetalTextureId ?? this.liveMetalTextureId),
      previewWidth: previewWidth ?? this.previewWidth,
      previewHeight: previewHeight ?? this.previewHeight,
      hasHardwareDepth: hasHardwareDepth ?? this.hasHardwareDepth,
      directLutRecordingEnabled:
          directLutRecordingEnabled ?? this.directLutRecordingEnabled,
      focusPeakingEnabled: focusPeakingEnabled ?? this.focusPeakingEnabled,
      zebraEnabled: zebraEnabled ?? this.zebraEnabled,
      falseColorEnabled: falseColorEnabled ?? this.falseColorEnabled,
      zebraMode: zebraMode ?? this.zebraMode,
      zebraThreshold: zebraThreshold ?? this.zebraThreshold,
      falseColorPreLut: falseColorPreLut ?? this.falseColorPreLut,
      peakingColor: peakingColor ?? this.peakingColor,
      peakingSensitivity: peakingSensitivity ?? this.peakingSensitivity,
      stabilizationMode: stabilizationMode ?? this.stabilizationMode,
      geometricDistortionEnabled:
          geometricDistortionEnabled ?? this.geometricDistortionEnabled,
      torchLevel: torchLevel ?? this.torchLevel,
      openGateDualGuideEnabled:
          openGateDualGuideEnabled ?? this.openGateDualGuideEnabled,
      thermalState: thermalState ?? this.thermalState,
      fixedAngle: fixedAngle ?? this.fixedAngle,
      exposureLimited: exposureLimited ?? this.exposureLimited,
      sourceBits: sourceBits ?? this.sourceBits,
      measuredFps: measuredFps ?? this.measuredFps,
      measuredAngle: measuredAngle ?? this.measuredAngle,
      digitalZoom: digitalZoom ?? this.digitalZoom,
      droppedFrames: droppedFrames ?? this.droppedFrames,
      horizonLevelEnabled: horizonLevelEnabled ?? this.horizonLevelEnabled,
      audioMeterEnabled: audioMeterEnabled ?? this.audioMeterEnabled,
      liveScopeEnabled: liveScopeEnabled ?? this.liveScopeEnabled,
      horizonDegrees: horizonDegrees ?? this.horizonDegrees,
      audioPeakDb: audioPeakDb ?? this.audioPeakDb,
      liveScopeData: liveScopeData ?? this.liveScopeData,
      latestGalleryThumbPath:
          latestGalleryThumbPath ?? this.latestGalleryThumbPath,
      videoProcessingLabel: videoProcessingLabel ?? this.videoProcessingLabel,
      videoProcessingProgress: clearVideoProcessingProgress
          ? null
          : (videoProcessingProgress ?? this.videoProcessingProgress),
      proControlError: clearProControlError
          ? null
          : (proControlError ?? this.proControlError),
      isAeAfLocked: isAeAfLocked ?? this.isAeAfLocked,
      isRecordingPaused: isRecordingPaused ?? this.isRecordingPaused,
      timelapseInterval: timelapseInterval ?? this.timelapseInterval,
      freeStorageMB: freeStorageMB ?? this.freeStorageMB,
      splitCompareEnabled: splitCompareEnabled ?? this.splitCompareEnabled,
      zenModeEnabled: zenModeEnabled ?? this.zenModeEnabled,
      favoriteToneIds: favoriteToneIds ?? this.favoriteToneIds,
      recipes: recipes ?? this.recipes,
      activeRecipeSlot: clearActiveRecipeSlot
          ? null
          : (activeRecipeSlot ?? this.activeRecipeSlot),
      watermarkStyle: watermarkStyle ?? this.watermarkStyle,
      watermarkTheme: watermarkTheme ?? this.watermarkTheme,
      watermarkDateStamp: watermarkDateStamp ?? this.watermarkDateStamp,
      photographerSignature:
          photographerSignature ?? this.photographerSignature,
      antiFlickerMode: antiFlickerMode ?? this.antiFlickerMode,
      videoCodec: videoCodec ?? this.videoCodec,
      bitrateTier: bitrateTier ?? this.bitrateTier,
      cineLogEnabled: cineLogEnabled ?? this.cineLogEnabled,
      lutPrecisionMaster: lutPrecisionMaster ?? this.lutPrecisionMaster,
      lutDitherEnabled: lutDitherEnabled ?? this.lutDitherEnabled,
      offSpeedFps: offSpeedFps ?? this.offSpeedFps,
      focusMarkerA:
          clearFocusMarkers ? null : (focusMarkerA ?? this.focusMarkerA),
      focusMarkerB:
          clearFocusMarkers ? null : (focusMarkerB ?? this.focusMarkerB),
      focusAtB: clearFocusMarkers ? false : (focusAtB ?? this.focusAtB),
      focusPullDuration: focusPullDuration ?? this.focusPullDuration,
      zoomRampSpeed: zoomRampSpeed ?? this.zoomRampSpeed,
      audioFormat: audioFormat ?? this.audioFormat,
      audioStereo: audioStereo ?? this.audioStereo,
      gyroflowEnabled: gyroflowEnabled ?? this.gyroflowEnabled,
    );
  }
}
