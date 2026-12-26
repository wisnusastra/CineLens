// lib/features/cinema_camera/presentation/screens/camera_screen.dart

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../../core/constants/app_constants.dart';
import '../../../../core/l10n/app_strings.dart';
import '../../../../core/licensing/license_activation_sheet.dart';
import '../../../../core/licensing/license_service.dart';
import '../../../../core/routing/capture_args.dart';
import '../../../../core/theme/app_theme.dart';
import '../../domain/entities/cinema_tone.dart';
import '../../domain/entities/film_look.dart';
import '../../../options/domain/entities/camera_options_state.dart';
import '../../../options/presentation/providers/camera_options_provider.dart';
import '../../../options/presentation/widgets/camera_options_sheet.dart';
import '../../../options/presentation/widgets/cinematic_viewfinder_overlay.dart';
import '../../../photo_editor/presentation/widgets/watermark_frame_picker.dart';
import '../providers/cinema_camera_provider.dart';
import '../providers/cinema_camera_state.dart';
import '../widgets/viewfinder_geometry.dart';
import '../widgets/custom_tone_editor_sheet.dart';
import '../widgets/dop_overlays.dart';
import '../widgets/tone_selector_strip.dart';

class CameraScreen extends ConsumerStatefulWidget {
  const CameraScreen({super.key});

  @override
  ConsumerState<CameraScreen> createState() => _CameraScreenState();
}

class _CameraScreenState extends ConsumerState<CameraScreen> {
  bool _isCapturingPhoto = false;
  bool _isTogglingVideo = false;
  bool _orientationLocked = false;
  bool _trayVisible = true;
  bool _tuningExpanded = true;
  bool? _wasLandscape;

  bool _zoomIndicatorVisible = false;
  Timer? _zoomIndicatorTimer;
  double _scaleStartZoom = 1.0;
  bool _wasPinching = false;
  bool _evDragLocked = false;
  double _evDragSlop = 0.0;
  bool _evSliderVisible = false;
  Timer? _evSliderTimer;
  double _evDragAccumulator = 0.0;
  bool _isSwitchingQuality = false;

  int _countdownRemaining = 0;
  Timer? _countdownTimer;
  DateTime _ignoreHardwareShutterUntil = DateTime.fromMillisecondsSinceEpoch(0);

  void _cancelCountdown() {
    _countdownTimer?.cancel();
    _countdownTimer = null;
    if (_countdownRemaining > 0 && mounted) {
      setState(() => _countdownRemaining = 0);
    } else {
      _countdownRemaining = 0;
    }
  }

  void _toggleGridSynced(bool haptics) {
    if (haptics) HapticFeedback.selectionClick();
    final state = ref.read(cinemaCameraProvider).valueOrNull;
    final options = ref.read(cameraOptionsProvider);
    if (state != null && !state.showGrid && options.gridType == GridOverlayType.none) {
      ref.read(cameraOptionsProvider.notifier).setGridType(GridOverlayType.ruleOfThirds);
    }
    _notifier.toggleGrid();
  }

  void _armHardwareShutterCooldown([int ms = 1500]) {
    _ignoreHardwareShutterUntil =
        DateTime.now().add(Duration(milliseconds: ms));
  }

  CinemaCameraNotifier get _notifier => ref.read(cinemaCameraProvider.notifier);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;
    if (_wasLandscape != isLandscape) {
      _wasLandscape = isLandscape;
      _trayVisible = !isLandscape;
      if (isLandscape) _zoomIndicatorVisible = false;
    }
  }

  @override
  void dispose() {
    _zoomIndicatorTimer?.cancel();
    _evSliderTimer?.cancel();
    _countdownTimer?.cancel();
    if (_orientationLocked) {
      SystemChrome.setPreferredOrientations(
        AppConstants.supportedOrientations,
      );
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final asyncState = ref.watch(cinemaCameraProvider);
    final options = ref.watch(cameraOptionsProvider);

    ref.listen<AsyncValue<CinemaCameraState>>(cinemaCameraProvider,
        (prev, next) {
      final prevState = prev?.valueOrNull;
      final nextState = next.valueOrNull;
      if (nextState == null) return;

      // Unlock orientation automatically if recording ended externally (e.g. backgrounding).
      if (prevState?.isRecordingVideo == true &&
          !nextState.isRecordingVideo &&
          _orientationLocked) {
        unawaited(_unlockOrientation());
      }

      final prevTick = prevState?.hardwareShutterTick ?? 0;
      if (nextState.hardwareShutterTick == prevTick) {
        return;
      }
      if (ModalRoute.of(context)?.isCurrent != true) return;
      if (DateTime.now().isBefore(_ignoreHardwareShutterUntil)) return;
      if (_isTogglingVideo ||
          _isCapturingPhoto ||
          nextState.isProcessingVideo ||
          nextState.isCapturing) {
        return;
      }
      final isVideo = nextState.captureMode.isVideo;
      if (isVideo) {
        _handleVideoToggle(options.hapticFeedback);
      } else {
        _triggerPhotoWithTimer(options.hapticFeedback);
      }
    });

    return Scaffold(
      backgroundColor: AppTheme.backgroundBlack,
      body: asyncState.when(
        loading: () => const _CinemaLoadingView(),
        error: (error, _) => _CinemaErrorView(
          message: _describe(error),
          onRetry: () => ref.invalidate(cinemaCameraProvider),
        ),
        data: (state) => _buildProLayout(state, options),
      ),
    );
  }

  // ------------------------------------------------------------------ layout

  Widget _buildProLayout(CinemaCameraState state, CameraOptionsState options) {
    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;

    // Zen Mode: pure optical viewfinder + minimal shutter + 1-tap exit pill!
    if (state.zenModeEnabled) {
      return Stack(
        fit: StackFit.expand,
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              return _buildViewfinderStack(
                state: state,
                options: options,
                viewport: Size(constraints.maxWidth, constraints.maxHeight),
                isLandscape: isLandscape,
                zenMode: true,
              );
            },
          ),
          Positioned(
            top: 12,
            right: 14,
            child: SafeArea(
              child: GestureDetector(
                onTap: () {
                  if (options.hapticFeedback) HapticFeedback.selectionClick();
                  _notifier.toggleZenMode();
                },
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.62),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                      color: AppTheme.cinemaAmber.withValues(alpha: 0.6),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.visibility_rounded,
                        color: AppTheme.cinemaAmber,
                        size: 14,
                      ),
                      const SizedBox(width: 5),
                      Text(
                        'HUD',
                        style: AppTheme.monoStyle(
                          color: AppTheme.cinemaAmber,
                          fontSize: 10,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (isLandscape)
            Positioned(
              right: 22,
              top: 0,
              bottom: 0,
              child: SafeArea(
                child: Center(
                  child: _buildShutterButton(
                    state,
                    options.hapticFeedback,
                    size: 68,
                  ),
                ),
              ),
            )
          else
            Positioned(
              left: 0,
              right: 0,
              bottom: 24,
              child: SafeArea(
                top: false,
                child: Center(
                  child: _buildShutterButton(
                    state,
                    options.hapticFeedback,
                    size: 72,
                  ),
                ),
              ),
            ),
        ],
      );
    }

    if (isLandscape) {
      return _buildLandscapeStack(state, options);
    }

    return Column(
      children: [
        // 1. Top Precision Telemetry Strip (Blackmagic / Leica style)
        _buildTelemetryStrip(state, options.hapticFeedback),
        // 2. Unobstructed Viewfinder with Vintage Frame Mask & DOP Overlays
        Expanded(
          child: ClipRect(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final size = Size(constraints.maxWidth, constraints.maxHeight);
                return _buildViewfinderStack(
                  state: state,
                  options: options,
                  viewport: size,
                  isLandscape: false,
                );
              },
            ),
          ),
        ),
        // 3. Bottom Tactile Precision Deck
        _buildBottomDeck(state, options, isLandscape: false),
      ],
    );
  }

  Widget _buildLandscapeStack(
    CinemaCameraState state,
    CameraOptionsState options,
  ) {
    final haptics = options.hapticFeedback;
    return Column(
      children: [
        // 1. Sleek Top Precision Telemetry Strip (respects Dynamic Island left/right safe area)
        _buildTelemetryStrip(state, haptics, compact: true),
        // 2. Pro 3-Column Cinema Studio Deck: Left Tools Rail | Full Viewfinder | Right Shutter Grip
        Expanded(
          child: Row(
            children: [
              // Left Quick-Tools Rail (clears Dynamic Island on Landscape Right)
              _buildLandscapeLeftRail(state, haptics),
              // Center Unobstructed 16:9 Viewfinder
              Expanded(
                child: ClipRect(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final size =
                          Size(constraints.maxWidth, constraints.maxHeight);
                      return _buildViewfinderStack(
                        state: state,
                        options: options,
                        viewport: size,
                        isLandscape: true,
                      );
                    },
                  ),
                ),
              ),
              // Right Tactile Cinema Grip Rail (clears Dynamic Island on Landscape Left)
              _buildLandscapeRightRail(state, haptics),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildLandscapeLeftRail(CinemaCameraState state, bool haptics) {
    return Container(
      decoration: const BoxDecoration(
        color: AppTheme.backgroundBlack,
        border: Border(
          right: BorderSide(color: AppTheme.hairline, width: 0.7),
        ),
      ),
      child: SafeArea(
        top: false,
        bottom: false,
        right: false,
        child: SizedBox(
          width: 56,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                _GlassMiniButton(
                  icon: Icons.grid_3x3_rounded,
                  active: state.showGrid,
                  semanticLabel: AppStrings.of(context).grid,
                  onTap: () => _toggleGridSynced(haptics),
                ),
                _GlassMiniButton(
                  icon: _flashIcon(state.flashMode),
                  active: state.flashMode != FlashMode.off,
                  semanticLabel: 'Flash / Torch',
                  onTap: () {
                    if (haptics) HapticFeedback.selectionClick();
                    _notifier.cycleFlashMode();
                  },
                ),
                _GlassTextChip(
                  label: state.captureMode.isVideo
                      ? (state.timelapseInterval > 0
                          ? '${state.timelapseInterval.round()}s'
                          : 'TL')
                      : '${state.timerSeconds}s',
                  icon: !state.captureMode.isVideo && state.timerSeconds == 0
                      ? Icons.timer_outlined
                      : null,
                  active: state.captureMode.isVideo
                      ? state.timelapseInterval > 0
                      : state.timerSeconds > 0,
                  semanticLabel: AppStrings.of(context).photoTimer,
                  onTap: () {
                    if (haptics) HapticFeedback.selectionClick();
                    if (state.captureMode.isVideo) {
                      _notifier.cycleTimelapseInterval();
                    } else {
                      _notifier.cycleTimerSeconds();
                    }
                  },
                ),
                _GlassMiniButton(
                  icon: Icons.compare_rounded,
                  active: state.splitCompareEnabled,
                  semanticLabel: AppStrings.of(context).toggleSplit,
                  onTap: () {
                    if (haptics) HapticFeedback.selectionClick();
                    _notifier.toggleSplitCompare();
                  },
                ),
                _GlassTextChip(
                  label: 'WM',
                  active:
                      state.watermarkStyle != 'none' || state.watermarkDateStamp,
                  semanticLabel: AppStrings.of(context).frameBorder,
                  onTap: () => _openWatermarkSheet(haptics),
                  onLongPress: () => _quickDisableWatermark(haptics),
                ),
                if (state.captureMode.isVideo && state.proCapabilities.available)
                  _GlassTextChip(
                    label: '180°',
                    active: state.is180ShutterLocked,
                    semanticLabel: AppStrings.of(context).rule180,
                    onTap: () {
                      if (haptics) HapticFeedback.selectionClick();
                      _notifier.toggle180DegreeShutter();
                    },
                  ),
                _GlassMiniButton(
                  icon: Icons.visibility_off_outlined,
                  active: state.zenModeEnabled,
                  semanticLabel: 'Zen HUD',
                  onTap: () {
                    if (haptics) HapticFeedback.selectionClick();
                    _notifier.toggleZenMode();
                  },
                ),
                _GlassTextChip(
                  label: 'HL',
                  active: state.highlightMeteringEnabled,
                  semanticLabel: AppStrings.of(context).hlMetering,
                  onTap: () {
                    if (haptics) HapticFeedback.selectionClick();
                    _notifier.setHighlightMeteringEnabled(
                      !state.highlightMeteringEnabled,
                    );
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLandscapeRightRail(CinemaCameraState state, bool haptics) {
    final thumbPath = state.latestGalleryThumbPath;
    final hasThumb = thumbPath != null &&
        thumbPath.isNotEmpty &&
        File(thumbPath).existsSync();

    return Container(
      decoration: const BoxDecoration(
        color: AppTheme.backgroundBlack,
        border: Border(
          left: BorderSide(color: AppTheme.hairline, width: 0.7),
        ),
      ),
      child: SafeArea(
        top: false,
        bottom: false,
        left: false,
        child: SizedBox(
          width: 112,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 8),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                // Top: M (Pro Control Drawer) + Flip Camera
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    GestureDetector(
                      onTap: () => _openDrawer(0, haptics),
                      child: Container(
                        width: 38,
                        height: 38,
                        decoration: BoxDecoration(
                          color: state.isManualCaptureActive
                              ? AppTheme.cinemaAmber.withValues(alpha: 0.16)
                              : AppTheme.cardDark,
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: state.isManualCaptureActive
                                ? AppTheme.cinemaAmber
                                : Colors.white24,
                            width: 1.0,
                          ),
                        ),
                        child: Center(
                          child: Text(
                            'M',
                            style: TextStyle(
                              color: state.isManualCaptureActive
                                  ? AppTheme.cinemaAmber
                                  : Colors.white,
                              fontSize: 12.5,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      ),
                    ),
                    _CircleControl(
                      icon: Icons.cameraswitch_rounded,
                      active: false,
                      onTap: state.isRecordingVideo ? null : _switchCamera,
                    ),
                  ],
                ),

                // Center: Tactile Shutter / Record Ring (+ Pause/Resume while recording)
                Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _buildShutterButton(state, haptics, size: 66),
                    if (state.isRecordingVideo) ...[
                      const SizedBox(height: 8),
                      _CircleControl(
                        icon: state.isRecordingPaused
                            ? Icons.play_arrow_rounded
                            : Icons.pause_rounded,
                        active: state.isRecordingPaused,
                        onTap: () {
                          if (haptics) HapticFeedback.mediumImpact();
                          _notifier.togglePauseVideoRecording();
                        },
                      ),
                    ],
                  ],
                ),

                // Bottom: LUT Tray Toggle + Gallery Thumbnail
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    _CircleControl(
                      icon: _trayVisible
                          ? Icons.keyboard_arrow_down_rounded
                          : Icons.palette_outlined,
                      active: _trayVisible,
                      onTap: () {
                        if (haptics) HapticFeedback.selectionClick();
                        setState(() => _trayVisible = !_trayVisible);
                      },
                    ),
                    GestureDetector(
                      onTap: state.isRecordingVideo
                          ? null
                          : () async {
                              if (haptics) HapticFeedback.selectionClick();
                              _notifier.pauseCameraSession();
                              await context.push('/gallery');
                              if (mounted) {
                                _armHardwareShutterCooldown();
                                _notifier.resumeCameraSession();
                                unawaited(_notifier.refreshLatestThumb());
                              }
                            },
                      child: Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: AppTheme.cardDark,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.22),
                            width: 1.0,
                          ),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: hasThumb
                            ? Image.file(
                                File(thumbPath),
                                fit: BoxFit.cover,
                                errorBuilder: (_, __, ___) => const Icon(
                                  Icons.photo_library_outlined,
                                  color: Colors.white70,
                                  size: 18,
                                ),
                              )
                            : const Icon(
                                Icons.photo_library_outlined,
                                color: Colors.white70,
                                size: 18,
                              ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // --------------------------------------------------------- top telemetry

  Widget _buildTelemetryStrip(
    CinemaCameraState state,
    bool haptics, {
    bool translucent = false,
    bool compact = false,
  }) {
    final s = AppStrings.of(context);
    final isVideo = state.captureMode.isVideo;
    final resLabel = state.resolution.isMaxSensor ? '4K' : state.resolution.label;
    final resText = isVideo
        ? (state.offSpeedFps >= 60
            ? '$resLabel·${state.offSpeedFps}→24'
            : '$resLabel·${state.frameRate.label}')
        : (state.hiRes48MP ? '48MP' : state.resolution.label);
    final antiFlickerActive =
        isVideo && !state.manualExposureEnabled && state.antiFlickerMode != 'off';
    final shutterText = state.is180ShutterLocked
        ? state.shutterAngleLabel
        : state.manualExposureEnabled
        ? state.shutterLabel
        : (antiFlickerActive ? '${state.antiFlickerLabel} AF' : 'AUTO');
    final isoText =
        state.manualExposureEnabled ? '${state.iso.round()}' : 'AUTO';
    final wbText =
        state.manualWhiteBalanceEnabled ? '${state.whiteBalanceKelvin}K' : 'AUTO';
    final frameText = state.frameFormat.label;

    return Container(
      decoration: BoxDecoration(
        color: translucent
            ? Colors.black.withValues(alpha: 0.62)
            : AppTheme.backgroundBlack,
        border: const Border(
          bottom: BorderSide(color: AppTheme.hairline, width: 0.7),
        ),
      ),
      child: SafeArea(
        bottom: false,
        child: SizedBox(
          height: compact ? 38 : 46,
          child: Row(
            children: [
              _TelemetryCell(
                label: s.resFps,
                value: resText,
                accent: state.proResEnabled || state.directLutRecordingEnabled,
                onTap: () => _openDrawer(3, haptics),
              ),
              _TelemetryDivider(),
              _TelemetryCell(
                label: s.shutter,
                value: shutterText,
                accent: state.manualExposureEnabled || antiFlickerActive || state.is180ShutterLocked,
                onTap: () => _openDrawer(0, haptics),
              ),
              _TelemetryDivider(),
              _TelemetryCell(
                label: s.iso,
                value: isoText,
                accent: state.manualExposureEnabled,
                onTap: () => _openDrawer(0, haptics),
              ),
              _TelemetryDivider(),
              _TelemetryCell(
                label: s.wb,
                value: wbText,
                accent: state.manualWhiteBalanceEnabled,
                onTap: () => _openDrawer(0, haptics),
              ),
              _TelemetryDivider(),
              _TelemetryCell(
                label: s.frameFormat.split(' ').first,
                value: frameText,
                accent: state.effectiveFrameAspectRatio > 0.1,
                onTap: () => _openDrawer(2, haptics),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ------------------------------------------------------------- viewfinder

  Widget _buildViewfinderStack({
    required CinemaCameraState state,
    required CameraOptionsState options,
    required Size viewport,
    required bool isLandscape,
    bool zenMode = false,
  }) {
    final isVideo = state.captureMode.isVideo;
    final hasLiveMetal = state.isGpuGradingActive;
    final preview = state.previewSize;
    final short = preview.shortestSide > 1 ? preview.shortestSide : 1080.0;
    final long = preview.longestSide > 1 ? preview.longestSide : 1920.0;
    final geometry = ViewfinderGeometry(
      viewport: viewport,
      sensor: isLandscape ? Size(long, short) : Size(short, long),
      fit: state.captureMode.isVideo ? BoxFit.contain : BoxFit.cover,
      desqueeze: state.anamorphicDesqueeze,
      aspect: state.effectiveFrameAspectRatio,
    );

    return Stack(
      fit: StackFit.expand,
      children: [
        if (state.liveMetalTextureId != null)
          _buildInteractiveFeed(
            state: state,
            geometry: geometry,
            haptics: options.hapticFeedback,
            isLandscape: isLandscape,
            hasLiveMetal: hasLiveMetal,
          )
        else
          const _CinemaLoadingView(),

        // Composition grid + Open Gate 4:3 Dual Safe-Frame Guide (16:9 + 9:16)
        // In Open Gate 4:3 Video mode, align grid + dual guides strictly to the
        // exact live sensor bounds so 16:9 & 9:16 crops match recorded pixels!
        if (!zenMode && state.captureMode.isVideo && state.resolution.isOpenGate)
          Positioned.fill(
            child: IgnorePointer(
              child: Center(
                child: AspectRatio(
                  aspectRatio: state.previewSize.shortestSide > 1
                      ? (isLandscape
                          ? state.previewSize.longestSide /
                              state.previewSize.shortestSide
                          : state.previewSize.shortestSide /
                              state.previewSize.longestSide)
                      : (isLandscape ? 4.0 / 3.0 : 3.0 / 4.0),
                  child: CinematicViewfinderOverlay(
                    activeToneName: state.selectedTone.name,
                    showGrid: state.showGrid,
                    showOpenGateDualGuide: state.openGateDualGuideEnabled,
                    isLandscape: isLandscape,
                  ),
                ),
              ),
            ),
          )
        else if (!zenMode)
          CinematicViewfinderOverlay(
            activeToneName: state.selectedTone.name,
            showGrid: state.showGrid,
            showOpenGateDualGuide: false,
            isLandscape: isLandscape,
          ),

        // Dynamic Vintage & Cinema Frame Mask (1:1, 4:5, 6:7, 3:2, 16:9, 2.39, XPan)
        if (state.effectiveFrameAspectRatio > 0.1)
          IgnorePointer(
            child: _FrameAspectMask(
              aspectRatio: geometry.frame.width / geometry.frame.height,
              isLandscape: isLandscape,
            ),
          ),

        // Tahap 2 Horizon Level Overlay (isolated 120Hz ValueListenableBuilder!)
        if (!zenMode && state.horizonLevelEnabled)
          RepaintBoundary(
            child: ValueListenableBuilder<double>(
              valueListenable: _notifier.horizonNotifier,
              builder: (_, deg, __) => HorizonLevelOverlay(degrees: deg),
            ),
          ),

        // Split-Screen RAW | LUT micro labels when Live Split Compare is active
        if (state.splitCompareEnabled)
          Positioned(
            top: 42,
            left: 0,
            right: 0,
            child: IgnorePointer(
              child: Row(
                children: [
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: Padding(
                        padding: const EdgeInsets.only(right: 10),
                        child: _MicroTag(label: 'RAW', amber: false),
                      ),
                    ),
                  ),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Padding(
                        padding: const EdgeInsets.only(left: 10),
                        child: _MicroTag(label: 'LUT', amber: true),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),

        // Tap-to-focus / Long-Press AE/AF LOCK reticle
        if (state.focusPoint != null)
          Positioned(
            left: state.focusPoint!.dx - 32,
            top: state.focusPoint!.dy - 32,
            child: IgnorePointer(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 64,
                    height: 64,
                    decoration: BoxDecoration(
                      border: Border.all(
                        color: AppTheme.cinemaAmber,
                        width: state.isAeAfLocked ? 2.0 : 1.4,
                      ),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: state.isAeAfLocked
                        ? Center(
                            child: Container(
                              width: 46,
                              height: 46,
                              decoration: BoxDecoration(
                                border: Border.all(
                                  color: AppTheme.cinemaAmber
                                      .withValues(alpha: 0.55),
                                  width: 1.0,
                                ),
                                borderRadius: BorderRadius.circular(5),
                              ),
                            ),
                          )
                        : null,
                  ),
                  if (state.isAeAfLocked) ...[
                    const SizedBox(height: 3),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5,
                        vertical: 1.5,
                      ),
                      decoration: BoxDecoration(
                        color: AppTheme.cinemaAmber,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        'LOCK',
                        style: AppTheme.monoStyle(
                          color: Colors.black,
                          fontSize: 8,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),

        // Direct Viewfinder Vertical EV Exposure Swipe HUD
        if (_evSliderVisible)
          Positioned(
            right: 16,
            top: 0,
            bottom: 0,
            child: IgnorePointer(
              child: Center(child: _buildVerticalEvIndicator(state)),
            ),
          ),

        // Unified Non-Overlapping Top HUD:
        // Tier 1: Left alerts (WARM/DROP) · Center REC timecode / AE-AF Lock · Right Audio dB Meter
        // Tier 2: LiveScope + Active DOP chips placed cleanly below Tier 1.
        if (!zenMode || state.isRecordingVideo || state.isAeAfLocked)
          Positioned(
            top: 8,
            left: 10,
            right: 10,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (state.isRecordingVideo ||
                    state.isAeAfLocked ||
                    (!zenMode && isVideo && state.audioMeterEnabled) ||
                    (!zenMode &&
                        (state.thermalState >= 2 ||
                            (state.isRecordingVideo &&
                                state.droppedFrames > 0)))) ...[
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      if (!zenMode &&
                          (state.thermalState >= 2 ||
                              (state.isRecordingVideo &&
                                  state.droppedFrames > 0)))
                        _buildTopAlertChips(state)
                      else
                        const SizedBox(width: 4),
                      if (state.isRecordingVideo)
                        Flexible(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: _buildRecordingBadge(state),
                            ),
                          ),
                        )
                      else if (state.isAeAfLocked)
                        GestureDetector(
                          onTap: () {
                            if (options.hapticFeedback) {
                              HapticFeedback.selectionClick();
                            }
                            _notifier.unlockAeAf();
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 4),
                            decoration: BoxDecoration(
                              color: AppTheme.cinemaAmber,
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.lock_rounded,
                                  color: Colors.black,
                                  size: 11,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  'AE/AF LOCK',
                                  style: AppTheme.monoStyle(
                                    color: Colors.black,
                                    fontSize: 9.5,
                                    fontWeight: FontWeight.w900,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        )
                      else
                        const Spacer(),
                      if (!zenMode && isVideo && state.audioMeterEnabled)
                        Flexible(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerRight,
                            child: RepaintBoundary(
                              child: ValueListenableBuilder<double>(
                                valueListenable: _notifier.audioPeakNotifier,
                                builder: (_, db, __) =>
                                    AudioMeterOverlay(peakDb: db),
                              ),
                            ),
                          ),
                        )
                      else
                        const SizedBox(width: 4),
                    ],
                  ),
                  if (!zenMode) const SizedBox(height: 6),
                ],
                if (!zenMode) ...[
                  if (state.liveScopeEnabled) ...[
                    Align(
                      alignment: Alignment.centerLeft,
                      child: RepaintBoundary(
                        child: ValueListenableBuilder<Map<String, dynamic>?>(
                          valueListenable: _notifier.liveScopeNotifier,
                          builder: (_, scope, __) =>
                              LiveCameraScopeMini(scopeData: scope),
                        ),
                      ),
                    ),
                    const SizedBox(height: 6),
                  ],
                  _buildActiveBadges(
                    state,
                    hasLiveMetal,
                    options.hapticFeedback,
                  ),
                ],
              ],
            ),
          ),

        if (!zenMode && !isLandscape) ...[
          // Portrait Zoom indicator pill + Floating A<->B Focus Pull button
          if (state.isZoomed ||
              _zoomIndicatorVisible ||
              (state.focusMarkerA != null && state.focusMarkerB != null))
            Positioned(
              left: 0,
              right: 0,
              bottom: 58,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (state.isZoomed || _zoomIndicatorVisible)
                    _buildZoomIndicator(state),
                  if ((state.isZoomed || _zoomIndicatorVisible) &&
                      state.focusMarkerA != null &&
                      state.focusMarkerB != null)
                    const SizedBox(width: 8),
                  if (state.focusMarkerA != null && state.focusMarkerB != null)
                    GestureDetector(
                      onTap: () {
                        if (options.hapticFeedback) {
                          HapticFeedback.mediumImpact();
                        }
                        _notifier.triggerFocusPullAB();
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4.5,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.72),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: AppTheme.cinemaAmber,
                            width: 1.0,
                          ),
                        ),
                        child: Text(
                          'PULL ${state.focusAtB ? 'B→A' : 'A→B'} · ${state.focusPullDuration}s',
                          style: AppTheme.monoStyle(
                            color: AppTheme.cinemaAmber,
                            fontSize: 9.5,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),

          // Portrait Bottom-of-viewfinder clean Lens Switcher + Quick Tools
          Positioned(
            left: 10,
            right: 10,
            bottom: 16,
            child: _buildViewfinderBottomRow(state, options.hapticFeedback),
          ),
        ] else if (!zenMode && isLandscape) ...[
          if (state.focusMarkerA != null && state.focusMarkerB != null)
            Positioned(
              left: 0,
              right: 0,
              bottom: 52,
              child: Center(
                child: GestureDetector(
                  onTap: () {
                    if (options.hapticFeedback) HapticFeedback.mediumImpact();
                    _notifier.triggerFocusPullAB();
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4.5,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.72),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: AppTheme.cinemaAmber,
                        width: 1.0,
                      ),
                    ),
                    child: Text(
                      'PULL ${state.focusAtB ? 'B→A' : 'A→B'} · ${state.focusPullDuration}s',
                      style: AppTheme.monoStyle(
                        color: AppTheme.cinemaAmber,
                        fontSize: 9.5,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          // Landscape Clean Floating Bottom Controls (zero collision with Left/Right rails!)
          Positioned(
            left: 10,
            right: 10,
            bottom: 8,
            child: _buildLandscapeCenterBottomControls(
              state,
              options.hapticFeedback,
            ),
          ),
        ],

        // Self-Timer countdown overlay
        if (_countdownRemaining > 0)
          Positioned.fill(
            child: IgnorePointer(
              child: ColoredBox(
                color: Colors.black.withValues(alpha: 0.25),
                child: Center(
                  child: Text(
                    '$_countdownRemaining',
                    style: AppTheme.monoStyle(
                      color: AppTheme.cinemaAmber,
                      fontSize: 84,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
              ),
            ),
          ),

        // Processing overlay
        if (state.isProcessingVideo) _buildProcessingOverlay(state),
      ],
    );
  }

  Widget _buildInteractiveFeed({
    required CinemaCameraState state,
    required ViewfinderGeometry geometry,
    required bool haptics,
    required bool isLandscape,
    required bool hasLiveMetal,
  }) {
    // Normalize to short/long side first so the feed box always matches the
    // live UI orientation, regardless of how native reported the dimensions.
    final previewSize = state.previewSize;
    final shortSide = previewSize.shortestSide > 1 ? previewSize.shortestSide : 1080.0;
    final longSide = previewSize.longestSide > 1 ? previewSize.longestSide : 1920.0;
    final feedWidth = isLandscape ? longSide : shortSide;
    final feedHeight = isLandscape ? shortSide : longSide;

    final textureFeed = RepaintBoundary(
      child: ColoredBox(
        color: Colors.black,
        child: SizedBox.expand(
          child: FittedBox(
            // Show the whole recorded video frame in every aspect.
            fit: state.captureMode.isVideo ? BoxFit.contain : BoxFit.cover,
            child: SizedBox(
              width: feedWidth,
              height: feedHeight,
              child: Texture(textureId: state.liveMetalTextureId!),
            ),
          ),
        ),
      ),
    );

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: (details) =>
          _handleFocusTap(details.localPosition, geometry, haptics),
      onLongPressStart: (details) =>
          _handleAeAfLongPress(details.localPosition, geometry, haptics),
      onScaleStart: (details) {
        _scaleStartZoom = state.zoomLevel;
        _evDragAccumulator = state.exposureOffset;
        _wasPinching = details.pointerCount >= 2;
        _evDragLocked = false;
        _evDragSlop = 0.0;
      },
      onScaleUpdate: (details) {
        if (details.pointerCount >= 2) {
          _wasPinching = true;
          _evDragLocked = false;
          _flashZoomIndicator();
          _notifier.setZoomLevel(_scaleStartZoom * details.scale);
        } else if (!_wasPinching &&
            details.pointerCount == 1 &&
            !state.manualExposureEnabled) {
          final dx = details.focalPointDelta.dx.abs();
          final dy = details.focalPointDelta.dy;
          if (!_evDragLocked) {
            if (dy.abs() > dx * 1.3) {
              _evDragSlop += dy.abs();
              if (_evDragSlop >= 10.0) {
                _evDragLocked = true;
              }
            }
          }
          if (_evDragLocked && dy.abs() > 0.3) {
            // 1-finger vertical swipe directly adjusts EV exposure (-2.0..+2.0)!
            final nextEv = (_evDragAccumulator - dy / 105.0)
                .clamp(state.minExposure, state.maxExposure);
            _evDragAccumulator = nextEv;
            _flashEvSlider();
            _notifier.setExposureOffset(nextEv);
          }
        }
      },
      onScaleEnd: (_) {
        _wasPinching = false;
        _evDragLocked = false;
        _evDragSlop = 0.0;
        if (_zoomIndicatorVisible) {
          _zoomIndicatorTimer?.cancel();
          _zoomIndicatorTimer = Timer(const Duration(milliseconds: 1200), () {
            if (mounted) setState(() => _zoomIndicatorVisible = false);
          });
        }
        if (_evSliderVisible) {
          _evSliderTimer?.cancel();
          _evSliderTimer = Timer(const Duration(milliseconds: 1600), () {
            if (mounted) setState(() => _evSliderVisible = false);
          });
        }
      },
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (hasLiveMetal)
            textureFeed
          else
            ColorFiltered(
              colorFilter: ColorFilter.matrix(state.activeColorMatrix),
              child: textureFeed,
            ),
          if (!hasLiveMetal && !state.filmLook.isNeutral)
            IgnorePointer(
              child: _FilmPreviewOverlay(look: state.filmLook),
            ),
        ],
      ),
    );
  }

  Widget _buildTopAlertChips(CinemaCameraState state) {
    final hasThermalWarn = state.thermalState >= 2;
    final hasDropWarn = state.isRecordingVideo && state.droppedFrames > 0;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (hasThermalWarn)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: AppTheme.cinemaRed.withValues(alpha: 0.90),
              borderRadius: BorderRadius.circular(5),
            ),
            child: Text(
              state.thermalState >= 3 ? 'OVERHEAT' : 'WARM',
              style: AppTheme.monoStyle(
                color: Colors.white,
                fontSize: 8.5,
                fontWeight: FontWeight.w900,
              ),
            ),
          ),
        if (hasThermalWarn && hasDropWarn) const SizedBox(width: 4),
        if (hasDropWarn)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: Colors.deepOrange.withValues(alpha: 0.90),
              borderRadius: BorderRadius.circular(5),
            ),
            child: Text(
              'DROP ${state.droppedFrames}',
              style: AppTheme.monoStyle(
                color: Colors.white,
                fontSize: 8.5,
                fontWeight: FontWeight.w900,
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildActiveBadges(
    CinemaCameraState state,
    bool hasLiveMetal,
    bool haptics,
  ) {
    final hasDesqueeze = state.anamorphicDesqueeze > 1.02;
    final isTorchOn = state.flashMode == FlashMode.torch;
    final chips = <String>[
      if (state.captureMode.isVideo && state.resolution.isOpenGate) '4:3 OG',
      if (state.captureMode.isVideo && state.slowMoLabel.isNotEmpty)
        state.slowMoLabel,
      if (state.captureMode.isVideo) state.recordingLookLabel
      else if (hasLiveMetal) 'METAL',
      if (state.isRecordingVideo && state.measuredFps > 0) '${state.measuredFps.toStringAsFixed(1)} FPS',
      if (state.captureMode.isVideo && state.sourceBits == 8 && state.isTenBitVideoCodec) '8B IN',
      if (state.captureMode.isVideo && state.exposureLimited) 'ISO LIMIT',
      if (state.captureMode.isVideo && state.digitalZoom) 'DIGITAL',
      if (state.captureMode.isVideo &&
          state.videoCodecShortLabel.isNotEmpty)
        state.videoCodecShortLabel,
      if (state.captureMode.isVideo && state.gyroflowEnabled) 'GYRO',
      if (state.captureMode.isVideo && state.audioFormat == 'lpcm24') 'LPCM24',
      if (state.lutPrecisionMaster && state.hasRenderableLook) '65³',
      if (!state.isRecordingVideo &&
          state.captureMode.isVideo &&
          state.remainingStorageLabel.isNotEmpty)
        '~${state.remainingStorageLabel}',
      if (state.captureMode.isVideo) 'STAB ${state.stabilizationLabel}',
      if (state.hiRes48MP && state.captureMode.isPhoto) '48MP',
      if (state.processZeroEnabled && state.captureMode.isPhoto)
        state.saveDngRaw ? 'RAW+DNG' : 'RAW',
      if (state.processZeroEnabled &&
          state.nightStack &&
          state.captureMode.isPhoto)
        'STACK',
      if (state.heif10Bit && state.captureMode.isPhoto) '10B',
      if (state.watermarkStyle != 'none')
        'WM · ${WatermarkFramePreset.labelFor(state.watermarkStyle).toUpperCase()}'
      else if (state.watermarkDateStamp)
        'DATE',
      if (state.appleLogEnabled) 'LOG',
      if (state.focusPeakingEnabled) 'PEAK',
      if (state.zebraEnabled)
        state.zebraMode == 'skin'
            ? 'ZEBRA · SKIN'
            : (state.zebraMode == 'midGrey'
                ? 'ZEBRA · GREY'
                : 'ZEBRA ${(state.zebraThreshold * 100).round()}%'),
      if (state.falseColorEnabled)
        state.falseColorPreLut ? 'IRE · PRE' : 'IRE',
      if (state.manualFocusEnabled) 'MF',
    ];
    if (chips.isEmpty && !hasDesqueeze && !isTorchOn) {
      return const SizedBox.shrink();
    }

    return Wrap(
      spacing: 4,
      runSpacing: 4,
      children: [
        if (isTorchOn)
          GestureDetector(
            onTap: () {
              if (haptics) HapticFeedback.selectionClick();
              final next = state.torchLevel < 0.35
                  ? 0.50
                  : (state.torchLevel < 0.70
                      ? 0.75
                      : (state.torchLevel < 0.95 ? 1.0 : 0.25));
              _notifier.setTorchLevel(next);
            },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: AppTheme.cinemaAmber.withValues(alpha: 0.22),
                borderRadius: BorderRadius.circular(5),
                border: Border.all(color: AppTheme.cinemaAmber, width: 0.8),
              ),
              child: Text(
                'LED ${(state.torchLevel * 100).round()}%',
                style: AppTheme.monoStyle(
                  color: AppTheme.cinemaAmber,
                  fontSize: 8.5,
                  fontWeight: FontWeight.w900,
                ),
              ),
            ),
          ),
        if (hasDesqueeze)
          GestureDetector(
            onTap: state.isRecordingVideo
                ? null
                : () {
                    if (haptics) HapticFeedback.mediumImpact();
                    _notifier.setAnamorphicDesqueeze(1.0);
                    ScaffoldMessenger.of(context)
                      ..hideCurrentSnackBar()
                      ..showSnackBar(
                        SnackBar(
                          content: Text(
                            AppStrings.of(context).desqueezeDisabled,
                            style: const TextStyle(fontSize: 12),
                          ),
                          backgroundColor: AppTheme.cardDark,
                          behavior: SnackBarBehavior.floating,
                          duration: const Duration(milliseconds: 1800),
                        ),
                      );
                  },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: AppTheme.cinemaRed.withValues(alpha: 0.88),
                borderRadius: BorderRadius.circular(5),
              ),
              child: Text(
                'DESQ ${state.anamorphicDesqueeze.toStringAsFixed(2)}× ✕',
                style: AppTheme.monoStyle(
                  color: Colors.white,
                  fontSize: 9.0,
                  fontWeight: FontWeight.w900,
                ),
              ),
            ),
          ),
        ...chips.map(
          (label) => Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2.5),
            decoration: BoxDecoration(
              color: AppTheme.scrimHud,
              borderRadius: BorderRadius.circular(5),
              border: Border.all(
                color: AppTheme.cinemaAmber.withValues(alpha: 0.62),
                width: 0.8,
              ),
            ),
            child: Text(
              label,
              style: AppTheme.monoStyle(
                color: AppTheme.cinemaAmber,
                fontSize: 9.0,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildLandscapeCenterBottomControls(
    CinemaCameraState state,
    bool haptics,
  ) {
    final s = AppStrings.of(context);
    final isBack = state.lensDirection == CameraLensDirection.back;
    final showLenses = isBack && state.backLenses.length > 1;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (state.isZoomed || _zoomIndicatorVisible) ...[
          _buildZoomIndicator(state),
          const SizedBox(height: 6),
        ],
        if (_trayVisible) ...[
          Container(
            padding: const EdgeInsets.symmetric(vertical: 6),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.72),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: Colors.white12, width: 0.8),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ToneSelectorStrip(
                  tones: state.orderedTones,
                  selectedTone: state.selectedTone,
                  favoriteToneIds: state.favoriteToneIds,
                  isProUnlocked: ref.watch(licenseProvider).isPro,
                  onToggleFavorite: (t) => _notifier.toggleFavoriteTone(t.id),
                  onToneSelected: _handleToneSelected,
                  onOpenCustomCreator: _openCustomToneEditor,
                  onDeleteCustomTone: _confirmDeleteTone,
                  compact: true,
                ),
                const SizedBox(height: 4),
                _buildRecipeRow(state, haptics, compact: true),
                const SizedBox(height: 2),
                _buildMixSlider(state, s),
              ],
            ),
          ),
          const SizedBox(height: 6),
        ],
        // Clean single row: Lens Switcher + Mode Selector (zero collision!)
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (showLenses) ...[
              Container(
                padding: const EdgeInsets.all(3),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.62),
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: Colors.white12, width: 0.8),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < state.backLenses.length; i++)
                      GestureDetector(
                        onTap: () => _onTapBackLens(i, state, haptics),
                        onLongPress: state.zoomRampSpeed > 0.2
                            ? () => _onTapBackLens(
                                  i,
                                  state,
                                  haptics,
                                  smoothRamp: true,
                                )
                            : null,
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 140),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: state.activeBackLensIndex == i
                                ? AppTheme.cinemaAmber
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Text(
                            state.activeBackLensIndex == i
                                ? state.backLenses[i].focalLabel
                                : '${state.backLenses[i].focalMm}',
                            style: AppTheme.monoStyle(
                              color: state.activeBackLensIndex == i
                                  ? Colors.black
                                  : Colors.white70,
                              fontSize: 9.5,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
            ],
            Flexible(
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.62),
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: Colors.white12, width: 0.8),
                ),
                child: _buildModeSelector(state, s, haptics),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Future<void> _onTapBackLens(
    int index,
    CinemaCameraState state,
    bool haptics, {
    bool smoothRamp = false,
  }) async {
    if (haptics) {
      if (smoothRamp) {
        HapticFeedback.mediumImpact();
      } else {
        HapticFeedback.selectionClick();
      }
    }
    final res = await _notifier.selectLensOrZoom(
      index,
      smoothRamp: smoothRamp,
    );
    if (!mounted) return;
    if (state.isRecordingVideo || smoothRamp) {
      _flashZoomIndicator();
    }
    if (res != null && res.startsWith('wider_locked:')) {
      final baseMm = int.tryParse(res.split(':').last) ?? 24;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              AppStrings.of(context).recordingZoomRange(baseMm),
              style: const TextStyle(fontSize: 12),
            ),
            backgroundColor: AppTheme.cardDark,
            behavior: SnackBarBehavior.floating,
            duration: const Duration(milliseconds: 2200),
          ),
        );
    }
  }

  Widget _buildViewfinderBottomRow(CinemaCameraState state, bool haptics) {
    final isBack = state.lensDirection == CameraLensDirection.back;
    final showLenses = isBack && state.backLenses.length > 1;

    return Row(
      children: [
        // Left: Grid + Flash + Timer/Timelapse
        _GlassMiniButton(
          icon: Icons.grid_3x3_rounded,
          active: state.showGrid,
          semanticLabel: AppStrings.of(context).grid,
          onTap: () => _toggleGridSynced(haptics),
        ),
        const SizedBox(width: 2),
        _GlassMiniButton(
          icon: _flashIcon(state.flashMode),
          active: state.flashMode != FlashMode.off,
          semanticLabel: 'Flash / Torch',
          onTap: () {
            if (haptics) HapticFeedback.selectionClick();
            _notifier.cycleFlashMode();
          },
        ),
        const SizedBox(width: 2),
        _GlassTextChip(
          label: state.captureMode.isVideo
              ? (state.timelapseInterval > 0
                  ? '${state.timelapseInterval.round()}s'
                  : 'TL')
              : '${state.timerSeconds}s',
          icon: !state.captureMode.isVideo && state.timerSeconds == 0
              ? Icons.timer_outlined
              : null,
          active: state.captureMode.isVideo
              ? state.timelapseInterval > 0
              : state.timerSeconds > 0,
          semanticLabel: AppStrings.of(context).photoTimer,
          onTap: () {
            if (haptics) HapticFeedback.selectionClick();
            if (state.captureMode.isVideo) {
              _notifier.cycleTimelapseInterval();
            } else {
              _notifier.cycleTimerSeconds();
            }
          },
        ),
        const SizedBox(width: 4),
        // Center: Physical Optical Focal-Length Pills (13 · 24 · 35 · 48 · 77mm)
        Expanded(
          child: showLenses
              ? Center(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Container(
                      padding: const EdgeInsets.all(2.5),
                      decoration: BoxDecoration(
                        color: AppTheme.scrimHud,
                        borderRadius: BorderRadius.circular(18),
                        border:
                            Border.all(color: AppTheme.borderSubtle, width: 1.0),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (var i = 0; i < state.backLenses.length; i++)
                            GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () => _onTapBackLens(i, state, haptics),
                              onLongPress: state.zoomRampSpeed > 0.2
                                  ? () => _onTapBackLens(
                                        i,
                                        state,
                                        haptics,
                                        smoothRamp: true,
                                      )
                                  : null,
                              child: AnimatedContainer(
                                duration: AppTheme.effectiveDuration(
                                  context,
                                  AppTheme.animFast,
                                ),
                                padding: EdgeInsets.symmetric(
                                  horizontal:
                                      state.activeBackLensIndex == i ? 7 : 6,
                                  vertical: 6,
                                ),
                                decoration: BoxDecoration(
                                  color: state.activeBackLensIndex == i
                                      ? AppTheme.cinemaAmber
                                      : Colors.transparent,
                                  borderRadius: BorderRadius.circular(14),
                                ),
                                child: Text(
                                  state.activeBackLensIndex == i
                                      ? state.backLenses[i].focalLabel
                                      : '${state.backLenses[i].focalMm}',
                                  style: AppTheme.monoStyle(
                                    color: state.activeBackLensIndex == i
                                        ? Colors.black
                                        : AppTheme.textDim,
                                    fontSize: 9.5,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                )
              : const SizedBox.shrink(),
        ),
        const SizedBox(width: 4),
        // Right: Split LUT + Watermark (Photo & Video) + Zen Mode
        _GlassMiniButton(
          icon: Icons.compare_rounded,
          active: state.splitCompareEnabled,
          semanticLabel: AppStrings.of(context).toggleSplit,
          onTap: () {
            if (haptics) HapticFeedback.selectionClick();
            _notifier.toggleSplitCompare();
          },
        ),
        const SizedBox(width: 2),
        _GlassTextChip(
          label: 'WM',
          active: state.watermarkStyle != 'none' || state.watermarkDateStamp,
          semanticLabel: AppStrings.of(context).frameBorder,
          onTap: () => _openWatermarkSheet(haptics),
          onLongPress: () => _quickDisableWatermark(haptics),
        ),
        const SizedBox(width: 2),
        _GlassMiniButton(
          icon: Icons.visibility_off_outlined,
          active: state.zenModeEnabled,
          semanticLabel: 'Zen HUD',
          onTap: () {
            if (haptics) HapticFeedback.selectionClick();
            _notifier.toggleZenMode();
          },
        ),
      ],
    );
  }

  // ------------------------------------------------------------- bottom deck

  Widget _buildBottomDeck(
    CinemaCameraState state,
    CameraOptionsState options, {
    required bool isLandscape,
  }) {
    final s = AppStrings.of(context);
    final haptics = options.hapticFeedback;
    final showTray = !isLandscape || _trayVisible;

    return Container(
      decoration: BoxDecoration(
        color: isLandscape
            ? Colors.black.withValues(alpha: 0.78)
            : AppTheme.backgroundBlack,
        border: const Border(
          top: BorderSide(color: AppTheme.hairline, width: 0.7),
        ),
      ),
      child: SafeArea(
        top: false,
        minimum: isLandscape
            ? EdgeInsets.zero
            : const EdgeInsets.only(bottom: 14),
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            0,
            isLandscape ? 6 : 8,
            0,
            isLandscape ? 6 : 18,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (showTray) ...[
                ToneSelectorStrip(
                  tones: state.orderedTones,
                  selectedTone: state.selectedTone,
                  favoriteToneIds: state.favoriteToneIds,
                  isProUnlocked: ref.watch(licenseProvider).isPro,
                  onToggleFavorite: (t) => _notifier.toggleFavoriteTone(t.id),
                  onToneSelected: _handleToneSelected,
                  onOpenCustomCreator: _openCustomToneEditor,
                  onDeleteCustomTone: _confirmDeleteTone,
                  compact: isLandscape,
                ),
                AnimatedSize(
                  duration:
                      AppTheme.effectiveDuration(context, AppTheme.animNormal),
                  curve: Curves.easeOutCubic,
                  child: (!isLandscape && !_tuningExpanded)
                      ? const SizedBox.shrink()
                      : Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const SizedBox(height: 5),
                            _buildRecipeRow(state, haptics),
                            const SizedBox(height: 3),
                            _buildMixSlider(state, s),
                          ],
                        ),
                ),
              ],
              const SizedBox(height: 4),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 18),
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Center(child: _buildModeSelector(state, s, haptics)),
                    if (!isLandscape && showTray)
                      Align(
                        alignment: Alignment.centerRight,
                        child: Semantics(
                          button: true,
                          toggled: _tuningExpanded,
                          label: s.tuningDeckLabel,
                          child: _TactilePress(
                            onTap: () {
                              if (haptics) HapticFeedback.selectionClick();
                              setState(() => _tuningExpanded = !_tuningExpanded);
                            },
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 9,
                                vertical: 5,
                              ),
                              decoration: BoxDecoration(
                                color: _tuningExpanded
                                    ? AppTheme.cinemaAmber.withValues(alpha: 0.14)
                                    : AppTheme.cardDark,
                                borderRadius:
                                    BorderRadius.circular(AppTheme.radiusMd),
                                border: Border.all(
                                  color: _tuningExpanded
                                      ? AppTheme.cinemaAmber.withValues(alpha: 0.55)
                                      : AppTheme.borderSubtle,
                                  width: 0.9,
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    '${s.mix} ${(state.intensity * 100).round()}%',
                                    style: AppTheme.monoStyle(
                                      color: _tuningExpanded
                                          ? AppTheme.cinemaAmber
                                          : AppTheme.textDim,
                                      fontSize: 9.0,
                                      fontWeight: FontWeight.w800,
                                    ),
                                  ),
                                  const SizedBox(width: 2),
                                  Icon(
                                    _tuningExpanded
                                        ? Icons.keyboard_arrow_down_rounded
                                        : Icons.keyboard_arrow_up_rounded,
                                    size: 13,
                                    color: _tuningExpanded
                                        ? AppTheme.cinemaAmber
                                        : AppTheme.textDim,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 22),
                child: _buildShutterRow(state, haptics, isLandscape),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildMixSlider(CinemaCameraState state, AppStrings s) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 18),
      child: Row(
        children: [
          Text(
            s.mix,
            style: const TextStyle(
              color: AppTheme.textSecondary,
              fontSize: 9.5,
              fontWeight: FontWeight.w800,
              letterSpacing: 1.0,
            ),
          ),
          Expanded(
            child: SizedBox(
              height: 24,
              child: SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 1.8,
                  activeTrackColor: AppTheme.cinemaAmber,
                  inactiveTrackColor: Colors.white12,
                  thumbColor: AppTheme.cinemaAmber,
                  overlayColor: AppTheme.cinemaAmber.withValues(alpha: 0.16),
                  thumbShape:
                      const RoundSliderThumbShape(enabledThumbRadius: 5.5),
                  overlayShape:
                      const RoundSliderOverlayShape(overlayRadius: 11),
                ),
                child: Slider(
                  value: state.intensity.clamp(0.0, 1.0),
                  onChanged: _notifier.setIntensity,
                ),
              ),
            ),
          ),
          SizedBox(
            width: 34,
            child: Text(
              '${(state.intensity * 100).round()}%',
              textAlign: TextAlign.right,
              style: AppTheme.monoStyle(
                color: AppTheme.textSecondary,
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildModeSelector(
    CinemaCameraState state,
    AppStrings s,
    bool haptics,
  ) {
    Widget modeItem(String label, CinemaCaptureMode mode) {
      final active = state.captureMode == mode;
      final accentColor =
          mode.isVideo ? AppTheme.cinemaRed : AppTheme.cinemaAmber;

      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: state.isRecordingVideo || active
            ? null
            : () {
                if (haptics) HapticFeedback.selectionClick();
                _applyProfile(
                  () => _notifier.setCaptureMode(mode),
                  label,
                );
              },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                label,
                style: TextStyle(
                  color: active ? accentColor : AppTheme.textSecondary,
                  fontSize: 10.5,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 1.1,
                ),
              ),
              const SizedBox(height: 3),
              AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                width: active ? 4 : 0,
                height: 4,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: accentColor,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      mainAxisSize: MainAxisSize.min,
      children: [
        modeItem(s.photo, CinemaCaptureMode.photo),
        modeItem(s.video, CinemaCaptureMode.video24fps),
      ],
    );
  }

  Widget _buildShutterRow(
    CinemaCameraState state,
    bool haptics,
    bool isLandscape,
  ) {
    final thumbPath = state.latestGalleryThumbPath;
    final hasThumb =
        thumbPath != null && thumbPath.isNotEmpty && File(thumbPath).existsSync();

    return Row(
      children: [
        // Left: Gallery Thumbnail OR Pause/Resume button while recording
        SizedBox(
          width: 96,
          child: Align(
            alignment: Alignment.centerLeft,
            child: state.isRecordingVideo
                ? _CircleControl(
                    icon: state.isRecordingPaused
                        ? Icons.play_arrow_rounded
                        : Icons.pause_rounded,
                    active: state.isRecordingPaused,
                    semanticLabel: state.isRecordingPaused
                        ? (AppStrings.of(context).isId ? 'Lanjutkan Rekam' : 'Resume Recording')
                        : (AppStrings.of(context).isId ? 'Jeda Rekam' : 'Pause Recording'),
                    onTap: () {
                      if (haptics) HapticFeedback.mediumImpact();
                      _notifier.togglePauseVideoRecording();
                    },
                  )
                : GestureDetector(
              onTap: state.isRecordingVideo
                  ? null
                  : () async {
                      if (haptics) HapticFeedback.selectionClick();
                      _notifier.pauseCameraSession();
                      await context.push('/gallery');
                      if (mounted) {
                        _armHardwareShutterCooldown();
                        _notifier.resumeCameraSession();
                        unawaited(_notifier.refreshLatestThumb());
                      }
                    },
              child: Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(
                  color: AppTheme.cardDark,
                  borderRadius: BorderRadius.circular(11),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.22),
                    width: 1.0,
                  ),
                ),
                clipBehavior: Clip.antiAlias,
                child: hasThumb
                    ? Image.file(
                        File(thumbPath),
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) => const Icon(
                          Icons.photo_library_outlined,
                          color: Colors.white70,
                          size: 20,
                        ),
                      )
                    : const Icon(
                        Icons.photo_library_outlined,
                        color: Colors.white70,
                        size: 20,
                      ),
              ),
            ),
          ),
        ),

        const Spacer(),

        // Center: Leica Matte Tactile Shutter Ring
        _buildShutterButton(state, haptics),

        const Spacer(),

        // Right: Pro Control Drawer ("M") + Flip Camera
        SizedBox(
          width: 96,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              if (isLandscape) ...[
                _CircleControl(
                  icon: _trayVisible
                      ? Icons.keyboard_arrow_down_rounded
                      : Icons.tune_rounded,
                  active: _trayVisible,
                  onTap: () => setState(() => _trayVisible = !_trayVisible),
                ),
                const SizedBox(width: 8),
              ] else ...[
                GestureDetector(
                  onTap: () => _openDrawer(0, haptics),
                  child: Container(
                    width: 42,
                    height: 42,
                    decoration: BoxDecoration(
                      color: state.isManualCaptureActive
                          ? AppTheme.cinemaAmber.withValues(alpha: 0.16)
                          : AppTheme.cardDark,
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: state.isManualCaptureActive
                            ? AppTheme.cinemaAmber
                            : Colors.white24,
                        width: 1.0,
                      ),
                    ),
                    child: Center(
                      child: Text(
                        'M',
                        style: TextStyle(
                          color: state.isManualCaptureActive
                              ? AppTheme.cinemaAmber
                              : Colors.white,
                          fontSize: 13.5,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
              ],
              _CircleControl(
                icon: Icons.cameraswitch_rounded,
                active: false,
                semanticLabel: AppStrings.of(context).isId
                    ? 'Ganti Kamera Depan/Belakang'
                    : 'Flip Camera',
                onTap: state.isRecordingVideo ? null : _switchCamera,
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildShutterButton(
    CinemaCameraState state,
    bool haptics, {
    double size = 74,
  }) {
    final isVideo = state.captureMode.isVideo;
    // Always allow tapping STOP while recording (never lock user inside a take!).
    final isBusy = state.isRecordingVideo
        ? state.isProcessingVideo
        : (state.isCapturing ||
            _isCapturingPhoto ||
            _isTogglingVideo ||
            state.isProcessingVideo);
    final innerIdle = size - 16;
    final innerRec = size * 0.35;
    final dur = AppTheme.effectiveDuration(context, AppTheme.animNormal);
    final shutterSemantic = isVideo
        ? (state.isRecordingVideo
            ? (AppStrings.of(context).isId ? 'Hentikan Rekam Video' : 'Stop Video Recording')
            : (AppStrings.of(context).isId ? 'Mulai Rekam Video' : 'Start Video Recording'))
        : (AppStrings.of(context).isId ? 'Ambil Foto' : 'Take Photo');

    return Semantics(
      button: true,
      enabled: !isBusy,
      label: shutterSemantic,
      child: _TactilePress(
        enabled: !isBusy,
        onTap: isBusy
            ? null
            : () => isVideo
                ? _handleVideoToggle(haptics)
                : _triggerPhotoWithTimer(haptics),
        child: AnimatedContainer(
          duration: dur,
          curve: Curves.easeOutCubic,
          width: size,
          height: size,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(
              color: isVideo ? AppTheme.cinemaRed : Colors.white,
              width: 3.2,
            ),
          ),
          child: Center(
            child: AnimatedContainer(
              duration: dur,
              curve: Curves.easeOutCubic,
              width: state.isRecordingVideo ? innerRec : innerIdle,
              height: state.isRecordingVideo ? innerRec : innerIdle,
              decoration: BoxDecoration(
                color: isVideo ? AppTheme.cinemaRed : Colors.white,
                borderRadius: BorderRadius.circular(
                  state.isRecordingVideo ? 6 : innerIdle / 2,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  // --------------------------------------------------------------- badges

  Widget _buildZoomIndicator(CinemaCameraState state) {
    return GestureDetector(
      onTap: () {
        HapticFeedback.selectionClick();
        _notifier.resetZoom();
        _flashZoomIndicator();
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.65),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: AppTheme.cinemaAmber.withValues(alpha: 0.6),
          ),
        ),
        child: Text(
          '${state.zoomLevel.toStringAsFixed(1)}×',
          style: AppTheme.monoStyle(
            color: AppTheme.cinemaAmber,
            fontSize: 11.5,
            fontWeight: FontWeight.w800,
          ),
        ),
      ),
    );
  }

  Widget _buildRecordingBadge(CinemaCameraState state) {
    final rem = state.remainingStorageLabel;
    final paused = state.isRecordingPaused;
    final tl = state.isTimelapseArmed;
    final fps = state.frameRate.value;
    return RepaintBoundary(
      child: ValueListenableBuilder<Duration>(
        valueListenable: _notifier.recordingDurationNotifier,
        builder: (_, dur, __) {
          final totalMs = dur.inMilliseconds;
          final hours = (totalMs ~/ 3600000) % 100;
          final minutes = (totalMs ~/ 60000) % 60;
          final seconds = (totalMs ~/ 1000) % 60;
          final frames = ((totalMs % 1000) * fps) ~/ 1000;
          String two(int n) => n.toString().padLeft(2, '0');
          final tc =
              '${two(hours)}:${two(minutes)}:${two(seconds)}:${two(frames)}';
          return Container(
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
            decoration: BoxDecoration(
              color: paused
                  ? AppTheme.cinemaAmber.withValues(alpha: 0.92)
                  : AppTheme.cinemaRed.withValues(alpha: 0.92),
              borderRadius: BorderRadius.circular(16),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  paused ? Icons.pause_rounded : Icons.fiber_manual_record,
                  color: paused ? Colors.black : Colors.white,
                  size: 11,
                ),
                const SizedBox(width: 5),
                Text(
                  paused
                      ? 'PAUSED · $tc'
                      : tl
                          ? 'TL ${state.timelapseInterval.round()}s · $tc'
                          : state.proResEnabled
                              ? 'PRORES · $tc'
                              : tc,
                  style: AppTheme.monoStyle(
                    color: paused ? Colors.black : Colors.white,
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                if (rem.isNotEmpty) ...[
                  const SizedBox(width: 7),
                  Text(
                    '~$rem',
                    style: AppTheme.monoStyle(
                      color: (paused ? Colors.black : Colors.white)
                          .withValues(alpha: 0.78),
                      fontSize: 9.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _buildVerticalEvIndicator(CinemaCameraState state) {
    final span = (state.maxExposure - state.minExposure).clamp(0.1, 10.0);
    final norm = ((state.exposureOffset - state.minExposure) / span)
        .clamp(0.0, 1.0);
    final evSign = state.exposureOffset >= 0 ? '+' : '';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: AppTheme.cinemaAmber.withValues(alpha: 0.5)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(
            Icons.wb_sunny_rounded,
            color: AppTheme.cinemaAmber,
            size: 13,
          ),
          const SizedBox(height: 6),
          SizedBox(
            width: 4,
            height: 92,
            child: Stack(
              alignment: Alignment.bottomCenter,
              children: [
                Container(
                  width: 3,
                  height: 92,
                  decoration: BoxDecoration(
                    color: Colors.white24,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                Container(
                  width: 3,
                  height: 92 * norm,
                  decoration: BoxDecoration(
                    color: AppTheme.cinemaAmber,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '$evSign${state.exposureOffset.toStringAsFixed(1)}',
            style: AppTheme.monoStyle(
              color: AppTheme.cinemaAmber,
              fontSize: 9.5,
              fontWeight: FontWeight.w800,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRecipeRow(
    CinemaCameraState state,
    bool haptics, {
    bool compact = false,
  }) {
    final isStd = state.activeRecipeSlot == null;
    return SizedBox(
      height: compact ? 22 : 24,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        itemCount: state.recipes.length + 1,
        separatorBuilder: (_, __) => const SizedBox(width: 6),
        itemBuilder: (context, idx) {
          if (idx == 0) {
            return GestureDetector(
              onTap: state.isRecordingVideo
                  ? null
                  : () async {
                      if (haptics) HapticFeedback.selectionClick();
                      await _notifier.resetRecipeToStandard();
                      _toast('Standar (Recipe OFF)');
                    },
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                decoration: BoxDecoration(
                  color: isStd
                      ? AppTheme.cinemaAmber.withValues(alpha: 0.2)
                      : Colors.white.withValues(alpha: 0.06),
                  borderRadius: BorderRadius.circular(7),
                  border: Border.all(
                    color: isStd ? AppTheme.cinemaAmber : Colors.white12,
                    width: 0.8,
                  ),
                ),
                alignment: Alignment.center,
                child: Text(
                  'STD',
                  style: AppTheme.monoStyle(
                    color: isStd ? AppTheme.cinemaAmber : AppTheme.textSecondary,
                    fontSize: 9,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              ),
            );
          }

          final r = state.recipes[idx - 1];
          final active = state.activeRecipeSlot == r.slot;
          return GestureDetector(
            onTap: state.isRecordingVideo
                ? null
                : () async {
                    if (haptics) HapticFeedback.selectionClick();
                    final enabled = await _notifier.applyRecipe(r.slot);
                    _toast(
                      enabled
                          ? '${r.slotCode} · ${r.name}'
                          : 'Standar (${r.slotCode} OFF)',
                    );
                  },
            onLongPress: state.isRecordingVideo
                ? null
                : () async {
                    if (haptics) HapticFeedback.heavyImpact();
                    final saved = await _notifier.saveCurrentToRecipe(r.slot);
                    if (saved != null) {
                      _toast('Disimpan ke ${saved.slotCode} · ${saved.name}');
                    }
                  },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              decoration: BoxDecoration(
                color: active
                    ? AppTheme.cinemaAmber.withValues(alpha: 0.2)
                    : Colors.white.withValues(alpha: 0.06),
                borderRadius: BorderRadius.circular(7),
                border: Border.all(
                  color: active ? AppTheme.cinemaAmber : Colors.white12,
                  width: 0.8,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    r.slotCode,
                    style: AppTheme.monoStyle(
                      color: AppTheme.cinemaAmber,
                      fontSize: 9,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    r.name,
                    style: TextStyle(
                      color: active ? Colors.white : AppTheme.textSecondary,
                      fontSize: 9,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.4,
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  void _quickDisableWatermark(bool haptics) {
    final current = ref.read(cinemaCameraProvider).valueOrNull;
    if (current == null ||
        (current.watermarkStyle == 'none' && !current.watermarkDateStamp)) {
      _openWatermarkSheet(haptics);
      return;
    }
    if (haptics) HapticFeedback.mediumImpact();
    _notifier.setCameraWatermark(style: 'none', dateStamp: false);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            AppStrings.of(context).watermarkDisabled,
            style: const TextStyle(fontSize: 12),
          ),
          backgroundColor: AppTheme.cardDark,
          behavior: SnackBarBehavior.floating,
          duration: const Duration(milliseconds: 1400),
        ),
      );
  }

  void _openWatermarkSheet(bool haptics) {
    if (haptics) HapticFeedback.selectionClick();
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppTheme.surfaceDark,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (_) => const _CameraWatermarkSheet(),
    );
  }

  Widget _buildProcessingOverlay(CinemaCameraState state) {
    final progress = state.videoProcessingProgress;
    final label = state.videoProcessingLabel ?? 'Processing...';

    return Positioned.fill(
      child: ColoredBox(
        color: Colors.black.withValues(alpha: 0.65),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 44,
                height: 44,
                child: CircularProgressIndicator(
                  color: AppTheme.cinemaAmber,
                  value: progress,
                  strokeWidth: 2.8,
                ),
              ),
              const SizedBox(height: 12),
              Text(
                progress == null
                    ? label
                    : '$label ${(progress * 100).round()}%',
                style: AppTheme.monoStyle(
                  color: Colors.white,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // --------------------------------------------------------------- actions

  void _openDrawer(int tab, bool haptics) {
    if (haptics) HapticFeedback.selectionClick();
    showCinemaControlDrawer(context, initialTab: tab);
  }

  void _flashZoomIndicator() {
    _zoomIndicatorTimer?.cancel();
    if (!_zoomIndicatorVisible) {
      setState(() => _zoomIndicatorVisible = true);
    }
    _zoomIndicatorTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _zoomIndicatorVisible = false);
    });
  }

  void _flashEvSlider() {
    _evSliderTimer?.cancel();
    if (!_evSliderVisible) {
      setState(() => _evSliderVisible = true);
    }
    _evSliderTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _evSliderVisible = false);
    });
  }

  Future<void> _handleFocusTap(
    Offset localPosition,
    ViewfinderGeometry geometry,
    bool haptics,
  ) async {
    final point = geometry.normalized(localPosition);
    if (point == null) return;
    if (haptics) HapticFeedback.selectionClick();
    await _notifier.setFocusPoint(point, localPosition);
  }

  Future<void> _handleAeAfLongPress(
    Offset localPosition,
    ViewfinderGeometry geometry,
    bool haptics,
  ) async {
    final point = geometry.normalized(localPosition);
    if (point == null) return;
    if (haptics) HapticFeedback.heavyImpact();
    await _notifier.lockAeAf(point, localPosition);
  }

  Future<void> _applyProfile(
    Future<void> Function() action,
    String label,
  ) async {
    _cancelCountdown();
    if (_isSwitchingQuality) return;
    setState(() => _isSwitchingQuality = true);
    try {
      await action();
    } catch (error) {
      _toast('$label: ${_describe(error)}', isError: true);
    } finally {
      if (mounted) setState(() => _isSwitchingQuality = false);
    }
  }

  void _triggerPhotoWithTimer(bool haptics) {
    if (_countdownRemaining > 0) {
      _cancelCountdown();
      return;
    }
    final timerSeconds =
        ref.read(cinemaCameraProvider).valueOrNull?.timerSeconds ?? 0;
    if (timerSeconds <= 0) {
      unawaited(_handlePhotoCapture(haptics));
      return;
    }
    if (haptics) HapticFeedback.selectionClick();
    setState(() => _countdownRemaining = timerSeconds);
    _countdownTimer?.cancel();
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      final currentState = ref.read(cinemaCameraProvider).valueOrNull;
      if (ModalRoute.of(context)?.isCurrent != true ||
          currentState == null ||
          !currentState.captureMode.isPhoto) {
        _cancelCountdown();
        return;
      }
      if (_countdownRemaining <= 1) {
        timer.cancel();
        _countdownTimer = null;
        setState(() => _countdownRemaining = 0);
        unawaited(_handlePhotoCapture(haptics));
      } else {
        if (haptics) HapticFeedback.selectionClick();
        setState(() => _countdownRemaining -= 1);
      }
    });
  }

  Future<void> _handlePhotoCapture(bool haptics) async {
    if (_isCapturingPhoto) return;
    if (haptics) HapticFeedback.mediumImpact();
    setState(() => _isCapturingPhoto = true);
    try {
      final result = await _notifier.captureAndSavePhoto();
      if (!mounted || result == null) return;
      if (result.warning != null) _toast(result.warning!);

      final state = ref.read(cinemaCameraProvider).valueOrNull;
      if (state == null) return;

      if (state.autoPreviewAfterCapture) {
        _notifier.pauseCameraSession();
        await context.push<bool>(
          '/preview',
          extra: CapturedPreviewArgs.photo(
            imageBytes: result.bytes,
            imageFilePath: result.filePath,
            tone: state.selectedTone,
            intensity: state.intensity,
            isAnamorphic: state.isAnamorphicRatio,
            isPostCapture: true,
          ),
        );
        if (mounted) {
          _armHardwareShutterCooldown();
          _notifier.resumeCameraSession();
          _showPendingDeleteUndoIfNeeded();
        }
      } else {
        _armHardwareShutterCooldown();
        _showQuickCaptureBanner(
          isVideo: false,
          filePath: result.filePath,
          previewArgs: CapturedPreviewArgs.photo(
            imageBytes: result.bytes,
            imageFilePath: result.filePath,
            tone: state.selectedTone,
            intensity: state.intensity,
            isAnamorphic: state.isAnamorphicRatio,
            isPostCapture: true,
          ),
        );
      }
    } catch (error) {
      _toast(_describe(error), isError: true);
    } finally {
      if (mounted) setState(() => _isCapturingPhoto = false);
    }
  }

  void _showPendingDeleteUndoIfNeeded() {
    final deletedPath = _notifier.consumeLastPendingDeletePath();
    if (deletedPath == null || !mounted) return;
    final s = AppStrings.of(context);
    final messenger = ScaffoldMessenger.of(context);
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Row(
            children: [
              Expanded(
                child: Text(
                  s.isId ? 'Media dihapus dari Galeri.' : 'Removed from Gallery.',
                  style: const TextStyle(fontSize: 12),
                ),
              ),
              TextButton(
                style: TextButton.styleFrom(
                  foregroundColor: AppTheme.cinemaAmber,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: () {
                  messenger.hideCurrentSnackBar();
                  _notifier.cancelDeferredDelete(deletedPath);
                  if (mounted) {
                    _toast(s.isId ? 'Media dipulihkan.' : 'Media restored.');
                  }
                },
                child: Text(
                  s.isId ? 'URUNGKAN' : 'UNDO',
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ],
          ),
          backgroundColor: AppTheme.cardDark,
          behavior: SnackBarBehavior.floating,
          margin: const EdgeInsets.fromLTRB(16, 0, 16, 108),
          duration: const Duration(milliseconds: 3200),
        ),
      );
  }

  void _showQuickCaptureBanner({
    required bool isVideo,
    required String? filePath,
    required CapturedPreviewArgs previewArgs,
  }) {
    if (!mounted) return;
    final s = AppStrings.of(context);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Row(
            children: [
              Icon(
                isVideo ? Icons.videocam_rounded : Icons.photo_camera_rounded,
                color: AppTheme.cinemaAmber,
                size: 16,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  isVideo
                      ? (s.isId ? 'Video tersimpan.' : 'Video saved.')
                      : (s.isId ? 'Foto tersimpan.' : 'Photo saved.'),
                  style: const TextStyle(fontSize: 12),
                ),
              ),
              if (filePath != null)
                TextButton(
                  style: TextButton.styleFrom(
                    foregroundColor: Colors.redAccent,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () {
                    ScaffoldMessenger.of(context).hideCurrentSnackBar();
                    _notifier.scheduleDeferredDelete(path: filePath);
                    _showPendingDeleteUndoIfNeeded();
                  },
                  child: Text(
                    s.delete.toUpperCase(),
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
              TextButton(
                style: TextButton.styleFrom(
                  foregroundColor: AppTheme.cinemaAmber,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: () async {
                  ScaffoldMessenger.of(context).hideCurrentSnackBar();
                  _notifier.pauseCameraSession();
                  await context.push<bool>('/preview', extra: previewArgs);
                  if (mounted) {
                    _notifier.resumeCameraSession();
                    _showPendingDeleteUndoIfNeeded();
                  }
                },
                child: Text(
                  s.isId ? 'LIHAT' : 'VIEW',
                  style: const TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ],
          ),
          backgroundColor: AppTheme.cardDark,
          behavior: SnackBarBehavior.floating,
          margin: const EdgeInsets.fromLTRB(16, 0, 16, 108),
          duration: const Duration(milliseconds: 2800),
        ),
      );
  }

  Future<void> _handleVideoToggle(bool haptics) async {
    final state = ref.read(cinemaCameraProvider).valueOrNull;
    if (state == null) return;
    final wasRecording = state.isRecordingVideo;
    // Allow STOP even if a previous start flag lingered; only debounce starts.
    if (_isTogglingVideo && !wasRecording) return;
    if (haptics) HapticFeedback.mediumImpact();

    setState(() => _isTogglingVideo = true);
    String? completedPath;
    try {
      if (wasRecording) {
        final result = await _notifier.stopVideo24fpsRecording();
        await _unlockOrientation();
        if (!mounted) return;
        if (result == null) {
          _toast(
            AppStrings.of(context).isId
                ? 'Rekaman tidak tersimpan.'
                : 'Recording not saved.',
            isError: true,
          );
          return;
        }
        if (result.warning != null) _toast(result.warning!);
        completedPath = result.path;
      } else {
        await _lockOrientationForRecording();
        if (!mounted) return;
        await _notifier.startVideo24fpsRecording();
      }
    } catch (error) {
      await _unlockOrientation();
      _toast(_describe(error), isError: true);
    } finally {
      if (mounted) setState(() => _isTogglingVideo = false);
    }

    if (completedPath != null && mounted) {
      final latestState = ref.read(cinemaCameraProvider).valueOrNull ?? state;
      final args = CapturedPreviewArgs.video(
        videoFilePath: completedPath,
        tone: latestState.selectedTone,
        intensity: latestState.intensity,
        isAnamorphic: latestState.isAnamorphicRatio,
        isPostCapture: true,
      );
      if (latestState.autoPreviewAfterCapture) {
        _notifier.pauseCameraSession();
        await context.push<bool>('/preview', extra: args);
        if (mounted) {
          _armHardwareShutterCooldown(1800);
          _notifier.resumeCameraSession();
          _showPendingDeleteUndoIfNeeded();
        }
      } else {
        _armHardwareShutterCooldown(1800);
        _showQuickCaptureBanner(
          isVideo: true,
          filePath: completedPath,
          previewArgs: args,
        );
      }
    }
  }

  Future<void> _lockOrientationForRecording() async {
    final lockLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;
    _orientationLocked = true;
    await SystemChrome.setPreferredOrientations(
      lockLandscape ? AppConstants.landscapeOnly : AppConstants.portraitOnly,
    );
  }

  Future<void> _unlockOrientation() async {
    if (!_orientationLocked) return;
    _orientationLocked = false;
    await SystemChrome.setPreferredOrientations(
      AppConstants.supportedOrientations,
    );
  }

  Future<void> _switchCamera() async {
    _cancelCountdown();
    try {
      await _notifier.switchCamera();
    } catch (error) {
      _toast(_describe(error), isError: true);
    }
  }

  Future<void> _handleToneSelected(CinemaTone tone) async {
    final isPro = ref.read(licenseProvider).isPro;
    if (!isPro &&
        !LicenseVerifier.isToneFree(
          tone.id,
          isCustom: tone.isCustom,
          isLut: tone.isLutTone,
        )) {
      final unlocked = await showLicenseActivationSheet(
        context,
        featureName: tone.name,
      );
      if (unlocked == true && mounted) {
        _notifier.selectTone(tone);
      }
      return;
    }
    _notifier.selectTone(tone);
  }

  Future<void> _openCustomToneEditor() async {
    if (!ref.read(licenseProvider).isPro) {
      final unlocked = await showLicenseActivationSheet(
        context,
        featureName: 'Custom Tone Studio',
      );
      if (unlocked != true || !mounted) return;
    }
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) => const CustomToneEditorSheet(),
    );
  }

  Future<void> _confirmDeleteTone(CinemaTone tone) async {
    final s = AppStrings.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppTheme.surfaceDark,
        title: Text(
          '${s.delete} "${tone.name}"?',
          style: const TextStyle(color: AppTheme.textPrimary, fontSize: 15),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(s.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(
              s.delete,
              style: const TextStyle(color: AppTheme.cinemaRed),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await _notifier.deleteCustomTone(tone.id);
    } catch (error) {
      _toast(_describe(error), isError: true);
    }
  }

  void _toast(String message, {bool isError = false}) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.clearSnackBars();
    messenger.showSnackBar(
      SnackBar(
        content: Text(message, style: const TextStyle(fontSize: 12.5)),
        backgroundColor:
            isError ? const Color(0xFFB3261E) : AppTheme.cardDark,
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 108),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  String _describe(Object error) {
    final text = error.toString();
    return text.startsWith('Exception: ') ? text.substring(11) : text;
  }

  IconData _flashIcon(FlashMode mode) => switch (mode) {
        FlashMode.off => Icons.flash_off_rounded,
        FlashMode.auto => Icons.flash_auto_rounded,
        FlashMode.always => Icons.flash_on_rounded,
        FlashMode.torch => Icons.highlight_rounded,
      };
}

// ----------------------------------------------------------------- subwidgets

class _MicroTag extends StatelessWidget {
  final String label;
  final bool amber;

  const _MicroTag({required this.label, required this.amber});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.62),
        borderRadius: BorderRadius.circular(5),
        border: Border.all(
          color: amber
              ? AppTheme.cinemaAmber.withValues(alpha: 0.7)
              : Colors.white24,
          width: 0.8,
        ),
      ),
      child: Text(
        label,
        style: AppTheme.monoStyle(
          color: amber ? AppTheme.cinemaAmber : Colors.white70,
          fontSize: 8.5,
          fontWeight: FontWeight.w800,
        ),
      ),
    );
  }
}

class _TelemetryCell extends StatelessWidget {
  final String label;
  final String value;
  final bool accent;
  final VoidCallback onTap;

  const _TelemetryCell({
    required this.label,
    required this.value,
    required this.accent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: AppTheme.textSecondary,
                fontSize: 8.5,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.8,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTheme.monoStyle(
                color: accent ? AppTheme.cinemaAmber : AppTheme.textPrimary,
                fontSize: 11.5,
                fontWeight: FontWeight.w800,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TelemetryDivider extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Container(width: 0.7, height: 22, color: AppTheme.hairline);
  }
}

class _GlassMiniButton extends StatelessWidget {
  final IconData icon;
  final bool active;
  final VoidCallback onTap;
  final String? semanticLabel;

  const _GlassMiniButton({
    required this.icon,
    required this.active,
    required this.onTap,
    this.semanticLabel,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      toggled: active,
      label: semanticLabel,
      child: _TactilePress(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 36, minHeight: 44),
          child: Center(
            child: AnimatedContainer(
              duration: AppTheme.effectiveDuration(context, AppTheme.animFast),
              curve: Curves.easeOutCubic,
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                color: AppTheme.scrimHud,
                shape: BoxShape.circle,
                border: Border.all(
                  color: active ? AppTheme.cinemaAmber : AppTheme.borderSubtle,
                  width: 1.0,
                ),
              ),
              child: Icon(
                icon,
                size: 16,
                color: active ? AppTheme.cinemaAmber : AppTheme.textDim,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _GlassTextChip extends StatelessWidget {
  final String label;
  final IconData? icon;
  final bool active;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final String? semanticLabel;

  const _GlassTextChip({
    required this.label,
    this.icon,
    required this.active,
    required this.onTap,
    this.onLongPress,
    this.semanticLabel,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      toggled: active,
      label: semanticLabel ?? label,
      child: _TactilePress(
        onTap: onTap,
        onLongPress: onLongPress,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 36, minHeight: 44),
          child: Center(
            child: AnimatedContainer(
              duration: AppTheme.effectiveDuration(context, AppTheme.animFast),
              curve: Curves.easeOutCubic,
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
              decoration: BoxDecoration(
                color: active ? AppTheme.cinemaAmber : AppTheme.scrimHud,
                borderRadius: BorderRadius.circular(AppTheme.radiusMd),
                border: Border.all(
                  color: active ? AppTheme.cinemaAmber : AppTheme.borderSubtle,
                  width: 1.0,
                ),
              ),
              child: icon != null
                  ? Icon(
                      icon,
                      size: 14,
                      color: active ? Colors.black : AppTheme.textDim,
                    )
                  : Text(
                      label,
                      style: AppTheme.monoStyle(
                        color: active ? Colors.black : AppTheme.textDim,
                        fontSize: 9.5,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CircleControl extends StatelessWidget {
  final IconData icon;
  final bool active;
  final VoidCallback? onTap;
  final String? semanticLabel;

  const _CircleControl({
    required this.icon,
    required this.active,
    required this.onTap,
    this.semanticLabel,
  });

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    return Semantics(
      button: true,
      enabled: enabled,
      toggled: active,
      label: semanticLabel,
      child: _TactilePress(
        enabled: enabled,
        onTap: onTap == null
            ? null
            : () {
                HapticFeedback.selectionClick();
                onTap!();
              },
        child: SizedBox(
          width: AppTheme.minTouchTarget,
          height: AppTheme.minTouchTarget,
          child: Center(
            child: AnimatedOpacity(
              duration: AppTheme.effectiveDuration(context, AppTheme.animFast),
              opacity: enabled ? 1.0 : 0.35,
              child: Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: AppTheme.cardDark,
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: active ? AppTheme.cinemaAmber : AppTheme.borderSubtle,
                    width: 1.0,
                  ),
                ),
                child: Icon(
                  icon,
                  size: 19,
                  color: active ? AppTheme.cinemaAmber : AppTheme.textPrimary,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Draws the matte viewfinder crop mask for vintage & cinema aspect ratios
/// (`1:1`, `4:5`, `6:7`, `3:2`, `16:9`, `2.39:1`, `65:24` XPan) with delicate
/// Leica corner ticks.
class _FrameAspectMask extends StatelessWidget {
  final double aspectRatio;
  final bool isLandscape;

  const _FrameAspectMask({
    required this.aspectRatio,
    required this.isLandscape,
  });

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth;
        final h = constraints.maxHeight;
        if (w <= 0 || h <= 0) return const SizedBox.shrink();

        // Match Swift `applyFrameAspect` directly (no inversion of 4:5 or 6:7 in landscape).
        final double targetRatio = aspectRatio;

        return TweenAnimationBuilder<double>(
          tween: Tween<double>(end: targetRatio),
          duration: const Duration(milliseconds: 260),
          curve: Curves.easeOutCubic,
          builder: (_, effectiveRatio, __) {
            double frameW = w;
            double frameH = w / effectiveRatio;
            if (frameH > h) {
              frameH = h;
              frameW = h * effectiveRatio;
            }

            final barH = ((h - frameH) / 2).clamp(0.0, h);
            final barW = ((w - frameW) / 2).clamp(0.0, w);
            final maskColor = Colors.black.withValues(alpha: 0.72);

            return Stack(
              children: [
                if (barH > 0.5) ...[
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    height: barH,
                    child: ColoredBox(color: maskColor),
                  ),
                  Positioned(
                    bottom: 0,
                    left: 0,
                    right: 0,
                    height: barH,
                    child: ColoredBox(color: maskColor),
                  ),
                ],
                if (barW > 0.5) ...[
                  Positioned(
                    top: barH,
                    bottom: barH,
                    left: 0,
                    width: barW,
                    child: ColoredBox(color: maskColor),
                  ),
                  Positioned(
                    top: barH,
                    bottom: barH,
                    right: 0,
                    width: barW,
                    child: ColoredBox(color: maskColor),
                  ),
                ],
                Center(
                  child: Container(
                    width: frameW,
                    height: frameH,
                    decoration: BoxDecoration(
                      border: Border.all(
                        color: AppTheme.cinemaAmber.withValues(alpha: 0.45),
                        width: 0.9,
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }
}

class _CinemaLoadingView extends StatelessWidget {
  const _CinemaLoadingView();

  @override
  Widget build(BuildContext context) {
    return const ColoredBox(
      color: AppTheme.backgroundBlack,
      child: Center(
        child: CircularProgressIndicator(
          color: AppTheme.cinemaAmber,
          strokeWidth: 2.5,
        ),
      ),
    );
  }
}

class _CinemaErrorView extends StatelessWidget {
  final String message;
  final VoidCallback onRetry;

  const _CinemaErrorView({required this.message, required this.onRetry});

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context);
    return ColoredBox(
      color: AppTheme.backgroundBlack,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.videocam_off_rounded,
                color: Colors.white54,
                size: 42,
              ),
              const SizedBox(height: 12),
              Text(
                message,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70, fontSize: 13),
              ),
              const SizedBox(height: 16),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppTheme.cinemaAmber,
                  foregroundColor: Colors.black,
                ),
                onPressed: onRetry,
                child: Text(s.retry),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FilmPreviewOverlay extends StatelessWidget {
  final FilmLook look;

  const _FilmPreviewOverlay({required this.look});

  @override
  Widget build(BuildContext context) {
    final grain = look.grain.clamp(0.0, 1.0);
    final vignette = look.vignette.clamp(0.0, 1.0);

    return Stack(
      fit: StackFit.expand,
      children: [
        if (grain > 0.01)
          RepaintBoundary(
            child: CustomPaint(
              painter: _GrainPainter(strength: grain, size: look.grainSize),
            ),
          ),
        if (vignette > 0.01)
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: RadialGradient(
                radius: 0.95,
                stops: const [0.55, 1.0],
                colors: [
                  Colors.transparent,
                  Colors.black.withValues(alpha: vignette * 0.55),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

class _GrainPainter extends CustomPainter {
  final double strength;
  final double size;

  const _GrainPainter({required this.strength, required this.size});

  @override
  void paint(Canvas canvas, Size canvasSize) {
    if (canvasSize.isEmpty) return;
    final dot = 1.0 + size.clamp(0.0, 1.0) * 1.2;
    final count = ((canvasSize.width * canvasSize.height) / 260)
        .clamp(400.0, 2600.0)
        .round();
    final random = math.Random(20240517);
    final paint = Paint()..style = PaintingStyle.fill;

    for (var i = 0; i < count; i++) {
      final x = random.nextDouble() * canvasSize.width;
      final y = random.nextDouble() * canvasSize.height;
      final light = random.nextBool();
      final alpha = light ? 0.02 + strength * 0.09 : 0.02 + strength * 0.06;
      paint.color = (light ? Colors.white : Colors.black)
          .withValues(alpha: alpha.clamp(0.0, 0.3));
      canvas.drawRect(Rect.fromLTWH(x, y, dot, dot), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _GrainPainter oldDelegate) =>
      oldDelegate.strength != strength || oldDelegate.size != size;
}

/// Tactile iOS-style press-scale wrapper (`0.93` on press, snappy spring-back
/// on release) for silky 120Hz micro-interactions on camera buttons.
class _TactilePress extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final bool enabled;

  const _TactilePress({
    required this.child,
    this.onTap,
    this.onLongPress,
    this.enabled = true,
  });

  @override
  State<_TactilePress> createState() => _TactilePressState();
}

class _TactilePressState extends State<_TactilePress> {
  bool _pressed = false;

  void _setPressed(bool v) {
    if (!widget.enabled || _pressed == v) return;
    setState(() => _pressed = v);
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: widget.enabled ? widget.onTap : null,
      onLongPress: widget.enabled ? widget.onLongPress : null,
      onTapDown: (_) => _setPressed(true),
      onTapUp: (_) => _setPressed(false),
      onTapCancel: () => _setPressed(false),
      child: AnimatedScale(
        scale: _pressed ? 0.92 : 1.0,
        duration: AppTheme.effectiveDuration(
          context,
          Duration(milliseconds: _pressed ? 70 : 180),
        ),
        curve: _pressed ? Curves.easeOut : Curves.easeOutBack,
        child: widget.child,
      ),
    );
  }
}

/// Camera Watermark Frame Studio sheet with live Photographer Signature input
/// + `SAVE` button directly accessible from the viewfinder `WM` pill.
class _CameraWatermarkSheet extends ConsumerStatefulWidget {
  const _CameraWatermarkSheet();

  @override
  ConsumerState<_CameraWatermarkSheet> createState() =>
      _CameraWatermarkSheetState();
}

class _CameraWatermarkSheetState extends ConsumerState<_CameraWatermarkSheet> {
  late final TextEditingController _sigCtrl;

  @override
  void initState() {
    super.initState();
    final initial =
        ref.read(cinemaCameraProvider).valueOrNull?.photographerSignature ?? '';
    _sigCtrl = TextEditingController(text: initial);
  }

  @override
  void dispose() {
    _sigCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final st = ref.watch(cinemaCameraProvider).valueOrNull;
    if (st == null) return const SizedBox.shrink();
    final notifier = ref.read(cinemaCameraProvider.notifier);
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;

    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(bottom: bottomInset),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(0, 14, 0, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.white24,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              WatermarkFramePicker(
                selectedStyle: st.watermarkStyle,
                selectedTheme: st.watermarkTheme,
                onStyleChanged: (style) =>
                    notifier.setCameraWatermark(style: style),
                onThemeChanged: (theme) =>
                    notifier.setCameraWatermark(theme: theme),
              ),
              if (st.watermarkStyle != 'none') ...[
                const SizedBox(height: 10),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _sigCtrl,
                          textInputAction: TextInputAction.done,
                          onSubmitted: (value) async {
                            await notifier.setPhotographerSignature(value);
                            if (context.mounted) {
                              FocusScope.of(context).unfocus();
                            }
                          },
                          style: const TextStyle(
                            color: AppTheme.textPrimary,
                            fontSize: 12,
                          ),
                          decoration: InputDecoration(
                            isDense: true,
                            hintText: AppStrings.of(context).isId
                                ? 'Signature (mis. WISNU SASTRA)'
                                : 'Signature (e.g. WISNU SASTRA)',
                            hintStyle: const TextStyle(
                              color: AppTheme.textSecondary,
                              fontSize: 11.5,
                            ),
                            filled: true,
                            fillColor: Colors.white.withValues(alpha: 0.06),
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 9,
                            ),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(9),
                              borderSide:
                                  const BorderSide(color: AppTheme.hairline),
                            ),
                            enabledBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(9),
                              borderSide:
                                  const BorderSide(color: AppTheme.hairline),
                            ),
                            focusedBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(9),
                              borderSide:
                                  const BorderSide(color: AppTheme.cinemaAmber),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: AppTheme.cinemaAmber,
                          side: BorderSide(
                            color: AppTheme.cinemaAmber.withValues(alpha: 0.55),
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 9,
                          ),
                          minimumSize: Size.zero,
                        ),
                        onPressed: () async {
                          HapticFeedback.mediumImpact();
                          await notifier.setPhotographerSignature(_sigCtrl.text);
                          if (!context.mounted) return;
                          FocusScope.of(context).unfocus();
                          ScaffoldMessenger.of(context)
                            ..hideCurrentSnackBar()
                            ..showSnackBar(
                              SnackBar(
                                content: Text(
                                  AppStrings.of(context).signatureSaved,
                                  style: const TextStyle(fontSize: 12),
                                ),
                                backgroundColor: AppTheme.cardDark,
                                behavior: SnackBarBehavior.floating,
                                duration: const Duration(milliseconds: 1600),
                              ),
                            );
                        },
                        child: Text(
                          AppStrings.of(context).save,
                          style: const TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 6),
              SwitchListTile(
                dense: true,
                value: st.watermarkDateStamp,
                activeThumbColor: AppTheme.cinemaAmber,
                title: Text(
                  AppStrings.of(context).dateStamp,
                  style: const TextStyle(
                    color: AppTheme.textPrimary,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                subtitle: Text(
                  AppStrings.of(context).dateStampSub,
                  style: const TextStyle(
                    color: AppTheme.textSecondary,
                    fontSize: 10.5,
                  ),
                ),
                onChanged: (v) => notifier.setCameraWatermark(dateStamp: v),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
