// lib/core/l10n/app_strings.dart

import 'package:flutter/widgets.dart';

/// Clean, zero-clutter localization that automatically follows the iPhone's
/// system language (`id` for Bahasa Indonesia, `en` default/fallback).
///
/// Universal pro camera notations (`ISO`, `WB`, `RAW`, `LOG`, `ProRes`, `LUT`,
/// `EV`, `B&W`, `180°`, `4K · 24`) stay consistent across all locales.
class AppStrings {
  final bool isId;

  const AppStrings._(this.isId);

  static AppStrings of(BuildContext context) {
    final locale = Localizations.maybeLocaleOf(context);
    return AppStrings._(locale?.languageCode.toLowerCase() == 'id');
  }

  /// System locale check for non-BuildContext layers (providers / repositories).
  static bool get isSystemId =>
      WidgetsBinding.instance.platformDispatcher.locale.languageCode
          .toLowerCase() ==
      'id';

  static String tSys(String enText, String idText) =>
      isSystemId ? idText : enText;

  static const AppStrings en = AppStrings._(false);
  static const AppStrings id = AppStrings._(true);

  String _t(String enText, String idText) => isId ? idText : enText;

  // Common actions
  String get save => _t('SAVE', 'SIMPAN');
  String get cancel => _t('Cancel', 'Batal');
  String get delete => _t('Delete', 'Hapus');
  String get reset => _t('Reset', 'Reset');
  String get resetAll => _t('Reset All', 'Reset Semua');
  String get done => _t('Done', 'Selesai');
  String get select => _t('Select', 'Pilih');
  String get selectAll => _t('All', 'Semua');
  String get close => _t('Close', 'Tutup');
  String get retry => _t('Retry', 'Coba Lagi');
  String get importLabel => _t('IMPORT', 'IMPOR');
  String get undo => _t('Undo', 'Urungkan');
  String get redo => _t('Redo', 'Ulangi');
  String get auto => _t('AUTO', 'AUTO');
  String get original => _t('ORIGINAL', 'ASLI');
  String get edited => _t('EDITED', 'EDIT');
  String get holdOriginal => _t('HOLD: ORIGINAL', 'TAHAN: ASLI');
  String get splitCompare => _t('SPLIT', 'SPLIT');
  String get off => _t('OFF', 'MATI');
  String get on => _t('ON', 'AKTIF');
  String get skip => _t('SKIP', 'LEWATI');
  String get start => _t('START', 'MULAI');
  String get openingNote => _t(
        'This intro only plays once when opening CineLens for the first time.',
        'Opening hanya tampil sekali saat pertama kali membuka CineLens.',
      );

  // Camera modes & HUD
  String get photo => _t('PHOTO', 'FOTO');
  String get video => _t('VIDEO', 'VIDEO');
  String get resFps => _t('RES · FPS', 'RES · FPS');
  String get shutter => _t('SHUTTER', 'SHUTTER');
  String get iso => _t('ISO', 'ISO');
  String get wb => _t('WB', 'WB');
  String get focus => _t('FOCUS', 'FOKUS');
  String get mix => _t('MIX', 'MIX');
  String get custom => _t('+ CUSTOM', '+ KUSTOM');
  String get hide => _t('HIDE', 'TUTUP');

  // Pro Control Drawer tabs
  String get tabExposure => _t('EXPOSURE', 'EKSPOSUR');
  String get tabLook => _t('LOOK', 'LOOK');
  String get tabOptics => _t('OPTICS', 'OPTIK');
  String get tabCamera => _t('CAMERA', 'KAMERA');

  // Pro Drawer labels (1-2 words + concise technical sub-labels)
  String get shutterSpeed => _t('SHUTTER SPEED', 'KECEPATAN SHUTTER');
  String get isoSensitivity => _t('ISO SENSITIVITY', 'SENSITIVITAS ISO');
  String get whiteBalance => _t('WHITE BALANCE', 'WHITE BALANCE');
  String get manualFocus => _t('MANUAL FOCUS', 'FOKUS MANUAL');
  String get processZero => _t('PROCESS ZERO', 'PROCESS ZERO');
  String get processZeroSub => _t('12-bit Bayer RAW', 'Bayer RAW 12-bit');
  String get saveDngRaw => _t('SAVE DNG RAW', 'SIMPAN DNG RAW');
  String get saveDngRawSub => _t('Keep raw negative', 'Simpan file DNG');
  String get hlMetering => _t('HL METERING', 'HL METERING');
  String get hlMeteringSub => _t('-0.9 EV · Deep toe', '-0.9 EV · Deep toe');
  String get rule180 => _t('180° RULE', 'ATURAN 180°');
  String get appleLog => _t('APPLE LOG', 'APPLE LOG');
  String get appleLogSub => _t('Rec.709 IDT', 'Rec.709 IDT');
  String get proRes422 => _t('PRORES 422', 'PRORES 422');
  String get proRes422Sub => _t('10-bit Master', 'Master 10-bit');
  String get directLutRec => _t('DIRECT LUT REC', 'REKAM LUT LANGSUNG');
  String get directLutRecSub => _t('Zero-wait HEVC', 'HEVC tanpa tunggu');
  String get liveMetalLut => _t('LIVE METAL LUT', 'PRATINJAU METAL LUT');
  String get liveMetalLutSub => _t('WYSIWYG 3D GPU', '3D GPU WYSIWYG');
  String get stockEffects => _t('STOCK EFFECTS', 'EFEK BAWAAN STOK');
  String get stockEffectsSub => _t('Authentic halation & grain', 'Halation & grain asli');
  String get bakeProRes => _t('BAKE PRORES LUT', 'BAKAR LUT PRORES');
  String get bakeProResSub => _t('Burn look to master', 'Bakar look ke master');
  String get importCube => _t('IMPORT .CUBE', 'IMPOR .CUBE');
  String get deepShadow => _t('DEEP SHADOW', 'DEEP SHADOW');
  String get acutance => _t('ACUTANCE', 'KETAJAMAN');
  String get grain => _t('GRAIN', 'GRAIN');
  String get grainSize => _t('GRAIN SIZE', 'UKURAN GRAIN');
  String get halation => _t('HALATION', 'HALATION');
  String get bloom => _t('BLOOM', 'BLOOM');
  String get vignette => _t('VIGNETTE', 'VIGNETTE');

  // Optics & Vintage Frame Ratios
  String get frameFormat => _t('FRAME FORMAT', 'FORMAT FRAME');
  String get trueCrop => _t('TRUE CROP', 'CROP ASLI');
  String get trueCropSub => _t('No black bars', 'Tanpa bar hitam');
  String get desqueeze => _t('DESQUEEZE', 'DESQUEEZE');
  String get grid => _t('GRID', 'GRID');
  String get resolution => _t('RESOLUTION', 'RESOLUSI');
  String get frameRate => _t('FRAME RATE', 'FRAME RATE');

  // DOP Monitoring Overlays (Tahap 2)
  String get dopMonitors => _t('DOP MONITORS', 'MONITOR DOP');
  String get focusPeaking => _t('PEAKING', 'PEAKING');
  String get zebraStripes => _t('ZEBRA 95', 'ZEBRA 95');
  String get falseColor => _t('FALSE COLOR', 'FALSE COLOR');
  String get horizonLevel => _t('HORIZON', 'HORIZON');
  String get audioMeter => _t('AUDIO dB', 'AUDIO dB');
  String get liveScope => _t('LIVE SCOPE', 'SCOPE');
  String get haptics => _t('HAPTICS', 'HAPTIK');
  String get presetLibrary => _t('PRESETS', 'PRESET');
  String get aboutApp => _t('ABOUT', 'TENTANG');

  // Gallery
  String get gallery => _t('GALLERY', 'GALERI');
  String get allMedia => _t('ALL', 'SEMUA');
  String get importedMedia => _t('IMPORTED', 'IMPOR');
  String get emptyGalleryTitle => _t('No Media Yet', 'Belum Ada Media');
  String get emptyGallerySub => _t(
        'Capture with CineLens or import from Apple Photos.',
        'Ambil foto/video atau impor dari Apple Photos.',
      );
  String selectedCount(int count) =>
      isId ? '$count dipilih' : '$count selected';
  String deleteItemsTitle(int count) =>
      isId ? 'Hapus $count item?' : 'Delete $count items?';
  String deleteItemsBody(int count) => isId
      ? '$count foto/video akan dihapus permanen dari galeri CineLens.'
      : '$count items will be permanently removed from the CineLens gallery.';
  String savedToPhotosCount(int count) => isId
      ? '$count item disimpan ke Apple Photos.'
      : '$count items saved to Apple Photos.';
  String deletedCount(int count) =>
      isId ? '$count item dihapus.' : '$count items deleted.';
  String get editMedia => _t('Edit', 'Edit');
  String get saveToPhotos => _t('Save to Apple Photos', 'Simpan ke Apple Photos');
  String get deleteFromGallery => _t('Delete', 'Hapus');

  // Photo & Video Editor
  String get editPhoto => _t('EDIT PHOTO', 'EDIT FOTO');
  String get editVideo => _t('EDIT VIDEO', 'EDIT VIDEO');
  String get tabLight => _t('Light', 'Cahaya');
  String get tabCurve => _t('Curve', 'Kurva');
  String get tabColor => _t('Color', 'Warna');
  String get tabMix => _t('Mix', 'Campur');
  String get tabGrade => _t('Grade', 'Grade');
  String get tabFilm => _t('Film', 'Film');
  String get tabFx => _t('FX', 'Efek');
  String get tabDetail => _t('Detail', 'Detail');
  String get tabBlur => _t('Blur', 'Blur');
  String get tabMask => _t('Mask', 'Mask');
  String get tabCrop => _t('Crop', 'Crop');

  String get inputLogProfile => _t('INPUT LOG PROFILE', 'PROFIL LOG INPUT');
  String get matchReference => _t('MATCH REF', 'MATCH REF');
  String get colorMatched => _t('Color matched to reference.', 'Warna dicocokkan ke referensi.');
  String get pickReferenceTitle => _t('Pick Reference Photo', 'Pilih Foto Referensi');
  String get noReferencePhotos => _t('No photos available in gallery.', 'Belum ada foto di galeri.');
  String get wheelsMode => _t('WHEELS', 'WHEELS');
  String get cdlMode => _t('ASC CDL', 'ASC CDL');
  String get normalizeAudio => _t('Normalize Audio (-14 LUFS)', 'Normalisasi Audio (-14 LUFS)');
  String get videoTrim => _t('VIDEO TRIM', 'POTONG VIDEO');
  String get copySettings => _t('Copy Settings', 'Salin Setelan');
  String get pasteSettings => _t('Paste Settings', 'Tempel Setelan');
  String get savePreset => _t('Save as Preset...', 'Simpan Preset...');
  String get cycleScope => _t('Switch Scope', 'Ganti Scope');
  String get toggleSplit => _t('Split Compare', 'Split Banding');
  String get saveToGalleryOnly => _t('CineLens Gallery', 'Galeri CineLens');
  String get saveToGalleryAndPhotos =>
      _t('CineLens + Apple Photos', 'Galeri + Apple Photos');
  String get renderingPhoto => _t('Rendering photo...', 'Merender foto...');
  String get renderingVideo => _t('Rendering video...', 'Merender video...');

  // v2.3.0 Output Engine, Hardware, AI Mask, Borders & About
  String get heif10Bit => _t('10-BIT P3 HEIF', 'HEIF 10-BIT P3');
  String get heif10BitSub => _t('Wide color master', 'Master warna lebar');
  String get nightStack => _t('NIGHT STACK', 'NIGHT STACK');
  String get nightStackSub => _t('3× Bayer RAW fusion', 'Fusi 3× Bayer RAW');
  String get filmicRollOff => _t('FILMIC ROLL-OFF', 'ROLL-OFF FILMIK');
  String get colorDensity => _t('Color Density', 'Densitas Film');
  String get skinProtect => _t('Skin Protection', 'Pelindung Kulit');
  String get volumeShutter => _t('VOLUME SHUTTER', 'SHUTTER VOLUME');
  String get volumeShutterSub => _t('Buttons & BT remote', 'Tombol & remote BT');
  String get selfTimer => _t('TIMER', 'TIMER');
  String get audioInput => _t('MIC INPUT', 'INPUT MIKROFON');
  String get subjectAi => _t('+ SUBJECT AI', '+ SUBJEK AI');
  String get skyBgAi => _t('+ SKY / BG AI', '+ LANGIT / BG AI');
  String get generatingMask => _t('Detecting subject...', 'Mendeteksi subjek...');
  String get exportCubeLut => _t('Export .cube LUT', 'Ekspor LUT .cube');
  String get useLutInCamera => _t('Add to Camera LUTs', 'Tambah ke LUT Kamera');
  String get shareCubeFile => _t('Share .cube File', 'Bagikan File .cube');
  String get lutAddedToCamera => _t('3D LUT added to Camera!', 'LUT 3D masuk ke Kamera!');
  String get frameBorder => _t('FRAME & STAMP', 'BINGKAI & TANGGAL');
  String get exifCaption => _t('EXIF Caption', 'Keterangan EXIF');
  String get dateStamp => _t("Date Stamp ('YY MM DD)", "Cap Tanggal ('YY MM DD)");
  String get batchEdit => _t('Batch Edit', 'Edit Massal');
  String get applyClipboard => _t('Paste Copied Edit', 'Tempel Edit Tersalin');
  String batchRendering(int done, int total) =>
      isId ? 'Memproses $done / $total...' : 'Processing $done / $total...';
  String batchDone(int count) =>
      isId ? '$count item selesai diedit.' : '$count items processed.';
  String get mediaInfo => _t('MEDIA SPECS', 'INFO TEKNIS');
  String get changelogBtn => _t('View Changelog', 'Lihat Riwayat Versi');
  String get changelogTitle => _t('VERSION HISTORY', 'RIWAYAT VERSI');
  String get supportTitle => _t('SUPPORT & FEEDBACK', 'DUKUNGAN & MASUKAN');
  String get copyEmail => _t('Copy Email', 'Salin Email');
  String get sendFeedback => _t('Send Feedback', 'Kirim Masukan');
  String get emailCopied => _t('Email copied', 'Email disalin');

  // v2.4.0 48MP ProRAW, Portrait Photo & Cinematic Video Rack Focus
  String get portrait => _t('PORTRAIT', 'POTRET');
  String get cinematic => _t('CINEMATIC', 'SINEMATIK');
  String get hiRes48MP => _t('48MP HI-RES', '48MP PENUH');
  String get hiRes48MPSub => _t('Quad-Bayer / ProRAW', 'Sensor penuh 48MP');
  String get aperture => _t('DEPTH', 'BUKAAN');
  String get rackSubject => _t('SUBJECT', 'SUBJEK');
  String get rackBackground => _t('BG RACK', 'FOKUS BG');

  // v3.15.0 Full Locale Consistency across HUD, Sheets, Presets & Editor
  String get photoTimer => _t('TIMER', 'TIMER');
  String get processing => _t('Processing...', 'Memproses...');
  String get processing24fps => _t('Processing 24fps video...', 'Memproses video 24fps...');
  String get watermarkDisabled => _t('Watermark frame turned off.', 'Watermark frame dimatikan.');
  String get desqueezeDisabled =>
      _t('Desqueeze turned off (1.0×) — normal lens ratio restored.', 'Desqueeze dimatikan (1.0×) — rasio lensa kembali normal.');
  String get signatureSaved =>
      _t('Signature saved for Photo & Video.', 'Signature disimpan untuk Foto & Video.');
  String get dateStampSub => _t(
        "Auto-stamp 'YY MM DD + Device & EXIF on Photo & Video",
        "Auto-stamp 'YY MM DD + Device & EXIF untuk Foto & Video",
      );
  String recordingZoomRange(int baseMm) => isId
      ? 'Merekam aktif dari ${baseMm}mm — zoom lancar ke atas. Mulai di 13mm (0.5×) untuk rentang penuh.'
      : 'Recording locked on ${baseMm}mm sensor — zoom in smoothly or start on 13mm (0.5×) for full range.';
  String get tuningDeckLabel => _t('TUNING', 'ATUR');

  // LUT / Preset Import & Export
  String get noCubeLutsFound => _t('No .cube 3D LUT files selected.', 'Tidak ada file LUT .cube yang dipilih.');
  String lutImportedCount(int count) => isId
      ? '$count LUT .cube diimpor & langsung aktif.'
      : '$count .cube LUT imported & activated.';
  String lutImportFailed(Object err) =>
      isId ? 'Gagal mengimpor .cube: $err' : 'Failed to import .cube: $err';
  String get proResBakeTitle => _t('Bake Look into ProRes', 'Sertakan Look di ProRes');
  String get proResBakeSub => _t(
        'ProRes 422 master is re-encoded with tone & FX baked. Off keeps flat master for manual grading.',
        'Master ProRes 422 direkam dengan tone + efek dibakar. Nonaktif menjaga master tetap flat.',
      );
  String get previewFxHint => _t(
        'Live preview renders tone, grain & vignette. Halation & bloom render into final captures.',
        'Pratinjau menampilkan tone, grain, dan vignette. Halation & bloom dirender penuh saat simpan.',
      );
  String get anamorphicHintIdle => _t(
        'Only for clip-on Anamorphic lenses (Moment/Sandmarc). Keep OFF for regular iPhone lenses.',
        'Khusus lensa fisik clip-on Anamorphic (Moment/Sandmarc). Biarkan OFF untuk lensa iPhone normal.',
      );
  String anamorphicHintActive(double factor) => isId
      ? '⚠ Aktif (${factor}×) — khusus lensa fisik clip-on Anamorphic. Matikan ke OFF untuk lensa iPhone biasa.'
      : '⚠ Active (${factor}×) — clip-on Anamorphic lenses only. Switch OFF for standard iPhone lenses.';
  String get noCustomPresetsYet => _t(
        'No custom presets yet.\nCreate one via "+ CUSTOM" or share the active tone:',
        'Belum ada preset kustom.\nBuat lewat "+ KUSTOM" atau bagikan tone yang aktif:',
      );
  String shareActiveTone(String name) =>
      isId ? 'Bagikan Tone Aktif ($name)' : 'Share Active Tone ($name)';
  String get copyJson => _t('Copy JSON', 'Salin JSON');
  String get pickJsonFile => _t('Choose .JSON File (Files / iCloud)', 'Pilih File .JSON (Files / iCloud)');
  String get importApplyJson => _t('Import & Apply JSON', 'Impor & Terapkan JSON');
  String get customPresetCreatedPackaged => _t(
        'All custom presets packaged into .json.',
        'Semua preset kustom berhasil dikemas ke .json.',
      );
  String jsonSharedReady(String name) =>
      isId ? 'File "$name.json" siap dibagikan.' : 'File "$name.json" ready to share.';
  String jsonCopied(String name) =>
      isId ? 'JSON "$name" disalin ke Clipboard.' : 'Copied "$name" JSON to Clipboard.';
  String presetsImportedApplied(int count) => isId
      ? '$count preset sinematik berhasil diimpor & diterapkan!'
      : '$count cinematic presets imported & applied!';
  String get pasteJsonFirst => _t(
        'Paste preset JSON code first.',
        'Tempelkan kode JSON preset terlebih dahulu.',
      );
  String exportPresetFailed(Object e) =>
      isId ? 'Gagal mengekspor preset: $e' : 'Failed to export preset: $e';
  String importJsonFailed(Object e) =>
      isId ? 'Gagal mengimpor file JSON: $e' : 'Failed to import JSON file: $e';
  String processJsonFailed(Object e) =>
      isId ? 'Gagal memproses JSON: $e' : 'Failed to parse JSON: $e';

  // Custom Tone Editor
  String get customToneTitle => _t('CUSTOM TONE STUDIO', 'STUDIO TONE KUSTOM');
  String get customToneNameHint => _t('Tone Name (e.g. TOKYO NIGHT)', 'Nama Tone (mis. TOKYO NIGHT)');
  String get saveTonePreset => _t('Save Tone Preset', 'Simpan Preset Tone');

  // Photo / Video Editor
  String autoToneFailed(String msg) =>
      isId ? 'Auto Tone gagal: $msg' : 'Auto Tone failed: $msg';
  String get copiedSavedSettings => _t('Saved edit settings copied.', 'Setelan edit tersimpan disalin.');
  String get copiedSettingsMsg => _t('Edit settings copied.', 'Setelan edit disalin.');
  String get noCopiedSettingsMsg => _t('No copied edit settings yet.', 'Belum ada setelan edit disalin.');
  String get pastedSettingsMsg => _t('Edit settings pasted.', 'Setelan edit ditempel.');
  String renderFailedOrCancelled(bool cancelled, String msg) => cancelled
      ? _t('Video render cancelled.', 'Render video dibatalkan.')
      : (isId ? 'Ekspor gagal: $msg' : 'Export failed: $msg');
  String get mediaOpenFailed => _t('Unable to open media.', 'Media tidak dapat dibuka.');
  String previewRenderFailed(String err) =>
      isId ? 'Pratinjau gagal: $err' : 'Preview failed: $err';
  String grabFrameFailed(String err) =>
      isId ? 'Gagal ambil frame: $err' : 'Failed to grab frame: $err';
  String get sliderDoubleTapHint =>
      _t('Double-tap a slider name to reset', 'Ketuk 2× nama slider untuk reset cepat');
  String get curveEditHint => _t(
        'Tap curve to add · drag to shape · double-tap point to remove',
        'Ketuk garis untuk tambah · geser untuk bentuk · ketuk 2× titik untuk hapus',
      );
  String get wheelTintHint => _t(
        'Drag inside wheel to tint · double-tap wheel to reset',
        'Geser lingkaran untuk tint warna · ketuk 2× roda untuk reset',
      );
  String bakedToneWarning(String toneName) => isId
      ? 'Tone $toneName sudah menempel di file ini. Pilih Standard bila tidak ingin menumpuk dua tone.'
      : 'Tone $toneName is already baked into this file. Keep Standard to avoid stacking two tones.';
  String get stockFilmFxHint => _t(
        'Authentic grain, halation, bloom & vignette from the tone. Turn off for manual tuning.',
        'Grain, halation, bloom, dan vignette asli dari tone. Matikan untuk mengatur manual.',
      );
  String get manualFilmFxSection => _t('MANUAL FILM EFFECTS', 'EFEK FILM MANUAL');
  String get blurFocusPointHint => _t(
        'Tap or drag yellow marker on photo to move focus center.',
        'Ketuk / geser titik kuning di foto untuk pindah area fokus.',
      );
  String get maskBrushDragHint => _t(
        'Drag control handles directly on the photo after choosing a mask.',
        'Geser titik kontrol langsung di atas foto setelah memilih mask.',
      );
  String get opticalLensSection => _t('OPTICAL LENS', 'OPTIK LENSA');
  String get removeLensVignette => _t('Remove Lens Vignette', 'Hapus Vignette Lensa');
  String renderingVideoPercent(int pct) =>
      isId ? 'Merender video... $pct%' : 'Rendering video... $pct%';
  String get saveEditPresetTitle => _t('Save Edit Preset', 'Simpan Preset Edit');
}
