// lib/features/cinema_camera/presentation/widgets/film_look_section.dart

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../core/l10n/app_strings.dart';
import '../../../../core/theme/app_theme.dart';
import '../../domain/entities/film_look.dart';
import '../providers/cinema_camera_provider.dart';
import '../providers/cinema_camera_state.dart';

/// "Film emulation" panel: `.cube` import plus grain / halation / bloom /
/// vignette strengths, and the ProRes bake switch.
///
/// The values only travel with the next capture, so dragging a slider never
/// reconfigures the running capture session.
class FilmLookSection extends StatelessWidget {
  final CinemaCameraState state;
  final CinemaCameraNotifier notifier;
  final bool haptics;

  const FilmLookSection({
    super.key,
    required this.state,
    required this.notifier,
    required this.haptics,
  });

  @override
  Widget build(BuildContext context) {
    final look = state.filmLook;
    final tone = state.selectedTone;

    void apply(FilmLook next) {
      if (haptics) HapticFeedback.selectionClick();
      notifier.setFilmLook(next);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'FILM EMULATION',
          style: TextStyle(
            color: Colors.white54,
            fontSize: 11,
            fontWeight: FontWeight.w700,
            letterSpacing: 1.0,
          ),
        ),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
          decoration: BoxDecoration(
            color: const Color(0xFF1E1E22),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          tone.isLutTone
                              ? 'LUT: ${tone.name}'
                              : 'Tone: ${tone.name}',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          tone.isLutTone
                              ? (AppStrings.of(context).isId
                                  ? 'LUT 3D asli dipakai saat simpan. Pratinjau memakai pendekatan matriks warna.'
                                  : 'Native 3D LUT is used on capture. Live fallback uses color matrix preview.')
                              : (AppStrings.of(context).isId
                                  ? 'Efek berikut dirender ke foto & video.'
                                  : 'These optical effects render into photos & video.'),
                          style: const TextStyle(
                            color: Colors.white54,
                            fontSize: 11,
                            height: 1.35,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.amber,
                      side: const BorderSide(color: Colors.amber),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () => _importLut(context),
                    child: Text(
                      AppStrings.of(context).importCube,
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              if (!tone.isLutTone && !tone.isCustom) ...[
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  activeThumbColor: Colors.amber,
                  title: Text(
                    AppStrings.of(context).stockEffects,
                    style: const TextStyle(color: Colors.white, fontSize: 13),
                  ),
                  subtitle: Text(
                    look.useStockEffects
                        ? (AppStrings.of(context).isId
                            ? 'Aktif: memakai halation, bloom & grain asli milik ${tone.name}.'
                            : 'Active: authentic halation, bloom & grain from ${tone.name}.')
                        : (AppStrings.of(context).isId
                            ? 'Manual: halation, bloom & grain mengikuti slider di bawah.'
                            : 'Manual: halation, bloom & grain follow sliders below.'),
                    style: const TextStyle(color: Colors.white54, fontSize: 11),
                  ),
                  value: look.useStockEffects,
                  onChanged: (value) =>
                      apply(look.copyWith(useStockEffects: value)),
                ),
                const SizedBox(height: 4),
              ],
              _FilmSlider(
                label: AppStrings.of(context).deepShadow,
                value: look.shadowDepth,
                onChanged: (value) => apply(look.copyWith(shadowDepth: value)),
              ),
              _FilmSlider(
                label: AppStrings.of(context).acutance,
                value: look.acutance,
                onChanged: (value) => apply(look.copyWith(acutance: value)),
              ),
              if (!look.useStockEffects || tone.isLutTone || tone.isCustom) ...[
                _FilmSlider(
                  label: 'GRAIN',
                  value: look.grain,
                  onChanged: (value) => apply(
                    look.copyWith(grain: value, useStockEffects: false),
                  ),
                ),
                _FilmSlider(
                  label: 'UKURAN GRAIN',
                  value: look.grainSize,
                  onChanged: (value) => apply(
                    look.copyWith(grainSize: value, useStockEffects: false),
                  ),
                ),
                _FilmSlider(
                  label: 'HALATION',
                  value: look.halation,
                  onChanged: (value) => apply(
                    look.copyWith(halation: value, useStockEffects: false),
                  ),
                ),
                _FilmSlider(
                  label: 'BLOOM',
                  value: look.bloom,
                  onChanged: (value) => apply(
                    look.copyWith(bloom: value, useStockEffects: false),
                  ),
                ),
                _FilmSlider(
                  label: 'VIGNETTE',
                  value: look.vignette,
                  onChanged: (value) => apply(
                    look.copyWith(vignette: value, useStockEffects: false),
                  ),
                ),
              ],
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  style: TextButton.styleFrom(
                    foregroundColor: Colors.white54,
                    minimumSize: Size.zero,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () => apply(const FilmLook()),
                  child: const Text(
                    'RESET EFEK',
                    style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700),
                  ),
                ),
              ),
              const Divider(height: 12, color: Colors.white12),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                activeThumbColor: Colors.amber,
                title: Text(
                  AppStrings.of(context).processZero,
                  style: const TextStyle(color: Colors.white, fontSize: 13),
                ),
                subtitle: Text(
                  AppStrings.of(context).processZeroSub,
                  style: const TextStyle(color: Colors.white54, fontSize: 11),
                ),
                value: state.processZeroEnabled,
                onChanged: (value) {
                  if (haptics) HapticFeedback.selectionClick();
                  notifier.setProcessZeroEnabled(value);
                },
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                activeThumbColor: Colors.amber,
                title: Text(
                  AppStrings.of(context).hlMetering,
                  style: const TextStyle(color: Colors.white, fontSize: 13),
                ),
                subtitle: Text(
                  AppStrings.of(context).hlMeteringSub,
                  style: const TextStyle(color: Colors.white54, fontSize: 11),
                ),
                value: state.highlightMeteringEnabled,
                onChanged: (value) {
                  if (haptics) HapticFeedback.selectionClick();
                  notifier.setHighlightMeteringEnabled(value);
                },
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                activeThumbColor: Colors.amber,
                title: Text(
                  AppStrings.of(context).trueCrop,
                  style: const TextStyle(color: Colors.white, fontSize: 13),
                ),
                subtitle: Text(
                  AppStrings.of(context).trueCropSub,
                  style: const TextStyle(color: Colors.white54, fontSize: 11),
                ),
                value: state.anamorphicCrop,
                onChanged: state.isRecordingVideo
                    ? null
                    : (value) {
                        if (haptics) HapticFeedback.selectionClick();
                        notifier.setAnamorphicCrop(value);
                      },
              ),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            AppStrings.of(context).desqueeze,
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 0.6,
                            ),
                          ),
                        ),
                        for (final factor in const <double>[1.0, 1.33, 1.55])
                          Padding(
                            padding: const EdgeInsets.only(left: 6),
                            child: ChoiceChip(
                              label: Text(
                                factor == 1.0 ? AppStrings.of(context).off : '${factor}×',
                                style: const TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              selected:
                                  (state.anamorphicDesqueeze - factor).abs() <
                                      0.02,
                              selectedColor: Colors.amber,
                              backgroundColor: AppTheme.cardDark,
                              labelStyle: TextStyle(
                                color: (state.anamorphicDesqueeze - factor)
                                            .abs() <
                                        0.02
                                    ? Colors.black
                                    : Colors.white70,
                              ),
                              onSelected: state.isRecordingVideo
                                  ? null
                                  : (_) {
                                      if (haptics) {
                                        HapticFeedback.selectionClick();
                                      }
                                      notifier.setAnamorphicDesqueeze(factor);
                                    },
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      state.anamorphicDesqueeze > 1.02
                          ? AppStrings.of(context)
                              .anamorphicHintActive(state.anamorphicDesqueeze)
                          : AppStrings.of(context).anamorphicHintIdle,
                      style: TextStyle(
                        color: state.anamorphicDesqueeze > 1.02
                            ? Colors.amber
                            : Colors.white54,
                        fontSize: 10.5,
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 12, color: Colors.white12),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                activeThumbColor: Colors.amber,
                title: Text(
                  AppStrings.of(context).proResBakeTitle,
                  style: const TextStyle(color: Colors.white, fontSize: 14),
                ),
                subtitle: Text(
                  AppStrings.of(context).proResBakeSub,
                  style: const TextStyle(color: Colors.white54, fontSize: 11),
                ),
                value: state.bakeLookIntoProRes,
                onChanged: state.proResEnabled
                    ? (value) {
                        if (haptics) HapticFeedback.selectionClick();
                        notifier.setBakeLookIntoProRes(value);
                      }
                    : null,
              ),
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                  AppStrings.of(context).previewFxHint,
                  style: const TextStyle(
                    color: Colors.white38,
                    fontSize: 10,
                    height: 1.35,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Future<void> _importLut(BuildContext context) async {
    final s = AppStrings.of(context);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final count = await notifier.importCubeLuts();
      if (count == 0) {
        messenger.showSnackBar(
          SnackBar(content: Text(s.noCubeLutsFound)),
        );
        return;
      }
      if (haptics) HapticFeedback.mediumImpact();
      messenger.showSnackBar(
        SnackBar(content: Text(s.lutImportedCount(count))),
      );
    } catch (error) {
      messenger.showSnackBar(
        SnackBar(content: Text(s.lutImportFailed(error))),
      );
    }
  }
}

class _FilmSlider extends StatelessWidget {
  final String label;
  final double value;
  final ValueChanged<double> onChanged;

  const _FilmSlider({
    required this.label,
    required this.value,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              label,
              style: const TextStyle(
                color: Colors.white70,
                fontSize: 10,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.8,
              ),
            ),
            const Spacer(),
            Text(
              '${(value.clamp(0.0, 1.0) * 100).round()}%',
              style: const TextStyle(
                color: Colors.amber,
                fontSize: 10,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
        SizedBox(
          height: 28,
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 2,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
            ),
            child: Slider(
              value: value.clamp(0.0, 1.0),
              activeColor: Colors.amber,
              inactiveColor: Colors.white24,
              onChanged: onChanged,
            ),
          ),
        ),
      ],
    );
  }
}
