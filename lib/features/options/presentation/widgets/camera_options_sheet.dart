// lib/features/options/presentation/widgets/camera_options_sheet.dart

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/l10n/app_strings.dart';
import '../../../../core/licensing/license_activation_sheet.dart';
import '../../../../core/licensing/license_service.dart';
import '../../../../core/theme/app_theme.dart';
import '../../../about/presentation/screens/about_screen.dart';
import '../../../cinema_camera/domain/entities/film_look.dart';
import '../../../cinema_camera/domain/entities/frame_format.dart';
import '../../../cinema_camera/presentation/providers/cinema_camera_provider.dart';
import '../../../cinema_camera/presentation/providers/cinema_camera_state.dart';
import '../../../cinema_camera/presentation/widgets/dop_overlays.dart';
import '../../../cinema_camera/presentation/widgets/preset_library_io_sheet.dart';
import '../../../photo_editor/presentation/widgets/watermark_frame_picker.dart';
import '../../domain/entities/camera_options_state.dart';
import '../providers/camera_options_provider.dart';

/// Opens the 4-Tab Tactile Control Drawer directly to a specific tab:
/// `0 = EXPOSURE`, `1 = LOOK`, `2 = OPTICS`, `3 = CAMERA`.
Future<void> showCinemaControlDrawer(
  BuildContext context, {
  int initialTab = 0,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: AppTheme.surfaceDark,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
    ),
    builder: (_) => CameraOptionsSheet(initialTab: initialTab),
  );
}

class CameraOptionsButton extends ConsumerWidget {
  const CameraOptionsButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final hapticEnabled = ref.watch(
      cameraOptionsProvider.select((s) => s.hapticFeedback),
    );

    return GestureDetector(
      onTap: () {
        if (hapticEnabled) HapticFeedback.lightImpact();
        showCinemaControlDrawer(context);
      },
      child: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: AppTheme.cardDark.withValues(alpha: 0.9),
          shape: BoxShape.circle,
          border: Border.all(
            color: AppTheme.cinemaAmber.withValues(alpha: 0.6),
            width: 1.1,
          ),
        ),
        child: const Center(
          child: Text(
            'M',
            style: TextStyle(
              color: AppTheme.cinemaAmber,
              fontSize: 14,
              fontWeight: FontWeight.w800,
              letterSpacing: 0.4,
            ),
          ),
        ),
      ),
    );
  }
}

/// Modular 4-Tab Pro Control Drawer (`EXPOSURE | LOOK | OPTICS | CAMERA`).
/// Zero verbose paragraphs; tactile rulers + 2×2 switch cards + vintage frame grid.
class CameraOptionsSheet extends ConsumerStatefulWidget {
  final int initialTab;

  const CameraOptionsSheet({super.key, this.initialTab = 0});

  @override
  ConsumerState<CameraOptionsSheet> createState() => _CameraOptionsSheetState();
}

class _CameraOptionsSheetState extends ConsumerState<CameraOptionsSheet> {
  late int _activeTab = widget.initialTab.clamp(0, 3);
  List<Map<String, dynamic>> _audioInputs = const [];

  @override
  void initState() {
    super.initState();
    _loadAudioInputs();
  }

  Future<void> _loadAudioInputs() async {
    final inputs =
        await ref.read(cinemaCameraRepositoryProvider).listAudioInputs();
    if (mounted) {
      setState(() => _audioInputs = inputs);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context);
    final options = ref.watch(cameraOptionsProvider);
    final optionsNotifier = ref.read(cameraOptionsProvider.notifier);
    final cameraState = ref.watch(cinemaCameraProvider).valueOrNull;
    final cameraNotifier = ref.read(cinemaCameraProvider.notifier);
    final license = ref.watch(licenseProvider);
    final haptics = options.hapticFeedback;

    final tabs = [s.tabExposure, s.tabLook, s.tabOptics, s.tabCamera];

    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.78,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 10),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: Row(
                children: [
                  const SizedBox(width: 78),
                  Expanded(
                    child: Center(
                      child: Container(
                        width: 36,
                        height: 4,
                        decoration: BoxDecoration(
                          color: Colors.white24,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                  ),
                  GestureDetector(
                    onTap: () {
                      if (haptics) HapticFeedback.selectionClick();
                      showLicenseActivationSheet(context);
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: license.isPro
                            ? AppTheme.cinemaAmber.withValues(alpha: 0.16)
                            : AppTheme.cinemaAmber,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: AppTheme.cinemaAmber.withValues(alpha: 0.7),
                          width: 0.9,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            license.isPro
                                ? Icons.verified_rounded
                                : Icons.workspace_premium_rounded,
                            size: 11,
                            color: license.isPro
                                ? AppTheme.cinemaAmber
                                : Colors.black,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            license.isPro
                                ? (license.isFounder ? 'FOUNDER' : 'PRO')
                                : 'GET PRO',
                            style: TextStyle(
                              color: license.isPro
                                  ? AppTheme.cinemaAmber
                                  : Colors.black,
                              fontSize: 9,
                              fontWeight: FontWeight.w900,
                              letterSpacing: 0.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            // 4-Tab Segmented Bar
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: Container(
                padding: const EdgeInsets.all(3),
                decoration: BoxDecoration(
                  color: AppTheme.backgroundBlack,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: AppTheme.hairline),
                ),
                child: Row(
                  children: [
                    for (var i = 0; i < tabs.length; i++)
                      Expanded(
                        child: GestureDetector(
                          onTap: () {
                            if (haptics) HapticFeedback.selectionClick();
                            setState(() => _activeTab = i);
                          },
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 140),
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            decoration: BoxDecoration(
                              color: _activeTab == i
                                  ? AppTheme.cinemaAmber
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(9),
                            ),
                            child: Text(
                              tabs[i],
                              textAlign: TextAlign.center,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: _activeTab == i
                                    ? Colors.black
                                    : AppTheme.textSecondary,
                                fontSize: 10.5,
                                fontWeight: FontWeight.w800,
                                letterSpacing: 0.7,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
                child: cameraState == null
                    ? const SizedBox(height: 120)
                    : switch (_activeTab) {
                        0 => _buildExposureTab(
                            context, s, cameraState, cameraNotifier, haptics),
                        1 => _buildLookTab(
                            context, s, cameraState, cameraNotifier, haptics),
                        2 => _buildOpticsTab(context, s, cameraState,
                            cameraNotifier, options, optionsNotifier, haptics),
                        _ => _buildCameraTab(context, s, cameraState,
                            cameraNotifier, options, optionsNotifier, haptics),
                      },
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ----------------------------------------------------------- TAB 0: EXPOSURE

  Widget _buildExposureTab(
    BuildContext context,
    AppStrings s,
    CinemaCameraState state,
    CinemaCameraNotifier notifier,
    bool haptics,
  ) {
    final caps = state.proCapabilities;
    final available = caps.available;
    final minLogShutter =
        math.log(caps.minShutterSeconds.clamp(1 / 16000, 1.0));
    final maxLogShutter = math.log(caps.maxShutterSeconds.clamp(1 / 1000, 1.0));
    final curLogShutter = math.log(
      state.shutterSeconds
          .clamp(caps.minShutterSeconds, caps.maxShutterSeconds),
    );
    final minLogIso = math.log(caps.minIso.clamp(16.0, 100000.0));
    final maxLogIso = math.log(caps.maxIso.clamp(100.0, 100000.0));
    final curLogIso = math.log(state.iso.clamp(caps.minIso, caps.maxIso));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (state.proControlError != null) ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            margin: const EdgeInsets.only(bottom: 10),
            decoration: BoxDecoration(
              color: AppTheme.cinemaRed.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: AppTheme.cinemaRed.withValues(alpha: 0.5),
              ),
            ),
            child: Text(
              state.proControlError!,
              style: const TextStyle(color: Colors.white, fontSize: 11),
            ),
          ),
        ],
        TactileRulerSlider(
          label: s.shutterSpeed,
          valueText: state.manualExposureEnabled ? state.shutterLabel : 'AUTO',
          value: curLogShutter,
          min: minLogShutter,
          max: maxLogShutter,
          enabled: available,
          autoActive: !state.manualExposureEnabled,
          haptics: haptics,
          onToggleAuto: () =>
              notifier.setManualExposureEnabled(!state.manualExposureEnabled),
          onChanged: (v) =>
              notifier.previewManualExposure(shutterSeconds: math.exp(v)),
          onChangeEnd: notifier.commitManualExposure,
        ),
        const SizedBox(height: 8),
        TactileRulerSlider(
          label: s.isoSensitivity,
          valueText:
              state.manualExposureEnabled ? '${state.iso.round()}' : 'AUTO',
          value: curLogIso,
          min: minLogIso,
          max: maxLogIso,
          enabled: available,
          autoActive: !state.manualExposureEnabled,
          haptics: haptics,
          onToggleAuto: () =>
              notifier.setManualExposureEnabled(!state.manualExposureEnabled),
          onChanged: (v) => notifier.previewManualExposure(iso: math.exp(v)),
          onChangeEnd: notifier.commitManualExposure,
        ),
        const SizedBox(height: 8),
        TactileRulerSlider(
          label: s.whiteBalance,
          valueText: state.manualWhiteBalanceEnabled
              ? '${state.whiteBalanceKelvin}K'
              : 'AUTO',
          value: state.whiteBalanceKelvin.toDouble(),
          min: 2200,
          max: 9500,
          enabled: available,
          autoActive: !state.manualWhiteBalanceEnabled,
          haptics: haptics,
          onToggleAuto: () => notifier
              .setManualWhiteBalanceEnabled(!state.manualWhiteBalanceEnabled),
          onChanged: (v) =>
              notifier.previewManualWhiteBalance(kelvin: (v / 50).round() * 50),
          onChangeEnd: notifier.commitManualWhiteBalance,
        ),
        const SizedBox(height: 8),
        TactileRulerSlider(
          label: s.manualFocus,
          valueText: state.manualFocusEnabled
              ? '${(state.focusPosition * 100).round()}%'
              : 'AF',
          value: state.focusPosition,
          min: 0.0,
          max: 1.0,
          enabled: available,
          autoActive: !state.manualFocusEnabled,
          haptics: haptics,
          onToggleAuto: () =>
              notifier.setManualFocusEnabled(!state.manualFocusEnabled),
          onChanged: notifier.previewManualFocus,
          onChangeEnd: notifier.commitManualFocus,
        ),
        const SizedBox(height: 8),
        // A -> B Rack Focus Pull Markers Bar (Blackmagic-style)
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: AppTheme.cardDark,
            borderRadius: BorderRadius.circular(11),
            border: Border.all(
              color: (state.focusMarkerA != null && state.focusMarkerB != null)
                  ? AppTheme.cinemaAmber.withValues(alpha: 0.5)
                  : AppTheme.hairline,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Text(
                    'A → B FOCUS PULL',
                    style: AppTheme.monoStyle(
                      color: AppTheme.textSecondary,
                      fontSize: 9.5,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.6,
                    ),
                  ),
                  const Spacer(),
                  for (final sec in const [0.8, 1.5, 2.5])
                    Padding(
                      padding: const EdgeInsets.only(left: 4),
                      child: GestureDetector(
                        onTap: available
                            ? () {
                                if (haptics) HapticFeedback.selectionClick();
                                notifier.setFocusPullDuration(sec);
                              }
                            : null,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: (state.focusPullDuration - sec).abs() < 0.1
                                ? AppTheme.cinemaAmber
                                : AppTheme.backgroundBlack,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            '${sec}s',
                            style: AppTheme.monoStyle(
                              color:
                                  (state.focusPullDuration - sec).abs() < 0.1
                                      ? Colors.black
                                      : AppTheme.textSecondary,
                              fontSize: 9,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 7),
              Row(
                children: [
                  Expanded(
                    child: _PillChoice(
                      label: state.focusMarkerA == null
                          ? 'SET A'
                          : 'A ${(state.focusMarkerA! * 100).round()}%',
                      selected: state.focusMarkerA != null && !state.focusAtB,
                      enabled: available,
                      compact: true,
                      onTap: () {
                        if (haptics) HapticFeedback.selectionClick();
                        notifier.captureFocusMarker(false);
                      },
                    ),
                  ),
                  const SizedBox(width: 5),
                  Expanded(
                    child: _PillChoice(
                      label: state.focusMarkerB == null
                          ? 'SET B'
                          : 'B ${(state.focusMarkerB! * 100).round()}%',
                      selected: state.focusMarkerB != null && state.focusAtB,
                      enabled: available,
                      compact: true,
                      onTap: () {
                        if (haptics) HapticFeedback.selectionClick();
                        notifier.captureFocusMarker(true);
                      },
                    ),
                  ),
                  const SizedBox(width: 5),
                  Expanded(
                    child: _PillChoice(
                      label: 'PULL A↔B',
                      selected: state.focusMarkerA != null &&
                          state.focusMarkerB != null,
                      enabled: available &&
                          state.focusMarkerA != null &&
                          state.focusMarkerB != null,
                      compact: true,
                      onTap: () {
                        if (haptics) HapticFeedback.mediumImpact();
                        notifier.triggerFocusPullAB();
                      },
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        // Anti-Flicker Shutter-Priority Selector (50Hz ID/EU/Asia | 60Hz US/JP | OFF)
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: AppTheme.cardDark,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: !state.is180ShutterLocked && state.antiFlickerMode != 'off'
                  ? AppTheme.cinemaAmber.withValues(alpha: 0.45)
                  : AppTheme.hairline,
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'ANTI-FLICKER VIDEO',
                      style: AppTheme.monoStyle(
                        color: Colors.white,
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.6,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      state.is180ShutterLocked
                          ? '180° · Auto ISO'
                          : s.isId
                          ? 'Sinkronisasi lampu + Auto ISO'
                          : 'Flicker-free shutter lock + smooth Auto-ISO',
                      style: const TextStyle(
                        color: AppTheme.textSecondary,
                        fontSize: 9.5,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  color: AppTheme.backgroundBlack,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: AppTheme.hairline),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final opt in const [
                      ('50hz', '50Hz'),
                      ('60hz', '60Hz'),
                      ('off', 'OFF'),
                    ])
                      GestureDetector(
                        onTap: () {
                          if (haptics) HapticFeedback.selectionClick();
                          notifier.setAntiFlickerMode(opt.$1);
                        },
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 130),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: !state.is180ShutterLocked && state.antiFlickerMode == opt.$1
                                ? AppTheme.cinemaAmber
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            opt.$2,
                            style: AppTheme.monoStyle(
                              color: !state.is180ShutterLocked && state.antiFlickerMode == opt.$1
                                  ? Colors.black
                                  : AppTheme.textSecondary,
                              fontSize: 9.5,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        _ToggleGrid(
          cards: [
            _SwitchCardData(
              title: s.processZero,
              subtitle: s.processZeroSub,
              active: state.processZeroEnabled,
              onTap: () =>
                  notifier.setProcessZeroEnabled(!state.processZeroEnabled),
            ),
            _SwitchCardData(
              title: s.saveDngRaw,
              subtitle: s.saveDngRawSub,
              active: state.saveDngRaw,
              enabled: state.processZeroEnabled,
              onTap: () => notifier.setSaveDngRaw(!state.saveDngRaw),
            ),
            _SwitchCardData(
              title: s.nightStack,
              subtitle: s.nightStackSub,
              active: state.nightStack,
              enabled: state.processZeroEnabled,
              onTap: () => notifier.setNightStack(!state.nightStack),
            ),
            _SwitchCardData(
              title: s.heif10Bit,
              subtitle: s.heif10BitSub,
              active: state.heif10Bit,
              onTap: () => notifier.setHeif10Bit(!state.heif10Bit),
            ),
            if (caps.supports48MP || state.hiRes48MP)
              _SwitchCardData(
                title: s.hiRes48MP,
                subtitle: s.hiRes48MPSub,
                active: state.hiRes48MP,
                enabled: !state.isRecordingVideo,
                onTap: () => notifier.setHiRes48MP(!state.hiRes48MP),
              ),
            _SwitchCardData(
              title: s.hlMetering,
              subtitle: s.hlMeteringSub,
              active: state.highlightMeteringEnabled,
              onTap: () => notifier
                  .setHighlightMeteringEnabled(!state.highlightMeteringEnabled),
            ),
            _SwitchCardData(
              title: s.rule180,
              subtitle: '1/${state.acquisitionFps * 2}s · Auto ISO',
              active: state.is180ShutterLocked,
              enabled: available && state.captureMode.isVideo,
              onTap: notifier.toggle180DegreeShutter,
            ),
            if (caps.supportsAppleLog)
              _SwitchCardData(
                title: s.appleLog,
                subtitle: state.appleLogEnabled ? state.recordingLookLabel : 'Main10 · FULL',
                active: state.appleLogEnabled,
                enabled: state.captureMode.isVideo && !state.isRecordingVideo,
                onTap: () => notifier.setAppleLog(!state.appleLogEnabled),
              ),
            _SwitchCardData(
              title: 'CINE LOG',
              subtitle: s.isId
                  ? 'Flat 10-bit Log universal + Monitor LUT'
                  : 'Flat 10-bit Log curve + Monitor LUT',
              active: state.cineLogEnabled,
              enabled: !state.isRecordingVideo,
              onTap: () => notifier.setCineLogEnabled(!state.cineLogEnabled),
            ),
            if (caps.supportsProRes)
              _SwitchCardData(
                title: s.proRes422,
                subtitle: s.proRes422Sub,
                active: state.proResEnabled,
                enabled: !state.isRecordingVideo,
                onTap: () => notifier.setProResEnabled(!state.proResEnabled),
              ),
          ],
          haptics: haptics,
        ),
      ],
    );
  }

  // --------------------------------------------------------------- TAB 1: LOOK

  Widget _buildLookTab(
    BuildContext context,
    AppStrings s,
    CinemaCameraState state,
    CinemaCameraNotifier notifier,
    bool haptics,
  ) {
    final look = state.filmLook;
    void update(FilmLook next) => notifier.setFilmLook(next);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Import .cube action
        GestureDetector(
          onTap: () async {
            if (haptics) HapticFeedback.selectionClick();
            if (!ref.read(licenseProvider).isPro) {
              final unlocked = await showLicenseActivationSheet(
                context,
                featureName: 'Import .cube 3D LUT',
              );
              if (unlocked != true || !context.mounted) return;
            }
            try {
              final added = await notifier.importCubeLuts();
              if (!context.mounted || added == 0) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(s.lutImportedCount(added)),
                  backgroundColor: AppTheme.cardDark,
                  behavior: SnackBarBehavior.floating,
                ),
              );
            } catch (error) {
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(s.lutImportFailed(error)),
                  backgroundColor: AppTheme.cinemaRed,
                  behavior: SnackBarBehavior.floating,
                ),
              );
            }
          },
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            decoration: BoxDecoration(
              color: AppTheme.cinemaAmber.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: AppTheme.cinemaAmber.withValues(alpha: 0.65),
              ),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Icon(
                  Icons.file_upload_outlined,
                  color: AppTheme.cinemaAmber,
                  size: 16,
                ),
                const SizedBox(width: 8),
                Text(
                  s.importCube,
                  style: const TextStyle(
                    color: AppTheme.cinemaAmber,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.8,
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        _SectionLabel(
          s.isId ? 'PRESISI LUT & ANTI-BANDING' : 'LUT PRECISION & DITHER',
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: _PillChoice(
                label: '33³ FAST',
                selected: !state.lutPrecisionMaster,
                compact: true,
                onTap: () {
                  if (haptics) HapticFeedback.selectionClick();
                  notifier.setLutPrecisionMaster(false);
                },
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              flex: 2,
              child: _PillChoice(
                label: '65³ MASTER (PRO)',
                selected: state.lutPrecisionMaster,
                compact: true,
                onTap: () {
                  if (haptics) HapticFeedback.selectionClick();
                  notifier.setLutPrecisionMaster(true);
                },
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        _ToggleGrid(
          haptics: haptics,
          cards: [
            _SwitchCardData(
              title: s.stockEffects,
              subtitle: s.stockEffectsSub,
              active: look.useStockEffects,
              onTap: () => update(
                look.copyWith(useStockEffects: !look.useStockEffects),
              ),
            ),
            _SwitchCardData(
              title: s.isId ? '8-Bit Blue Dither' : '8-Bit Anti-Banding',
              subtitle: s.isId
                  ? 'Haluskan gradasi langit di HEVC 8-bit'
                  : 'Zero sky banding on 8-bit exports',
              active: state.lutDitherEnabled,
              onTap: () =>
                  notifier.setLutDitherEnabled(!state.lutDitherEnabled),
            ),
            if (state.proCapabilities.supportsProRes)
              _SwitchCardData(
                title: s.bakeProRes,
                subtitle: s.bakeProResSub,
                active: state.bakeLookIntoProRes,
                enabled: !state.isRecordingVideo,
                onTap: () =>
                    notifier.setBakeLookIntoProRes(!state.bakeLookIntoProRes),
              ),
          ],
        ),
        const SizedBox(height: 12),
        _CompactSliderRow(
          label: s.deepShadow,
          value: look.shadowDepth,
          onChanged: (v) => update(look.copyWith(shadowDepth: v)),
        ),
        _CompactSliderRow(
          label: s.acutance,
          value: look.acutance,
          onChanged: (v) => update(look.copyWith(acutance: v)),
        ),
        _CompactSliderRow(
          label: s.filmicRollOff,
          value: look.filmicRollOff,
          onChanged: (v) => update(look.copyWith(filmicRollOff: v)),
        ),
        if (!look.useStockEffects ||
            state.selectedTone.isLutTone ||
            state.selectedTone.isCustom) ...[
          const SizedBox(height: 4),
          _CompactSliderRow(
            label: s.grain,
            value: look.grain,
            onChanged: (v) =>
                update(look.copyWith(grain: v, useStockEffects: false)),
          ),
          _CompactSliderRow(
            label: s.grainSize,
            value: look.grainSize,
            onChanged: (v) =>
                update(look.copyWith(grainSize: v, useStockEffects: false)),
          ),
          _CompactSliderRow(
            label: s.halation,
            value: look.halation,
            onChanged: (v) =>
                update(look.copyWith(halation: v, useStockEffects: false)),
          ),
          _CompactSliderRow(
            label: s.bloom,
            value: look.bloom,
            onChanged: (v) =>
                update(look.copyWith(bloom: v, useStockEffects: false)),
          ),
          _CompactSliderRow(
            label: s.vignette,
            value: look.vignette,
            onChanged: (v) =>
                update(look.copyWith(vignette: v, useStockEffects: false)),
          ),
        ],
      ],
    );
  }

  // ------------------------------------------------------------- TAB 2: OPTICS

  Widget _buildOpticsTab(
    BuildContext context,
    AppStrings s,
    CinemaCameraState state,
    CinemaCameraNotifier notifier,
    CameraOptionsState options,
    CameraOptionsNotifier optionsNotifier,
    bool haptics,
  ) {
    final isBusy = state.isRecordingVideo;
    const desqueezeChoices = [1.0, 1.33, 1.55];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionLabel(s.frameFormat),
        const SizedBox(height: 8),
        GridView.count(
          crossAxisCount: 4,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          mainAxisSpacing: 8,
          crossAxisSpacing: 8,
          childAspectRatio: 1.28,
          children: CameraFrameFormat.values.map((fmt) {
            final selected = state.frameFormat == fmt;
            return GestureDetector(
              onTap: isBusy
                  ? null
                  : () {
                      if (haptics) HapticFeedback.selectionClick();
                      notifier.setFrameFormat(fmt);
                    },
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 140),
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                decoration: BoxDecoration(
                  color: selected
                      ? AppTheme.cinemaAmber.withValues(alpha: 0.16)
                      : AppTheme.cardDark,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: selected ? AppTheme.cinemaAmber : AppTheme.hairline,
                    width: selected ? 1.3 : 0.9,
                  ),
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      fmt.label,
                      style: AppTheme.monoStyle(
                        color: selected
                            ? AppTheme.cinemaAmber
                            : AppTheme.textPrimary,
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      fmt.subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: AppTheme.textSecondary,
                        fontSize: 8.5,
                      ),
                    ),
                  ],
                ),
              ),
            );
          }).toList(),
        ),
        const SizedBox(height: 12),
        _ToggleGrid(
          haptics: haptics,
          cards: [
            _SwitchCardData(
              title: s.trueCrop,
              subtitle: s.trueCropSub,
              active: state.anamorphicCrop,
              enabled: !isBusy && state.effectiveFrameAspectRatio > 0.1,
              onTap: () => notifier.setAnamorphicCrop(!state.anamorphicCrop),
            ),
          ],
        ),
        const SizedBox(height: 14),
        _SectionLabel(s.desqueeze),
        const SizedBox(height: 4),
        Text(
          state.anamorphicDesqueeze > 1.02
              ? s.anamorphicHintActive(state.anamorphicDesqueeze)
              : s.anamorphicHintIdle,
          style: TextStyle(
            color: state.anamorphicDesqueeze > 1.02
                ? AppTheme.cinemaAmber
                : AppTheme.textSecondary,
            fontSize: 10.5,
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: desqueezeChoices.map((factor) {
            final selected = (state.anamorphicDesqueeze - factor).abs() < 0.02;
            final label =
                factor == 1.0 ? s.off : '${factor.toStringAsFixed(2)}×';
            return Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 3),
                child: _PillChoice(
                  label: label,
                  selected: selected,
                  enabled: !isBusy,
                  onTap: () {
                    if (haptics) HapticFeedback.selectionClick();
                    notifier.setAnamorphicDesqueeze(factor);
                  },
                ),
              ),
            );
          }).toList(),
        ),
        const SizedBox(height: 14),
        _SectionLabel(s.grid),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: GridOverlayType.values.map((type) {
            final selected = options.gridType == type;
            return _PillChoice(
              label: type.label,
              selected: selected,
              onTap: () {
                if (haptics) HapticFeedback.selectionClick();
                optionsNotifier.setGridType(type);
                if (type == GridOverlayType.none && state.showGrid) {
                  notifier.toggleGrid();
                } else if (type != GridOverlayType.none && !state.showGrid) {
                  notifier.toggleGrid();
                }
              },
            );
          }).toList(),
        ),
        const SizedBox(height: 14),
        _SectionLabel(
          s.isId ? 'ZOOM RAMP SERVO HALUS' : 'MOTORIZED ZOOM RAMP SPEED',
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            for (final (speed, label) in const [
              (0.0, 'INSTANT'),
              (0.8, 'SLOW'),
              (2.0, 'MED'),
              (4.5, 'FAST'),
            ])
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2.5),
                  child: _PillChoice(
                    label: label,
                    selected: (state.zoomRampSpeed - speed).abs() < 0.25,
                    compact: true,
                    onTap: () {
                      if (haptics) HapticFeedback.selectionClick();
                      notifier.setZoomRampSpeed(speed);
                    },
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            for (final z in [1.0, 1.5, 2.0, 3.0])
              if (z >= state.minZoom - 0.05 && z <= state.maxZoom + 0.05)
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 2.5),
                    child: _PillChoice(
                      label: 'RAMP ${z == 1.5 ? '1.5×' : '${z.round()}×'}',
                      selected: (state.zoomLevel - z).abs() < 0.08,
                      compact: true,
                      onTap: () {
                        if (haptics) HapticFeedback.selectionClick();
                        notifier.rampZoomTo(z);
                      },
                    ),
                  ),
                ),
          ],
        ),
      ],
    );
  }

  // ------------------------------------------------------------- TAB 3: CAMERA

  Widget _buildCameraTab(
    BuildContext context,
    AppStrings s,
    CinemaCameraState state,
    CinemaCameraNotifier notifier,
    CameraOptionsState options,
    CameraOptionsNotifier optionsNotifier,
    bool haptics,
  ) {
    final isBusy = state.isRecordingVideo;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionLabel(s.resolution),
        const SizedBox(height: 8),
        Row(
          children: CaptureResolution.values.map((res) {
            final selected = state.resolution == res;
            return Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2.5),
                child: _PillChoice(
                  label: res.label,
                  selected: selected,
                  enabled: !isBusy,
                  compact: true,
                  onTap: () {
                    if (haptics) HapticFeedback.selectionClick();
                    notifier.setResolution(res);
                  },
                ),
              ),
            );
          }).toList(),
        ),
        if (state.resolution.isOpenGate) ...[
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: AppTheme.cinemaAmber.withValues(alpha: 0.10),
              borderRadius: BorderRadius.circular(9),
              border: Border.all(
                color: AppTheme.cinemaAmber.withValues(alpha: 0.45),
                width: 0.8,
              ),
            ),
            child: Row(
              children: [
                const Icon(
                  Icons.aspect_ratio_rounded,
                  size: 14,
                  color: AppTheme.cinemaAmber,
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    s.isId
                        ? 'Open Gate 4032×3024 (4:3 penuh, maks 30fps)'
                        : 'Open Gate 4032×3024 (full 4:3 sensor, max 30fps)',
                    style: const TextStyle(
                      color: AppTheme.cinemaAmber,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                GestureDetector(
                  onTap: () {
                    if (haptics) HapticFeedback.selectionClick();
                    notifier.setOpenGateDualGuideEnabled(
                      !state.openGateDualGuideEnabled,
                    );
                  },
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: state.openGateDualGuideEnabled
                          ? AppTheme.cinemaAmber
                          : AppTheme.cardDark,
                      borderRadius: BorderRadius.circular(7),
                    ),
                    child: Text(
                      '16:9+9:16',
                      style: TextStyle(
                        color: state.openGateDualGuideEnabled
                            ? Colors.black
                            : AppTheme.textSecondary,
                        fontSize: 9.5,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 12),
        _SectionLabel(s.frameRate),
        const SizedBox(height: 8),
        Row(
          children: CaptureFrameRate.values.map((fps) {
            final selected = state.frameRate == fps;
            final disabledForOpenGate =
                state.resolution.isOpenGate && fps == CaptureFrameRate.fps60;
            final disabledForSlowMo = state.offSpeedFps >= 60;
            return Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 3),
                child: _PillChoice(
                  label: '${fps.label} FPS',
                  selected: selected,
                  enabled: !isBusy && !disabledForOpenGate && !disabledForSlowMo,
                  onTap: () {
                    if (haptics) HapticFeedback.selectionClick();
                    notifier.setFrameRate(fps);
                  },
                ),
              ),
            );
          }).toList(),
        ),
        const SizedBox(height: 12),
        _SectionLabel(
          s.isId ? 'OFF-SPEED CINEMA SLOW-MO' : 'OFF-SPEED CINEMA SLOW-MO',
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            for (final (fpsVal, label, enabledOpt) in [
              (0, '1× NORMAL', true),
              (60, '2.5× (60→24)', true),
              (120, '5× (120→24)', state.proCapabilities.supportsSlowMo120 || state.offSpeedFps >= 120),
            ])
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2.5),
                  child: _PillChoice(
                    label: label,
                    selected: state.offSpeedFps == fpsVal,
                    enabled: !isBusy && enabledOpt,
                    compact: true,
                    onTap: () {
                      if (haptics) HapticFeedback.selectionClick();
                      notifier.setOffSpeedFps(fpsVal);
                    },
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 12),
        _SectionLabel(
          s.isId ? 'CODEC VIDEO & BITRATE' : 'VIDEO CODEC & BITRATE',
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final (key, label, canUse) in [
              ('hevc8', '8B HEVC', true),
              ('hevc10', '10B MAIN10', state.proCapabilities.supportsHevc10),
              ('prores_lt', 'PRORES LT', state.proCapabilities.supportsProRes),
              ('prores_422', 'PRORES 422', state.proCapabilities.supportsProRes),
              ('prores_hq', 'PRORES HQ', state.proCapabilities.supportsProRes),
            ])
              _PillChoice(
                label: label,
                selected: state.videoCodec == key,
                enabled: !isBusy && canUse,
                compact: true,
                onTap: () {
                  if (haptics) HapticFeedback.selectionClick();
                  notifier.setVideoCodec(key);
                },
              ),
          ],
        ),
        if (!state.isProResVideoCodec) ...[
          const SizedBox(height: 8),
          Row(
            children: [
              for (final (key, label) in const [
                ('standard', 'STD BITRATE'),
                ('high', 'HIGH 100M'),
                ('max', 'MAX 150M+'),
              ])
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 2.5),
                    child: _PillChoice(
                      label: label,
                      selected: state.bitrateTier == key,
                      enabled: !isBusy,
                      compact: true,
                      onTap: () {
                        if (haptics) HapticFeedback.selectionClick();
                        notifier.setBitrateTier(key);
                      },
                    ),
                  ),
                ),
            ],
          ),
        ],
        const SizedBox(height: 12),
        _SectionLabel(
          s.isId ? 'STABILISASI VIDEO & OPTIK' : 'VIDEO STABILIZATION & OPTICS',
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            for (final (key, label) in [
              ('adaptive', 'AUTO'),
              ('off', 'OFF'),
              ('standard', 'STD'),
              ('cinematic', 'CINE'),
              ('extended', 'EXT'),
            ])
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2.5),
                  child: _PillChoice(
                    label: label,
                    selected: state.stabilizationMode == key,
                    enabled: !isBusy,
                    compact: true,
                    onTap: () {
                      if (haptics) HapticFeedback.selectionClick();
                      notifier.setStabilizationMode(key);
                    },
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 8),
        _ToggleGrid(
          haptics: haptics,
          cards: [
            _SwitchCardData(
              title: s.isId
                  ? 'Koreksi Distorsi Lensa'
                  : 'Lens Distortion Fix',
              subtitle: s.isId
                  ? 'Luruskan pinggiran melengkung 0.5×'
                  : 'Straighten 0.5× ultra-wide edges',
              active: state.geometricDistortionEnabled,
              onTap: () => notifier.setGeometricDistortionEnabled(
                !state.geometricDistortionEnabled,
              ),
            ),
            _SwitchCardData(
              title: 'Gyroflow .GCSV',
              subtitle: s.isId
                  ? 'Simpan data 200Hz gyro pendamping .mov'
                  : 'Save 200Hz IMU sidecar next to .mov',
              active: state.gyroflowEnabled,
              enabled: !isBusy,
              onTap: () => notifier.setGyroflowEnabled(!state.gyroflowEnabled),
            ),
          ],
        ),
        const SizedBox(height: 10),
        // Torch Fill-Light Dimmer (10% - 100%)
        Container(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
          decoration: BoxDecoration(
            color: AppTheme.cardDark,
            borderRadius: BorderRadius.circular(11),
            border: Border.all(color: AppTheme.hairline),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    s.isId ? 'DIMMER LED TORCH' : 'TORCH FILL-LIGHT DIMMER',
                    style: const TextStyle(
                      color: AppTheme.textSecondary,
                      fontSize: 10,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.6,
                    ),
                  ),
                  Text(
                    '${(state.torchLevel * 100).round()}%',
                    style: AppTheme.monoStyle(
                      color: AppTheme.cinemaAmber,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ],
              ),
              SizedBox(
                height: 28,
                child: Slider(
                  value: state.torchLevel.clamp(0.10, 1.0),
                  min: 0.10,
                  max: 1.0,
                  divisions: 9,
                  activeColor: AppTheme.cinemaAmber,
                  inactiveColor: Colors.white12,
                  onChanged: (v) => notifier.setTorchLevel(v),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        // Tahap 2 Metal Preview & Direct LUT Recording
        _ToggleGrid(
          haptics: haptics,
          cards: [
            _SwitchCardData(
              title: s.liveMetalLut,
              subtitle: s.liveMetalLutSub,
              active: state.isGpuGradingActive,
              enabled: !isBusy && !(state.captureMode.isVideo && state.hasRenderableLook),
              onTap: () => notifier.setLiveMetalEnabled(!state.liveMetalEnabled),
            ),
            _SwitchCardData(
              title: s.directLutRec,
              subtitle: state.recordingLookLabel,
              active: state.directLutRecordingEnabled,
              enabled: !isBusy && !state.isProResVideoCodec,
              onTap: () => notifier
                  .setDirectLutRecordingEnabled(!state.directLutRecordingEnabled),
            ),
            _SwitchCardData(
              title: s.volumeShutter,
              subtitle: s.volumeShutterSub,
              active: state.volumeShutterEnabled,
              onTap: () =>
                  notifier.setVolumeShutterEnabled(!state.volumeShutterEnabled),
            ),
            _SwitchCardData(
              title: s.isId ? 'Review Setelah Ambil' : 'Review After Capture',
              subtitle: s.isId
                  ? 'Buka preview instan pasca jepret/rekam'
                  : 'Open instant preview after photo/video',
              active: state.autoPreviewAfterCapture,
              onTap: () => notifier.setAutoPreviewAfterCapture(
                !state.autoPreviewAfterCapture,
              ),
            ),
          ],
        ),
        if (_audioInputs.isNotEmpty) ...[
          const SizedBox(height: 14),
          _SectionLabel(s.audioInput),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: _audioInputs.map((input) {
              final uid = (input['uid'] ?? '').toString();
              final name = (input['name'] ?? 'Mic').toString();
              final selected = input['selected'] == true;
              return _PillChoice(
                label: name,
                selected: selected,
                enabled: !isBusy,
                onTap: () async {
                  if (haptics) HapticFeedback.selectionClick();
                  await ref
                      .read(cinemaCameraRepositoryProvider)
                      .selectAudioInput(uid);
                  await _loadAudioInputs();
                },
              );
            }).toList(),
          ),
        ],
        const SizedBox(height: 12),
        _SectionLabel('AUDIO PRO (48KHZ)'),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: _PillChoice(
                label: 'AAC 48K',
                selected: state.audioFormat != 'lpcm24',
                enabled: !isBusy,
                compact: true,
                onTap: () {
                  if (haptics) HapticFeedback.selectionClick();
                  notifier.setAudioProOptions(format: 'aac');
                },
              ),
            ),
            const SizedBox(width: 5),
            Expanded(
              child: _PillChoice(
                label: 'LPCM 24-BIT',
                selected: state.audioFormat == 'lpcm24',
                enabled: !isBusy,
                compact: true,
                onTap: () {
                  if (haptics) HapticFeedback.selectionClick();
                  notifier.setAudioProOptions(format: 'lpcm24');
                },
              ),
            ),
            const SizedBox(width: 5),
            Expanded(
              child: _PillChoice(
                label: state.audioStereo ? 'STEREO' : 'MONO',
                selected: state.audioStereo,
                enabled: !isBusy,
                compact: true,
                onTap: () {
                  if (haptics) HapticFeedback.selectionClick();
                  notifier.setAudioProOptions(stereo: !state.audioStereo);
                },
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        _SectionLabel(s.dopMonitors),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _PillChoice(
              label: s.focusPeaking,
              selected: state.focusPeakingEnabled,
              onTap: () =>
                  notifier.setDopOverlay(focusPeaking: !state.focusPeakingEnabled),
            ),
            _PillChoice(
              label: s.zebraStripes,
              selected: state.zebraEnabled,
              onTap: () => notifier.setDopOverlay(zebra: !state.zebraEnabled),
            ),
            _PillChoice(
              label: s.falseColor,
              selected: state.falseColorEnabled,
              onTap: () =>
                  notifier.setDopOverlay(falseColor: !state.falseColorEnabled),
            ),
            _PillChoice(
              label: s.horizonLevel,
              selected: state.horizonLevelEnabled,
              onTap: () =>
                  notifier.setDopOverlay(horizon: !state.horizonLevelEnabled),
            ),
            _PillChoice(
              label: s.audioMeter,
              selected: state.audioMeterEnabled,
              onTap: () =>
                  notifier.setDopOverlay(audioMeter: !state.audioMeterEnabled),
            ),
            _PillChoice(
              label: s.liveScope,
              selected: state.liveScopeEnabled,
              onTap: () =>
                  notifier.setDopOverlay(liveScope: !state.liveScopeEnabled),
            ),
          ],
        ),
        if (state.zebraEnabled) ...[
          const SizedBox(height: 10),
          _SectionLabel(
            s.isId ? 'ZEBRA MODE & AMBANG IRE' : 'ZEBRA MODE & IRE THRESHOLD',
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final (key, label) in [
                ('highlight', 'CLIP'),
                ('skin', 'SKIN 52%'),
                ('midGrey', 'GREY 40%'),
              ])
                _PillChoice(
                  label: label,
                  selected: state.zebraMode == key,
                  onTap: () {
                    if (haptics) HapticFeedback.selectionClick();
                    notifier.setZebraOptions(mode: key);
                  },
                ),
              for (final thresh in [0.75, 0.85, 0.90, 0.95])
                _PillChoice(
                  label: '${(thresh * 100).round()}%',
                  selected: (state.zebraThreshold - thresh).abs() < 0.02,
                  onTap: () {
                    if (haptics) HapticFeedback.selectionClick();
                    notifier.setZebraOptions(threshold: thresh);
                  },
                ),
            ],
          ),
        ],
        if (state.falseColorEnabled) ...[
          const SizedBox(height: 10),
          _SectionLabel('FALSE COLOR (CIE L* SMPTE)'),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: _PillChoice(
                  label: 'POST-LUT',
                  selected: !state.falseColorPreLut,
                  onTap: () {
                    if (haptics) HapticFeedback.selectionClick();
                    notifier.setFalseColorPreLut(false);
                  },
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _PillChoice(
                  label: 'PRE-LUT (SENSOR)',
                  selected: state.falseColorPreLut,
                  onTap: () {
                    if (haptics) HapticFeedback.selectionClick();
                    notifier.setFalseColorPreLut(true);
                  },
                ),
              ),
            ],
          ),
          const SizedBox(height: 5),
          Text(
            s.isId
                ? 'Ungu <15% · Biru 15–20% · Hijau 46–48% Grey · Pink 61–65% Kulit · Merah >97%'
                : 'Purple <15% · Blue 15–20% · Green 46–48% Grey · Pink 61–65% Skin · Red >97%',
            style: const TextStyle(color: AppTheme.textSecondary, fontSize: 9.5),
          ),
        ],
        if (state.focusPeakingEnabled) ...[
          const SizedBox(height: 10),
          _SectionLabel(
            s.isId ? 'FOCUS PEAKING 5×5' : 'FOCUS PEAKING 5×5 LAPLACIAN',
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final (key, label) in [
                ('amber', 'AMBER'),
                ('red', 'RED'),
                ('green', 'GREEN'),
                ('white', 'WHITE'),
              ])
                _PillChoice(
                  label: label,
                  selected: state.peakingColor == key,
                  onTap: () {
                    if (haptics) HapticFeedback.selectionClick();
                    notifier.setPeakingOptions(color: key);
                  },
                ),
              for (final (val, label) in [
                (0.35, 'LOW'),
                (0.65, 'MED'),
                (0.95, 'HIGH'),
              ])
                _PillChoice(
                  label: label,
                  selected: (state.peakingSensitivity - val).abs() < 0.12,
                  onTap: () {
                    if (haptics) HapticFeedback.selectionClick();
                    notifier.setPeakingOptions(sensitivity: val);
                  },
                ),
            ],
          ),
        ],
        const SizedBox(height: 16),
        WatermarkFramePicker(
          selectedStyle: state.watermarkStyle,
          selectedTheme: state.watermarkTheme,
          compact: true,
          onStyleChanged: (style) => notifier.setCameraWatermark(style: style),
          onThemeChanged: (theme) => notifier.setCameraWatermark(theme: theme),
        ),
        const SizedBox(height: 8),
        _ToggleGrid(
          haptics: haptics,
          cards: [
            _SwitchCardData(
              title: s.dateStamp,
              subtitle: "'YY MM DD",
              active: state.watermarkDateStamp,
              onTap: () => notifier.setCameraWatermark(
                dateStamp: !state.watermarkDateStamp,
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        Row(
          children: [
            Expanded(
              child: _PillChoice(
                label: '${s.haptics}: ${options.hapticFeedback ? s.on : s.off}',
                selected: options.hapticFeedback,
                onTap: () =>
                    optionsNotifier.toggleHapticFeedback(!options.hapticFeedback),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _PillChoice(
                label: s.presetLibrary,
                selected: false,
                onTap: () {
                  Navigator.pop(context);
                  showModalBottomSheet<void>(
                    context: context,
                    backgroundColor: Colors.transparent,
                    isScrollControlled: true,
                    builder: (_) => const PresetLibraryIoSheet(),
                  );
                },
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _PillChoice(
                label: s.aboutApp,
                selected: false,
                onTap: () {
                  Navigator.pop(context);
                  Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                      builder: (_) => const AboutScreen(),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _SectionLabel extends StatelessWidget {
  final String text;
  const _SectionLabel(this.text);

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: const TextStyle(
        color: AppTheme.textSecondary,
        fontSize: 10,
        fontWeight: FontWeight.w800,
        letterSpacing: 1.1,
      ),
    );
  }
}

class _PillChoice extends StatelessWidget {
  final String label;
  final bool selected;
  final bool enabled;
  final bool compact;
  final VoidCallback onTap;

  const _PillChoice({
    required this.label,
    required this.selected,
    required this.onTap,
    this.enabled = true,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: enabled ? onTap : null,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: EdgeInsets.symmetric(
          horizontal: compact ? 6 : 12,
          vertical: 9,
        ),
        decoration: BoxDecoration(
          color: selected
              ? AppTheme.cinemaAmber.withValues(alpha: 0.16)
              : AppTheme.cardDark,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: selected ? AppTheme.cinemaAmber : AppTheme.hairline,
            width: selected ? 1.2 : 0.9,
          ),
        ),
        child: Text(
          label,
          textAlign: TextAlign.center,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: !enabled
                ? Colors.white24
                : selected
                    ? AppTheme.cinemaAmber
                    : AppTheme.textPrimary,
            fontSize: 11,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.4,
          ),
        ),
      ),
    );
  }
}

class _SwitchCardData {
  final String title;
  final String subtitle;
  final bool active;
  final bool enabled;
  final VoidCallback onTap;

  const _SwitchCardData({
    required this.title,
    required this.subtitle,
    required this.active,
    required this.onTap,
    this.enabled = true,
  });
}

class _ToggleGrid extends StatelessWidget {
  final List<_SwitchCardData> cards;
  final bool haptics;

  const _ToggleGrid({required this.cards, required this.haptics});

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    for (var i = 0; i < cards.length; i += 2) {
      final left = cards[i];
      final right = i + 1 < cards.length ? cards[i + 1] : null;
      rows.add(
        Row(
          children: [
            Expanded(child: _buildCard(left)),
            const SizedBox(width: 8),
            Expanded(
              child: right != null ? _buildCard(right) : const SizedBox.shrink(),
            ),
          ],
        ),
      );
      if (i + 2 < cards.length) rows.add(const SizedBox(height: 8));
    }
    return Column(children: rows);
  }

  Widget _buildCard(_SwitchCardData card) {
    return GestureDetector(
      onTap: card.enabled
          ? () {
              if (haptics) HapticFeedback.selectionClick();
              card.onTap();
            }
          : null,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: card.active
              ? AppTheme.cinemaAmber.withValues(alpha: 0.14)
              : AppTheme.cardDark,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: card.active ? AppTheme.cinemaAmber : AppTheme.hairline,
            width: card.active ? 1.2 : 0.9,
          ),
        ),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    card.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: !card.enabled
                          ? Colors.white24
                          : card.active
                              ? AppTheme.cinemaAmber
                              : AppTheme.textPrimary,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.5,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    card.subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: AppTheme.textSecondary,
                      fontSize: 9.5,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: card.active
                    ? AppTheme.cinemaAmber
                    : Colors.white.withValues(alpha: 0.16),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CompactSliderRow extends StatelessWidget {
  final String label;
  final double value;
  final ValueChanged<double> onChanged;

  const _CompactSliderRow({
    required this.label,
    required this.value,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        children: [
          SizedBox(
            width: 96,
            child: Text(
              label,
              style: const TextStyle(
                color: AppTheme.textSecondary,
                fontSize: 10,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.6,
              ),
            ),
          ),
          Expanded(
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 2,
                activeTrackColor: AppTheme.cinemaAmber,
                inactiveTrackColor: Colors.white12,
                thumbColor: AppTheme.cinemaAmber,
                thumbShape:
                    const RoundSliderThumbShape(enabledThumbRadius: 6.5),
                overlayShape:
                    const RoundSliderOverlayShape(overlayRadius: 13),
              ),
              child: Slider(
                value: value.clamp(0.0, 1.0),
                onChanged: onChanged,
              ),
            ),
          ),
          SizedBox(
            width: 34,
            child: Text(
              '${(value * 100).round()}',
              textAlign: TextAlign.right,
              style: AppTheme.monoStyle(
                color: AppTheme.textPrimary,
                fontSize: 11,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
