// lib/core/licensing/license_activation_sheet.dart

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../constants/app_constants.dart';
import '../l10n/app_strings.dart';
import '../theme/app_theme.dart';
import 'license_service.dart';

const MethodChannel _externalUrlChannel =
    MethodChannel(AppConstants.videoGraderChannel);

/// Opens an external HTTPS link natively via iOS Safari (with Clipboard
/// fallback so it never silently fails on any platform).
Future<bool> openCineLensStoreUrl(BuildContext context) async {
  try {
    final opened = await _externalUrlChannel.invokeMethod<bool>(
      'openExternalUrl',
      <String, dynamic>{'url': LicenseVerifier.lynkStoreUrl},
    );
    if (opened == true) return true;
  } catch (_) {}
  await Clipboard.setData(
    const ClipboardData(text: LicenseVerifier.lynkStoreUrl),
  );
  if (context.mounted) {
    final isId = AppStrings.of(context).isId;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            isId
                ? 'Link ${LicenseVerifier.lynkStoreUrl} disalin ke Clipboard — buka di Safari.'
                : 'Copied ${LicenseVerifier.lynkStoreUrl} — paste in Safari.',
            style: const TextStyle(fontSize: 12),
          ),
          backgroundColor: AppTheme.cardDark,
          behavior: SnackBarBehavior.floating,
        ),
      );
  }
  return false;
}

/// Shows the CineLens Crowdfunding Founder Pass & Offline License Key sheet.
Future<bool?> showLicenseActivationSheet(
  BuildContext context, {
  String? featureName,
}) {
  return showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    backgroundColor: AppTheme.surfaceDark,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
    ),
    builder: (_) => _LicenseActivationSheet(featureName: featureName),
  );
}

class _LicenseActivationSheet extends ConsumerStatefulWidget {
  final String? featureName;

  const _LicenseActivationSheet({this.featureName});

  @override
  ConsumerState<_LicenseActivationSheet> createState() =>
      _LicenseActivationSheetState();
}

class _LicenseActivationSheetState
    extends ConsumerState<_LicenseActivationSheet> {
  final TextEditingController _keyCtrl = TextEditingController();
  final TextEditingController _nameCtrl = TextEditingController();
  String? _error;
  bool _submitting = false;

  @override
  void dispose() {
    _keyCtrl.dispose();
    _nameCtrl.dispose();
    super.dispose();
  }

  Future<void> _pasteKey() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted) return;
    final text = data?.text?.trim();
    if (text != null && text.isNotEmpty) {
      setState(() {
        _keyCtrl.text = LicenseVerifier.normalize(text);
        _error = null;
      });
    }
  }

  Future<void> _submitKey() async {
    if (_submitting) return;
    final raw = _keyCtrl.text.trim();
    final isId = AppStrings.of(context).isId;
    if (raw.isEmpty) {
      setState(() {
        _error = isId
            ? 'Masukkan License Key terlebih dahulu.'
            : 'Please enter a License Key first.';
      });
      return;
    }

    setState(() {
      _submitting = true;
      _error = null;
    });

    final tier = await ref.read(licenseProvider.notifier).activate(
          raw,
          holderName: _nameCtrl.text,
        );
    if (!mounted) return;

    if (tier == null) {
      HapticFeedback.heavyImpact();
      setState(() {
        _submitting = false;
        _error = isId
            ? 'License Key tidak valid. Periksa huruf & angka (format: CINE-FNDR-XXXX-XXXX-XXXX).'
            : 'Invalid License Key. Check the format (CINE-FNDR-XXXX-XXXX-XXXX).';
      });
      return;
    }

    HapticFeedback.heavyImpact();
    final messenger = ScaffoldMessenger.of(context);
    Navigator.of(context).pop(true);
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            isId
                ? '${tier.badgeLabel} aktif! Semua 33 Film Stock & fitur PRO terbuka permanen.'
                : '${tier.badgeLabel} unlocked! All 33 Film Stocks & PRO tools are now active.',
            style: const TextStyle(fontSize: 12),
          ),
          backgroundColor: AppTheme.cardDark,
          behavior: SnackBarBehavior.floating,
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context);
    final isId = s.isId;
    final license = ref.watch(licenseProvider);
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.88,
        ),
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(18, 12, 18, 22 + bottomInset),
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
              const SizedBox(height: 14),
              Row(
                children: [
                  Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: AppTheme.cinemaAmber.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(11),
                      border: Border.all(
                        color: AppTheme.cinemaAmber.withValues(alpha: 0.6),
                      ),
                    ),
                    child: Icon(
                      license.isPro
                          ? CupertinoIcons.checkmark_seal_fill
                          : Icons.workspace_premium_rounded,
                      color: AppTheme.cinemaAmber,
                      size: 20,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          license.isPro
                              ? license.tier.badgeLabel
                              : 'CINELENS PRO · FOUNDER PASS',
                          style: const TextStyle(
                            color: AppTheme.cinemaAmber,
                            fontSize: 13,
                            fontWeight: FontWeight.w900,
                            letterSpacing: 0.8,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          license.isPro
                              ? (isId
                                  ? 'Semua fitur PRO & 33 Film Stock aktif permanen'
                                  : 'All PRO tools & 33 Film Stocks unlocked')
                              : (isId
                                  ? 'Dukung CineLens masuk resmi ke App Store'
                                  : 'Support CineLens launch on Apple App Store'),
                          style: const TextStyle(
                            color: AppTheme.textSecondary,
                            fontSize: 11,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: const Icon(
                      Icons.close_rounded,
                      color: Colors.white54,
                      size: 20,
                    ),
                    onPressed: () => Navigator.of(context).pop(false),
                  ),
                ],
              ),
              if (widget.featureName != null && !license.isPro) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: AppTheme.cinemaAmber.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: AppTheme.cinemaAmber.withValues(alpha: 0.35),
                    ),
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.lock_open_rounded,
                        color: AppTheme.cinemaAmber,
                        size: 15,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          isId
                              ? 'Fitur "${widget.featureName}" termasuk dalam CineLens PRO / Founder Pass.'
                              : '"${widget.featureName}" is part of CineLens PRO / Founder Pass.',
                          style: const TextStyle(
                            color: AppTheme.textPrimary,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 14),
              if (license.isPro) ...[
                _buildActiveLicenseCard(license, isId),
              ] else ...[
                _buildCrowdfundingCard(isId),
                const SizedBox(height: 16),
                _buildActivationForm(isId),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildActiveLicenseCard(LicenseState license, bool isId) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppTheme.cardDark,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: AppTheme.cinemaAmber.withValues(alpha: 0.55),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(
                CupertinoIcons.checkmark_seal_fill,
                color: AppTheme.cinemaAmber,
                size: 18,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  license.holderName != null && license.holderName!.isNotEmpty
                      ? '${license.tier.badgeLabel} · ${license.holderName}'
                      : license.tier.badgeLabel,
                  style: const TextStyle(
                    color: AppTheme.textPrimary,
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ],
          ),
          if (license.licenseKey != null) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: AppTheme.backgroundBlack,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: AppTheme.hairline),
              ),
              child: Text(
                license.licenseKey!,
                style: AppTheme.monoStyle(
                  color: AppTheme.cinemaAmber,
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
          const SizedBox(height: 12),
          Text(
            isId
                ? 'Terima kasih sudah menjadi bagian dari Founder CineLens! Lisensi Anda aktif permanen & bebas digunakan secara offline.'
                : 'Thank you for supporting CineLens! Your license is permanently active offline.',
            style: const TextStyle(
              color: AppTheme.textSecondary,
              fontSize: 11.5,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => openCineLensStoreUrl(context),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppTheme.cinemaAmber,
                    side: BorderSide(
                      color: AppTheme.cinemaAmber.withValues(alpha: 0.55),
                    ),
                  ),
                  icon: const Icon(Icons.open_in_new_rounded, size: 15),
                  label: Text(
                    isId ? 'Paket LUT & Update' : 'LUT Packs & Updates',
                    style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              TextButton(
                onPressed: () async {
                  await ref.read(licenseProvider.notifier).deactivate();
                },
                child: Text(
                  isId ? 'Lepas Key' : 'Remove',
                  style: const TextStyle(
                    color: Colors.white54,
                    fontSize: 11,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildCrowdfundingCard(bool isId) {
    final perks = isId
        ? const [
            'Buka semua 33 Film Stock (Leica, ARRI, Kodak 2383, Fuji Eterna, Tokyo Cool)',
            'Import & Export .cube 3D LUT tak terbatas + Custom Tone Studio',
            'ProRes 422, Apple Log, Process Zero RAW+DNG & 10-Bit Display P3 HEIF',
            'Bonus 33 File .cube LUT Pack (untuk CapCut, VN, Premiere & DaVinci)',
            '100% dana dipakai untuk biaya Apple Developer (App Store) + Lifetime PRO gratis saat rilis resmi!',
          ]
        : const [
            'Unlock all 33 Film Stocks (Leica, ARRI, Kodak 2383, Fuji Eterna, Tokyo Cool)',
            'Unlimited .cube 3D LUT Import/Export + Custom Tone Studio',
            'ProRes 422, Apple Log, Process Zero RAW+DNG & 10-Bit Display P3 HEIF',
            'Bonus 33 Studio .cube LUT Pack (for CapCut, VN, Premiere & DaVinci)',
            '100% funds go to Apple App Store publishing + Free Lifetime PRO on official launch!',
          ];

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppTheme.cardDark,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: AppTheme.cinemaAmber.withValues(alpha: 0.4),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(
                Icons.rocket_launch_rounded,
                color: AppTheme.cinemaAmber,
                size: 16,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  isId
                      ? 'CROWDFUNDING MASUK APP STORE'
                      : 'APP STORE LAUNCH CROWDFUNDING',
                  style: const TextStyle(
                    color: AppTheme.cinemaAmber,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 0.9,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          for (final item in perks)
            Padding(
              padding: const EdgeInsets.only(bottom: 5),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Padding(
                    padding: EdgeInsets.only(top: 2),
                    child: Icon(
                      Icons.check_circle_rounded,
                      color: AppTheme.cinemaAmber,
                      size: 13,
                    ),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      item,
                      style: const TextStyle(
                        color: AppTheme.textPrimary,
                        fontSize: 11.5,
                        height: 1.32,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          const SizedBox(height: 10),
          FilledButton.icon(
            onPressed: () {
              HapticFeedback.mediumImpact();
              openCineLensStoreUrl(context);
            },
            style: FilledButton.styleFrom(
              backgroundColor: AppTheme.cinemaAmber,
              foregroundColor: Colors.black,
              padding: const EdgeInsets.symmetric(vertical: 12),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(11),
              ),
            ),
            icon: const Icon(Icons.shopping_bag_rounded, size: 17),
            label: Text(
              isId
                  ? 'DAPATKAN KEY DI LYNK.ID/WISNU135'
                  : 'GET FOUNDER KEY · LYNK.ID/WISNU135',
              style: const TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w900,
                letterSpacing: 0.6,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildActivationForm(bool isId) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              isId ? 'SUDAH PUNYA LICENSE KEY?' : 'ALREADY HAVE A LICENSE KEY?',
              style: const TextStyle(
                color: AppTheme.textSecondary,
                fontSize: 10.5,
                fontWeight: FontWeight.w800,
                letterSpacing: 0.8,
              ),
            ),
            TextButton.icon(
              onPressed: _pasteKey,
              style: TextButton.styleFrom(
                foregroundColor: AppTheme.cinemaAmber,
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              icon: const Icon(Icons.content_paste_rounded, size: 13),
              label: Text(
                isId ? 'Tempel' : 'Paste',
                style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        TextField(
          controller: _keyCtrl,
          textCapitalization: TextCapitalization.characters,
          textInputAction: TextInputAction.done,
          onSubmitted: (_) => _submitKey(),
          style: AppTheme.monoStyle(
            color: AppTheme.textPrimary,
            fontSize: 13,
            fontWeight: FontWeight.w700,
          ),
          decoration: InputDecoration(
            isDense: true,
            hintText: 'CINE-FNDR-XXXX-XXXX-XXXX',
            hintStyle: AppTheme.monoStyle(
              color: Colors.white24,
              fontSize: 12.5,
            ),
            filled: true,
            fillColor: AppTheme.backgroundBlack,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 12,
            ),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: const BorderSide(color: AppTheme.hairline),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: const BorderSide(color: AppTheme.hairline),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: const BorderSide(color: AppTheme.cinemaAmber),
            ),
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _nameCtrl,
          textInputAction: TextInputAction.done,
          onSubmitted: (_) => _submitKey(),
          style: const TextStyle(
            color: AppTheme.textPrimary,
            fontSize: 12.5,
          ),
          decoration: InputDecoration(
            isDense: true,
            hintText: isId
                ? 'Nama Anda (opsional — tampil di badge Founder)'
                : 'Your name (optional — shown on Founder badge)',
            hintStyle: const TextStyle(
              color: Colors.white30,
              fontSize: 11.5,
            ),
            filled: true,
            fillColor: AppTheme.backgroundBlack,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 10,
            ),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: const BorderSide(color: AppTheme.hairline),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: const BorderSide(color: AppTheme.hairline),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: const BorderSide(color: AppTheme.cinemaAmber),
            ),
          ),
        ),
        if (_error != null) ...[
          const SizedBox(height: 8),
          Text(
            _error!,
            style: const TextStyle(
              color: AppTheme.cinemaRed,
              fontSize: 11,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
        const SizedBox(height: 10),
        OutlinedButton(
          onPressed: _submitting ? null : _submitKey,
          style: OutlinedButton.styleFrom(
            foregroundColor: AppTheme.cinemaAmber,
            side: const BorderSide(color: AppTheme.cinemaAmber, width: 1.2),
            padding: const EdgeInsets.symmetric(vertical: 12),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(11),
            ),
          ),
          child: Text(
            isId ? 'AKTIFKAN LICENSE KEY' : 'ACTIVATE LICENSE KEY',
            style: const TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w800,
              letterSpacing: 0.8,
            ),
          ),
        ),
      ],
    );
  }
}
