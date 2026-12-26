// lib/features/about/presentation/screens/about_screen.dart

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';

import '../../../../core/l10n/app_strings.dart';
import '../../../../core/licensing/license_activation_sheet.dart';
import '../../../../core/licensing/license_service.dart';
import '../../../../core/theme/app_theme.dart';

class AboutScreen extends ConsumerWidget {
  const AboutScreen({super.key});

  static const String developerName = 'Wisnu Sastra Wijaya';
  static const String supportEmail = 'wisnusastra9@gmail.com';
  static const String appVersion = '3.16.0 PRO';

  void _copyEmail(BuildContext context, AppStrings s) {
    Clipboard.setData(const ClipboardData(text: supportEmail));
    HapticFeedback.mediumImpact();
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            '${s.emailCopied}: $supportEmail',
            style: const TextStyle(fontSize: 12),
          ),
          backgroundColor: AppTheme.cardDark,
          behavior: SnackBarBehavior.floating,
        ),
      );
  }

  void _sendFeedback(AppStrings s) {
    Share.share(
      s.isId
          ? 'Halo $developerName,\n\nMasukan untuk CineLens iOS ($appVersion):\n\n(Tulis pesan Anda)\n\nKontak: $supportEmail'
          : 'Hi $developerName,\n\nFeedback for CineLens iOS ($appVersion):\n\n(Write your message)\n\nContact: $supportEmail',
      subject: 'CineLens iOS $appVersion — Feedback',
    );
  }

  void _showChangelogSheet(BuildContext context, AppStrings s) {
    HapticFeedback.selectionClick();
    final isId = s.isId;

    final releases = <({String version, String tag, List<String> items})>[
      (
        version: 'v3.16.0 PRO',
        tag: isId ? 'TERBARU' : 'LATEST',
        items: isId
            ? const [
                'Preview adaptif dan laporan frame untuk setiap rekaman.',
                '25 fps, shutter 180° dengan Auto ISO, stabilisasi AUTO, dan zoom bertahap saat merekam.',
                'Input 10-bit bila tersedia, profil CineLog di editor, dan ekspor HEVC Main10.',
              ]
            : const [
                'Adaptive preview and per-take frame diagnostics.',
                '25 fps, 180° shutter with Auto ISO, AUTO stabilization and ramped zoom during recording.',
                '10-bit input where supported, CineLog in the editor and HEVC Main10 export.',
              ],
      ),
      (
        version: 'v3.15.4 PRO',
        tag: '4K',
        items: isId
            ? const [
                'Rekaman Video 4K Mulus Tanpa Patah-Patah: menambahkan `kCVPixelBufferMetalCompatibilityKey` langsung pada buffer encoder `AVAssetWriter` (menghapus salinan CPU 33–66 MB per frame), mengganti kunci 1-frame ke antrean elastis 4-frame agar awal rekaman tidak kehilangan frame (`0 drop`), dan memprioritaskan GPU untuk writer 4K saat merekam',
                'Video Bersih Tanpa Bintik / Shimmer: menonaktifkan grain 1-piksel otomatis bawaan preset pada rekaman video (yang sebelumnya merusak efisiensi kompresi 4K menjadi bintik), melembutkan grain manual video ke tekstur film 35mm organik, menurunkan penajaman berlebih di live video, serta menaikkan bitrate ekspor 4K HEVC hingga 44–65 Mbps',
              ]
            : const [
                'Zero-Stutter 4K Video Recording: enabled direct Metal GPU rendering (`kCVPixelBufferMetalCompatibilityKey`) on the `AVAssetWriter` buffer pool (eliminating 33–66 MB/frame CPU staging copies), replaced the 1-frame lock with an elastic 4-frame write queue to prevent startup/mid-take frame drops, and prioritized GPU bandwidth for the 4K writer during recording',
                'Clean Speckle-Free 4K Video: disabled automatic 1-pixel stock noise grain on video (which previously starved 4K compression and caused shimmering speckles), softened manual video grain into organic 35mm emulsion texture, tamed live-video oversharpening, and boosted 4K HEVC export bitrate to 44–65 Mbps',
              ],
      ),
      (
        version: 'v3.15.3 PRO',
        tag: 'EXPORT',
        items: isId
            ? const [
                'Mesin Ekspor Video Galeri Streaming 1-Frame (`AVAssetReader + AVAssetWriter`): mengganti `AVAssetExportSession` yang sebelumnya memicu tumpukan RAM ~2.6 GB di `mediaplaybackd` + `videocodecd` dan macet di ~39% — kini merender 1 frame per siklus dengan backpressure VideoToolbox sehingga anti-crash, anti-macet, dan jauh lebih dingin',
                'Jeda Otomatis Sensor Kamera & Pemutar Video saat di Galeri / Editor: otomatis menghentikan sementara `AVCaptureSession` + membersihkan cache GPU Metal saat membuka Galeri, Pratinjau, dan Editor (menghemat ~850+ MB RAM & mencegah iPhone cepat panas saat merender video)',
              ]
            : const [
                'Low-Memory Streaming Gallery Video Exporter (`AVAssetReader + AVAssetWriter`): replaced `AVAssetExportSession` (which accumulated ~2.6 GB across `mediaplaybackd`/`videocodecd` and stalled around 39% under iOS Jetsam) with a deterministic single-frame streaming Metal pipeline with strict hardware encoder backpressure — faster, cooler, and rock-solid',
                'Automatic Camera & Video Player Suspension in Gallery/Editor: pauses `AVCaptureSession`, releases Metal preview pools, and disposes `AVPlayer` before entering Gallery/Editor to free ~850+ MB of RAM and prevent thermal throttling',
              ],
      ),
      (
        version: 'v3.15.2 PRO',
        tag: 'CINE LOG',
        items: isId
            ? const [
                'Fix Total Video 10-Bit & CINE LOG (`64RGBAHalf` Linear Color Space): memperbaiki bug double-gamma saat menulis buffer 16-bit half-float `hevc10`/`ProRes` sehingga hasil rekam video `CINE LOG` dan 10-bit Main10 kini 1:1 identik datar & akurat dengan foto dan live preview (termasuk saat `HL Metering` aktif)',
                'Fix Foto Zoom Lebih Alami Tanpa Halo Tajam Berlebih: menghapus auto-sharpening `CISharpenLuminance` yang sebelumnya menggandakan ketajaman ISP Apple pada foto zoom, menonaktifkan Deep Fusion over-sharpen saat zoom digital, serta menambahkan crop zoom akurat untuk foto Process Zero RAW',
                'Fix Notifikasi Hapus / Undo Otomatis Hilang: mengganti `SnackBarAction` yang tertahan permanen di Flutter 3.50 dengan tombol inline agar banner `Hapus / Urungkan` otomatis menghilang dalam 3.2 detik dan melayang rapi di atas tombol shutter',
              ]
            : const [
                'Fixed 10-Bit & CINE LOG Video Gamma Parity (`64RGBAHalf` Linear Space): fixed double-gamma encoding when writing 16-bit half-float `hevc10`/`ProRes` buffers so `CINE LOG` and 10-bit videos match still captures and live viewfinder 1:1 even with `HL Metering` enabled',
                'Cleaner Zoomed Photos Without Artificial Halo Crunch: removed forced double-sharpening on HEVC stills, switched zoomed HEVC captures to natural `.speed` prioritization to prevent Deep Fusion foliage halos, and added exact center zoom-crop for Process Zero Bayer RAW captures',
                'Auto-Dismissing Delete / Undo Banners: replaced persistent Material 3 `SnackBarAction` with an inline Undo button positioned cleanly above the shutter ring so banners dismiss automatically after 3.2s',
              ],
      ),
      (
        version: 'v3.15.1 PRO',
        tag: 'CINE LOG',
        items: isId
            ? const [
                'Perbaikan Total Mode CINE LOG (Live Viewfinder + Video 10-Bit + Foto): mengaktifkan `CINE LOG` kini langsung mengubah pratinjau ke kurva datar logaritmik (`10.5%` black floor, roll-off highlight lembut, saturasi `0.68`) sekaligus mengaktifkan rekam `MON LUT` 10-bit agar master tetap flat Log meski Anda memantau dengan LUT kreatif',
                'Hapus Preset Duplikat `CineLens Flat`: membersihkan preset `CineLens Flat` dari daftar LUT karena fungsinya kini digantikan penuh oleh mesin `CINE LOG` 10-bit sejati',
              ]
            : const [
                'Fixed CINE LOG Pipeline (Live Viewfinder + 10-Bit Video + Photo): toggling `CINE LOG` ON now switches the viewfinder immediately into a true flat logarithmic curve (`10.5%` black lift, soft highlight shoulder, `0.68` chroma volume) and switches recording to `MON LUT` 10-bit so captures stay flat Log even when monitoring with a creative LUT',
                'Removed Legacy `CineLens Flat` LUT Preset: replaced cleanly by the real 10-bit `CINE LOG` engine',
              ],
      ),
      (
        version: 'v3.15.0 PRO',
        tag: 'UI PRO',
        items: isId
            ? const [
                'UI Pro Design System Refresh (`ui-ux-pro-max` + `design-system`): area sentuh standar iOS `≥ 44pt` pada kontrol HUD & tombol bawah, token warna OLED & scrim kontras tinggi (`≥ 4.5:1`), feedback tekan halus (`_TactilePress`) di semua tombol aksi, ikon vektor seragam (mengganti ikon emoji timer), aksesibilitas VoiceOver (`Semantics`) & dukungan iOS Reduce Motion, plus tombol lipat sub-bar `MIX %` di dek bawah agar viewfinder makin lega',
                'Konsistensi Bahasa Menyeluruh (EN / ID): menyelaraskan seluruh toast, dialog, label drawer, editor foto/video, dan manajemen preset agar konsisten mengikuti bahasa sistem iPhone tanpa campur bahasa',
              ]
            : const [
                'UI Pro Design System Refresh (`ui-ux-pro-max` + `design-system`): iOS `≥ 44pt` touch targets on HUD & action controls, 3-layer OLED color/spacing/scrim tokens (`≥ 4.5:1` contrast outdoors), uniform tactile press & disabled visuals, vector timer icon replacing emoji, VoiceOver `Semantics` + iOS Reduce Motion compliance, and collapsible `MIX %` tuning sub-tray for a taller viewfinder',
                'Full Locale Consistency (EN / ID): unified every snackbar, dialog, drawer subtitle, photo/video editor hint, preset sheet, and camera warning cleanly to follow iPhone system language without mixed strings',
              ],
      ),
      (
        version: 'v3.14.2 PRO',
        tag: 'ZOOM & UX',
        items: isId
            ? const [
                'Zoom Lensa Aktif Saat Rekam (`24 ↔ 35 ↔ 48 ↔ 77mm`, atau `13 → 77mm` jika mulai dari 0.5×): tombol panjang fokal kini tetap merespons baik ketuk cepat maupun tahan-lama servo zoom ramp di tengah rekaman tanpa menghentikan sensor',
                'Ergonomi Tombol Bawah Lebih Nyaman: posisi baris tombol lensa di viewfinder & dek shutter bawah (`Pause · REC · M · Flip`) dinaikkan agar lebih nyaman dijangkau ibu jari dan aman dari bar gestur bawah iPhone',
              ]
            : const [
                'Live Focal-Length Zoom While Recording (`24 ↔ 35 ↔ 48 ↔ 77mm`, or full `13 → 77mm` when starting on 0.5×): lens pills now stay responsive during active video recording for both tap zoom cuts and long-press smooth servo ramps without session drops',
                'Improved Lower Deck Ergonomics: lifted the viewfinder lens bar and bottom shutter deck (`Pause · REC · M · Flip`) clear of the bottom iOS gesture edge for effortless thumb reach',
              ],
      ),
      (
        version: 'v3.14.1 PRO',
        tag: 'LUT FIX',
        items: isId
            ? const [
                'Perbaikan Presisi LUT & Bayangan Gelap (65³ Master Direct + Preview Metal 16-Bit RGBAh): menghapus pass `33³` shadow shaper yang memicu garis/cat air di bayangan gelap, beralih ke sampling kubus `65³` langsung + `previewContext` `RGBAh`, menyesuaikan eksposur & transisi skin tone `Nocturne 200T` & `Orange & Teal`, memperbaiki `Mix` slider di Live Preview/Video, serta mengurangi panas GPU saat rekam',
                'Tata Letak Viewfinder Anti-Tabrakan: menyusun ulang baris atas HUD (`WARM`/`DROP`, pill `REC`, dan meter audio `dB`) di baris tersendiri di atas chip status (`4:3 OG`, `REC LUT`, `10B`, `65³`) dan memindahkan label bingkai `9:16` ke posisi bersih agar tidak pernah saling menimpa',
              ]
            : const [
                'Smooth Dark-Shadow LUT Pipeline (Direct 65³ Master + 16-Bit RGBAh Live Preview): removed the piecewise `33³` shadow-shaper pass that caused watercolor banding in low-light scenes, switched live Metal preview working format to `RGBAh`, refined `Nocturne 200T` & low-light skin recovery blending, fixed live/video `cubeMix` slider blending, and reduced GPU heat while recording',
                'Zero-Overlap Viewfinder HUD: separated top alerts (`WARM`/`DROP`), centered `REC` pill, and `dB` meter cleanly above the active DOP chips (`4:3 OG`, `REC LUT`, `10B`, `65³`) and repositioned the Open Gate `9:16` guide label clear of top badges',
              ],
      ),
      (
        version: 'v3.14.0 PRO',
        tag: 'PRO 10-BIT',
        items: isId
            ? const [
                'True 16-Bit RGBAh Pipeline + 10-Bit HEVC Main10 + ProRes LT / 422 / HQ + Bitrate Tiers (STD / HIGH 100M / MAX 150M+): rekaman video kini diproses dalam presisi floating-point `RGBAh` ke 10-bit HEVC Main10 & varian ProRes sehingga gradasi langit dan kulit jauh lebih halus tanpa banding, lengkap dengan estimasi sisa menit rekam sesuai bitrate',
                'Upgrade Presisi LUT (65³ Master + 1D Shadow Shaper + 8-Bit Blue-Noise Dither) & CineLog Curve: kubus LUT bawaan naik ke 65³ dengan 1D shadow shaper (~3× detail bayangan gelap) plus 8-bit subtle dither, serta kurva datar `CINE LOG` untuk semua iPhone (termasuk iPhone 14 Pro Max) lengkap dengan monitor LUT aktif (`MON LUT`)',
                'Off-Speed Cinema Slow-Mo (`2.5× 60→24` & `5× 120→24`): rekam langsung pada 60fps atau 120fps dan tulis mulus ke pace 24fps tanpa audio, siap putar slow-motion sinematik seketika',
                'A → B Rack Focus Pull (`0.8s / 1.5s / 2.5s`), Motorized Smooth Zoom Ramp, Gyroflow `.gcsv` 200Hz Sidecar & Audio LPCM 24-Bit Stereo: tandai titik fokus A dan B lalu tarik halus lewat 1 tombol di viewfinder, ramp zoom servo via tahan lama tombol lensa, rekam file `.gcsv` otomatis untuk stabilisasi Gyroflow, dan rekam audio uncompressed 24-bit',
              ]
            : const [
                'True 16-Bit RGBAh Pipeline + 10-Bit HEVC Main10 + ProRes LT / 422 / HQ + Custom Bitrate Tiers: video recording now renders in 16-bit half-float `RGBAh` into true 10-bit HEVC Main10 & ProRes variants for banding-free skies and skin tones, with accurate remaining-minute runtime tracking',
                'LUT Precision Upgrade (65³ Master + 1D Shadow Shaper + 8-Bit Blue-Noise Dither) & Universal CineLog Curve: built-in stocks scale to 65³ with a 1D shadow shaper (~3× finer dark shadow steps) plus subtle 8-bit dither, alongside the flat `CINE LOG` recording curve + live `MON LUT` monitoring on every iPhone',
                'Off-Speed Cinema Slow-Mo (`2.5× 60→24` & `5× 120→24`): capture at hardware 60/120fps and write directly at 24fps silent cinema cadence',
                'A → B Rack Focus Pull (`0.8s / 1.5s / 2.5s`), Motorized Smooth Zoom Ramp, 200Hz Gyroflow `.gcsv` Sidecar & 24-Bit LPCM Stereo Audio: mark A/B focus stops and pull hands-free on the viewfinder, long-press lens pills for servo zoom ramps, bundle `.gcsv` IMU logs on share, and capture uncompressed 24-bit PCM sound',
              ],
      ),
      (
        version: 'v3.13.0 PRO',
        tag: 'OPTICS',
        items: isId
            ? const [
                'Open Gate 4:3 (4032×3024) + Dual Safe-Frame Guide (16:9 & 9:16): rekam seluruh area sensor 4:3 secara penuh (24/30fps) lewat `.inputPriority` lengkap dengan garis bantu simultan 16:9 (YouTube) & 9:16 (Reels/TikTok) yang presisi menempel pada bingkai 4:3 — 1 kali take siap potong horizontal & vertikal tanpa kehilangan resolusi',
                'Blackmagic-Grade DOP Overlays (Zebra Animasi, False Color CIE L*, Focus Peaking 5×5): Zebra stripes diagonal bergerak dengan 3 mode (Highlight Clip 75–95%, Skin Tone +1 Stop 52% IRE, Mid-Grey 40% IRE); False Color perseptual CIE L* standar SMPTE 6-band dengan pilihan Post-LUT vs Pre-LUT (Sensor); Focus Peaking 5×5 Laplacian ber-noise-floor dengan 4 warna (Amber/Red/Green/White) & 3 sensitivitas (Low/Med/High)',
                '4-Level Stabilisasi Video (OFF / STD / CINE / EXT) & Koreksi Distorsi Lensa 0.5×: matikan EIS total saat pakai tripod/gimbal atau pilih Cinematic/Extended untuk handheld halus, plus sakelar `Lens Distortion Fix` khusus meluruskan pinggiran melengkung lensa Ultra-Wide 0.5×',
                'Dimmer LED Torch (10%–100%), Sisa Menit Rekam Live, Badge REC/MON LUT & Thermal/Drop-Frame Guard: atur kecerahan lampu LED sebagai fill light halus lewat slider atau tap pill `LED XX%`, pantau sisa menit rekam (`~XXm`), status `REC LUT` / `MON LUT`, serta peringatan otomatis `WARM / OVERHEAT` dan `DROP X` saat merekam',
              ]
            : const [
                'Open Gate 4:3 (4032×3024) + Dual Safe-Frame Guide (16:9 & 9:16): capture the full 4:3 iPhone sensor readout (24/30fps via `.inputPriority`) with pixel-aligned simultaneous 16:9 (YouTube) & 9:16 (Reels/TikTok) safe-frame guides — shoot once, deliver both horizontal & vertical',
                'Blackmagic-Grade DOP Overlays (Animated Zebra, CIE L* False Color, 5×5 Laplacian Peaking): diagonal marching Zebra with 3 modes (Highlight Clip 75–95%, +1 Stop Skin 52% IRE, Mid-Grey 40% IRE); perceptual CIE L* SMPTE 6-band False Color with Post-LUT vs Pre-LUT (Sensor) switch; 5×5 Laplacian Focus Peaking with 4 colors (Amber/Red/Green/White) & Low/Med/High sensitivity',
                '4-Level Video Stabilization (OFF / STD / CINE / EXT) & 0.5× Geometric Distortion Fix: turn EIS fully OFF for tripod/gimbal work or choose Standard/Cinematic/Extended, plus hardware Ultra-Wide `0.5×` distortion correction toggle',
                'Torch Fill-Light Dimmer (10%–100%), Live Remaining Runtime, REC/MON LUT Badge & Thermal/Drop-Frame Guard: dim the rear LED smoothly as a fill light via slider or tappable `LED XX%` HUD chip, monitor live remaining minutes (`~XXm`), `REC LUT` / `MON LUT` status, and automatic `WARM / OVERHEAT` + `DROP X` recording alerts',
              ],
      ),
      (
        version: 'v3.12.0 PRO',
        tag: 'GALLERY+',
        items: isId
            ? const [
                'Hapus Cepat + Urungkan (Undo 3.5 Detik) di Preview Pasca-Take & Gallery: tidak perlu masuk Gallery lagi untuk buang take gagal — cukup 1 tap Hapus langsung di layar preview, lengkap dengan tombol Urungkan (Undo) selama 3.5 detik tanpa menyalin file besar ke RAM',
                'Swipe Kiri/Kanan Gallery + Filmstrip Thumbnail + Double-Tap Zoom & Swipe-Down Dismiss: saat buka foto/video dari Gallery langsung bisa geser antar item (`3 / 24`), lompat cepat lewat filmstrip di bawah, double-tap zoom 2.6× ke titik sentuh, tahan layar untuk bandingkan Before/After (Asli), dan tarik ke bawah untuk menutup',
                'Pro Video Preview Controls: Video Scrubber dengan durasi live (`00:04 / 00:12`), tombol Speed (`0.5× / 1× / 2×`), Frame Step (`-1f / +1f`) untuk akurasi 4K Frame Grab, plus tombol Share & Simpan ke Apple Photos langsung dari Preview',
                'Gallery Pro Culling & Storage Manager: tombol Favorit (`★`) + filter `Favorit`, sortir cepat (`Terbaru / Terlama / Terbesar`), badge ukuran file (`28 MB`) & `EDITED` di setiap tile, info total storage di header, toggle `Review Setelah Ambil` di Pengaturan Kamera, serta Video Trim dengan timestamp live (`00:01.2 — 00:08.5`) di Editor',
              ]
            : const [
                'Instant Delete + 3.5s Undo Toast on Post-Capture & Gallery Preview: delete bad takes in one tap right on the preview screen without opening Gallery first, with a safe 3.5-second deferred-delete Undo action (zero RAM copy even for ProRes)',
                'Swipeable Gallery Viewer + Filmstrip + Double-Tap Zoom & Swipe-Down Dismiss: swipe seamlessly across photos & videos (`3 / 24`), scrub via the Apple Photos-style bottom filmstrip, double-tap to zoom 2.6×, long-press to compare Original Before/After, and swipe down to dismiss',
                'Pro Video Preview Controls: live timeline scrubber (`00:04 / 00:12`), playback speed (`0.5× / 1× / 2×`), ±1-frame stepping (`-1f / +1f`) for pinpoint 4K Frame Grabs, plus quick Share & Save to Apple Photos right from Preview',
                'Gallery Culling & Storage Manager: Favorite (`★`) toggle + filter, quick Sort (`Newest / Largest / Oldest`), per-tile file size & `EDITED` badges, header total storage readout, `Review After Capture` toggle in Camera Options, and live-timestamp Video Trim (`00:01.2 — 00:08.5`) in Editor',
              ],
      ),
      (
        version: 'v3.11.3 PRO',
        tag: 'SKIN+709',
        items: isId
            ? const [
                'Backlit-Safe Skin Recovery & Orange & Teal Indoor Balance: memperlebar deteksi kulit di area bayangan/backlight dan mengganti kurva pemulihan kulit menjadi portrait curve lembut dengan shadow-skin lift halus sehingga wajah di ruangan berpendar lampu atas (backlight) tetap cerah, hangat, dan natural tanpa berubah gelap/kusam',
                'Fix Video Rec.709 / sRGB 1:1 WYSIWYG Parity: menyelaraskan `videoWriterContext` & metadata warna rekaman langsung ke sRGB / ITU-R BT.709 (sama persis dengan Live Preview & Gallery Export) + alpha 100% solid sehingga warna kulit & merah tidak lagi meredup/bergeser ke cyan saat dikirim ke WhatsApp, Instagram, atau TikTok',
                'Fix Eksposur Indoor & Tap-to-Expose 50Hz/60Hz Anti-Flicker: menghapus potongan tersembunyi `-0.25 EV` saat tombol `HL` mati agar video indoor tidak gelap, dan mempercepat respons Tap-to-Expose pada wajah yang membelakangi lampu agar metering langsung mengangkat cahaya subjek',
              ]
            : const [
                'Backlit-Safe Skin Recovery & Orange & Teal Indoor Balance: widened low-luma skin protection and upgraded Smart Skin Recovery to a gentle portrait tone curve with subtle shadow-skin lift so backlit indoor faces stay warm, luminous, and natural instead of crushing into muddy dark shadows',
                'Rec.709 / sRGB 1:1 Video WYSIWYG Parity: unified `videoWriterContext` and AVAssetWriter color tags to sRGB / ITU-R BT.709 (matching Live Preview & Gallery Export) with opaque alpha so warm skin tones never desaturate or shift cyan after sharing to WhatsApp, Instagram, or TikTok',
                'Balanced Indoor Video AE & Instant Tap-to-Expose on 50Hz/60Hz Anti-Flicker: removed the hidden `-0.25 EV` offset when Highlight Metering (`HL`) is OFF and wired fast-acquire Auto-ISO refresh on tap so tapping a backlit face lifts exposure immediately',
              ],
      ),
      (
        version: 'v3.11.2 PRO',
        tag: 'EDGE FIX',
        items: isId
            ? const [
                'Fix Border Putih Berpendar di Pinggir Output Foto & Video: menghapus efek clampedToExtent() pada mask Halation/Bloom (diganti bantalan hitam murni di luar bingkai) + mengunci alpha 100% solid sebelum CIColorMatrix sehingga tepi foto/video tidak lagi memunculkan bingkai putih kabur saat Halation, Bloom, Clarity, Texture, atau Sharpen aktif',
                'Edge Clamping Filter Spasial & Ekspor JPEG Solid: menambahkan clampedToExtent() sebelum CISharpenLuminance, CIUnsharpMask, CINoiseReduction, dan penskalaan preview + memaksa alpha solid (settingAlphaOne) sebelum encoding JPEG agar ujung frame tetap tajam dan bersih tanpa halo putih',
                'Perbaikan Akurasi Blending (FilmLook.scaled & PhotoEditor.mix): menghilangkan double-premultiplication pada CIColorMatrix sehingga campuran LUT, Clarity/Texture negatif, dan efek film tampil linier sesuai persentase slider tanpa penggelapan palsu',
              ]
            : const [
                'Fixed White Glowing Edge Border on Exported Photos & Videos: replaced clampedToExtent() on Halation/Bloom glow masks with pure black padding outside the frame and enforced opaque alpha before CIColorMatrix so edges never develop a soft white halo',
                'Spatial Filter Edge Clamping & Opaque JPEG Export: wrapped CISharpenLuminance, CIUnsharpMask, CINoiseReduction, and scaled previews with clampedToExtent() + enforced opaque alpha (settingAlphaOne) before JPEG encoding to prevent white edge bleeding',
                'Linear Blend Accuracy (FilmLook.scaled & PhotoEditor.mix): fixed Core Image CIColorMatrix double-premultiplication so partial LUT mixes and negative Clarity/Texture blend linearly without artificial darkening',
              ],
      ),
      (
        version: 'v3.11.1 PRO',
        tag: 'MEMORY',
        items: isId
            ? const [
                'Non-Destructive Edit Memory (Seperti Lightroom): setiap foto & video hasil edit (baik satuan maupun Batch Edit) kini menyimpan seluruh memori slider, Tone Curve, HSL, Color Grading, Film Tone, Halation & Bloom secara permanen — dibuka ulang setelah keluar aplikasi tetap menampilkan posisi slider aslinya tanpa double-grading',
                'Persistent Copy/Paste Settings: tombol Copy Settings kini tersimpan permanen di memori perangkat sehingga tetap bisa langsung di-Paste (satuan maupun Batch Paste) meskipun aplikasi sudah ditutup dan dibuka ulang',
                'Auto-Save Draft Edit: jika keluar aplikasi di tengah jalan sebelum sempat menekan Simpan, seluruh perubahan slider otomatis tersimpan dan kembali utuh saat media dibuka lagi',
              ]
            : const [
                'Non-Destructive Per-Media Edit Memory (Lightroom-Style): every exported photo & video (single or Batch Edit) now remembers its full sliders, Tone Curve, HSL, Color Grading, Film Tone, Halation & Bloom + original source link across app restarts without double-grading',
                'Persistent Copy/Paste Settings: Copy Settings is now persisted on disk so Paste Settings & Batch Paste remain available even after closing and reopening the app',
                'Auto-Save Work-in-Progress Drafts: leaving or closing the app mid-edit automatically preserves your exact adjustments when reopening the media',
              ],
      ),
      (
        version: 'v3.11.0 PRO',
        tag: 'OVERHAUL',
        items: isId
            ? const [
                'Orange & Teal v3.11 (Reference-Matched Outdoor + Indoor): trotoar/beton outdoor kini benar-benar Muted Cyan-Teal `#2D757E`, bayangan Deep Petrol Teal `#153743`, rumput & dedaunan tropis jadi Muted Sage gelap `#68786B`, highlight krem hangat hanya di puncak terang (>68% luma), dan 0% red-channel clipping di seluruh 34 film stock',
                'Fix Total Video Export Gallery Hang: dedicated 8-bit Metal export context + autoreleasepool per frame + stall detector 40 detik + preset Hardware VideoToolbox stabil + indikator progres `%` live + tombol Batal + notifikasi error jelas',
                'Fix Halation & Bloom (Pro-Mist) Tidak Terlihat: ekstraksi highlight sebelum downscale (lampu kecil tidak terhapus), threshold dinamis responsif slider, dual-radius glow nyata, perbaikan bug `useStockEffects` di Custom/Imported LUT, serta akses langsung Halation & Bloom di tab Effects Editor',
                'Slider Real-Time 60-120Hz (Kamera & Editor): 0ms in-flight coalescing preview di Editor (720p saat digeser → 1400p saat dilepas) + 100× lebih cepat 1D Tone LUT; di Kamera, Shutter/ISO/WB/Focus/EV/Mix/Deep Shadow/Acutance/Grain kini mengikuti jari langsung tanpa delay',
                'Lightroom-Style Dynamic Tone Curve: upgrade ke Fritsch-Carlson Monotone Cubic Hermite Spline (halus tanpa patahan, 1:1 Dart & Swift), 2 titik awal fleksibel, target sentuh 28px, tambah titik tepat di garis kurva, ketuk 2× untuk hapus, histogram latar & ghost R/G/B, plus badge IN/OUT 0–255',
              ]
            : const [
                'Orange & Teal v3.11 (Reference-Matched Outdoor + Indoor): concrete & sidewalks render cleanly in Muted Cyan-Teal `#2D757E`, Deep Petrol Teal `#153743` shadows, tropical foliage sculpted to dark Muted Sage `#68786B`, warm cream highlights strictly above 68% luma, and 0% red-channel clipping across all 34 film stocks',
                'Fixed Gallery Video Export Infinite Spinner: dedicated 8-bit Metal export context + per-frame autoreleasepool + 40s stall detector + reliable Hardware VideoToolbox preset + live `%` progress + Cancel button + visible error toasts',
                'Fixed Invisible Halation & Bloom: full-res pre-downscale highlight extraction, dynamic slider-responsive thresholds, rich dual-radius crimson halation & Pro-Mist bloom, fixed `useStockEffects` override on Custom/Imported LUTs, plus direct Halation & Bloom sliders in Editor Effects tab',
                'Real-Time 60-120Hz Sliders (Camera & Editor): 0ms in-flight coalescing preview pump in Gallery Editor + 100× faster 1D tone LUT + pre-rasterized preview cache; live Shutter/ISO/WB/Focus/EV/Mix/Deep Shadow/Acutance/Grain tracking in Camera',
                'Lightroom-Style Dynamic Tone Curve: upgraded to Fritsch-Carlson Monotone Cubic Hermite Spline (1:1 Dart & Swift), 2-point dynamic baseline, 28px hit target, snap-on-curve insertion, double-tap delete, live background histogram, ghost R/G/B curves & IN/OUT 0–255 readout',
              ],
      ),
      (
        version: 'v3.10.7 PRO',
        tag: 'AF+8HEX',
        items: isId
            ? const [
                'Fix Outdoor Overexposure (Layar Putih Terik pada 50Hz AF): tambahkan Fast-Acquire Dual-Gear Auto-ISO dengan loncatan multi-step shutter instan (hingga 1/25600s) saat pindah indoor → outdoor (>0.85 EV) agar adaptasi selesai <0.35 detik tanpa kehilangan kehalusan anti-pumping di ruangan gelap',
                'Kalibrasi Presisi 8-HEX Orange & Teal (5%–83% IRE): mengunci Slate Black `#121417` → Deep Petrol Teal `#153743` di shadow, Muted Cyan `#2D757E`, Warm Espresso `#3E2517`, Burnt Amber `#A75410`, Golden Ochre `#B59158`, Muted Sage `#68786B` pada daun hijau, serta Cream Tungsten `#E7DBB1` (83% IRE) pada highlight tanpa efek cat air',
              ]
            : const [
                'Fixed Outdoor Overexposure Blowout on 50Hz/60Hz Anti-Flicker: added Fast-Acquire Dual-Gear Auto-ISO with instant multi-step shutter jumps (up to 1/25600s) on large indoor → outdoor light transitions (>0.85 EV) for <0.35s convergence while keeping dark-room EMA stability',
                'Exact 8-HEX Orange & Teal Calibration (5%–83% IRE): locked Slate Black `#121417` → Deep Petrol Teal `#153743` shadows, Muted Cyan `#2D757E`, Warm Espresso `#3E2517`, Burnt Amber `#A75410`, Golden Ochre `#B59158`, Muted Sage `#68786B` greens, and Cream Tungsten `#E7DBB1` (83% IRE) highlight roll-off with zero watercolor artifacts',
              ],
      ),
      (
        version: 'v3.10.6 PRO',
        tag: '2383 O&T',
        items: isId
            ? const [
                'Rombak Total Film Stock Orange & Teal (Filmic Kodak 2383 Soft D60): hitam matte lembut (`black 0.044`, 0% red-channel clipping anti-cat air), highlight krem hangat D60 (`hlDesat 0.42`), pemisahan halus Verdigris-Teal 189° vs Terracotta-Amber 28°, dedaunan olive-pinus gelap, kulit natural hangat (`skinKeep 0.68`), Pro-Mist 1/4 warm bloom (`0.16`), halation (`0.22`), dan grain 1px tajam (`0.56`)',
              ]
            : const [
                'Rebuilt Orange & Teal Film Stock (Filmic Kodak 2383 Soft D60): silky lifted matte blacks (`0.044`, 0% red-channel clipping / zero watercolor), warm D60 ivory highlight roll-off (`hlDesat 0.42`), smooth Verdigris-Teal 189° vs Terracotta-Amber 28° separation, deep olive-pine foliage, natural golden-peach skin (`0.68`), warm Pro-Mist bloom (`0.16`), film halation (`0.22`) & sharp 1px grain (`0.56`)',
              ],
      ),
      (
        version: 'v3.10.5 PRO',
        tag: 'OPTICS',
        items: isId
            ? const [
                'Efek Optik Film Penuh di Live Preview & Rekam Video (Pro-Mist Bloom, Halation, Vignette, dan Grain 1px Halus): kini 100% WYSIWYG antara kamera live, hasil video, dan foto — serta dapat dimatikan total atau diatur manual lewat switch `Efek Optik Asli Film` di Control Drawer',
                'Nocturne 200T Master Calibration: mengembalikan karakter autentik render pertama (`ev -1.16`, Petroleum Cyan-Teal 200.8°, Pro-Mist Bloom `0.26`, Vignette `0.24`, Warm Champagne Core) dengan grain 1px tajam tanpa blur dan tanpa double highlight roll-off di video',
              ]
            : const [
                'Full Optical Film Effects in Live Preview & Direct Video Recording (Pro-Mist Bloom, Halation, Vignette & Crisp 1px Grain): 100% WYSIWYG across viewfinder, video, and stills — fully toggleable or customizable via `Authentic Film Stock Effects` in the Control Drawer',
                'Nocturne 200T Master Calibration: restores the authentic first-render stadium-rain palette (`ev -1.16`, 200.8° Petroleum Cyan-Teal, Pro-Mist Bloom `0.26`, Vignette `0.24`, Warm Champagne Core) with sharp 1px unblurred grain and zero double highlight roll-off in video',
              ],
      ),
      (
        version: 'v3.10.4 PRO',
        tag: 'NOCTURNE',
        items: isId
            ? const [
                'Nocturne 200T v3 (Rich Crisp Cinema): mengembalikan penuh karakter dramatis Petroleum Cyan-Teal 200° + bayangan midnight chiaroscuro (`ev -0.88`, `k 6.4`, `sat 1.08`) & inti lampu Warm Champagne-Gold, sambil tetap menjaga ketajaman 100% bebas cat air (RAW-only chroma clean, `bloom 0.14`, grain 1px tajam `0.58`, micro-acutance `0.14`)',
              ]
            : const [
                'Nocturne 200T v3 (Rich Crisp Cinema): restores the full dramatic 200° Petroleum Cyan-Teal & midnight chiaroscuro character (`ev -0.88`, `k 6.4`, `sat 1.08`) with Warm Champagne-Gold lamp cores while preserving 100% razor-sharp zero-watercolor clarity (RAW-only chroma clean, `bloom 0.14`, crisp 1px grain `0.58`, micro-acutance `0.14`)',
              ],
      ),
      (
        version: 'v3.10.3 PRO',
        tag: 'SHARPNESS',
        items: isId
            ? const [
                'Kalibrasi Ulang Nocturne 200T v2 (Crisp Cinema): hilangkan efek "cat air" & posterisasi di foto/video malam iPhone dengan menghilangkan red-channel clipping di shadow (`shDesat 0.28`), menyeimbangkan kurva `ev -0.38` & `k 5.8`, serta meredam bloom dari `0.30` → `0.10` + grain tajam 1px (`0.58`)',
                'Ketajaman Foto Malam HEVC: hentikan double-denoising `applyShadowChromaClean` pada foto HEVC non-RAW (kini khusus Bayer RAW saja) dan tambahkan micro-acutance optik halus (0.14 @ radius 0.50) agar detail aspal, daun, wajah & teks plang malam jauh lebih tajam tanpa halo',
              ]
            : const [
                'Nocturne 200T v2 (Crisp Cinema Re-Calibration): eliminated watercolor/posterization in real iPhone night captures by removing deep-shadow red-channel clipping (`shDesat 0.28`), balancing `ev -0.38` / `k 5.8`, cutting bloom haze (`0.30` → `0.10`), and switching to crisp 1px unblurred grain (`0.58`)',
                'Night Photo Crispness Fix: restricted `applyShadowChromaClean` (`CINoiseReduction`) strictly to Bayer RAW captures (eliminating double-denoised chroma bleed on HEVC night stills) and added subtle optical micro-acutance (`0.14` @ `0.50px`) for crisp night detail with zero digital halos',
              ],
      ),
      (
        version: 'v3.10.2 PRO',
        tag: 'ANTI-FLICKER',
        items: isId
            ? const [
                'Fix Anti-Flicker Ruangan Gelap (5 Audit Bug): hentikan reset `activeVideoMinFrameDuration` oleh `commitConfiguration()`, matikan Auto Low-Light Boost & Global Tone Mapping iOS, dan kunci FPS konstan penuh setelah session aktif',
                'Auto-ISO Anti-Flicker Completion-Gated + EMA Filter: menunggu callback sensor + 2 frame settle sebelum koreksi berikutnya, menghilangkan kedip/pumping kecerahan di ISO tinggi, plus dukungan shutter low-light murni 1/25s (50Hz @ 24fps) & 1/30s (60Hz)',
                'Fix 180° Shutter di 30fps (1/50s) & 60fps (1/100s) untuk listrik 50Hz Indonesia serta hilangkan kedip -0.25 EV saat mulai tekan rekam',
              ]
            : const [
                'Low-Light Anti-Flicker Overhaul (5 Audited Fixes): prevent trailing `commitConfiguration()` from resetting `activeVideoMinFrameDuration`, disable iOS Auto Low-Light Boost & Global Tone Mapping, and re-assert constant video FPS after session start',
                'Completion-Gated EMA Auto-ISO Controller: waits for `setExposureModeCustom` completion + 2-frame settle before metering again (zero dark-room brightness pumping), with exact rational `CMTime` shutters including full-cycle low-light 1/25s (50Hz @ 24fps) & 1/30s (60Hz)',
                'Fixed 50Hz 180° shutter snap at 30fps (1/50s) & 60fps (1/100s) and removed the -0.25 EV dip when starting a recording',
              ],
      ),
      (
        version: 'v3.10.1 PRO',
        tag: 'NOCTURNE',
        items: isId
            ? const [
                'Film Stock Baru — Nocturne 200T (Stadium Rain · Cyan 200°): kalibrasi low-key chiaroscuro malam dengan bayangan midnight-obsidian pekat, kabut/hujan Petroleum Cyan 200.8°, inti lampu Warm Champagne-Ivory, bloom Pro-Mist 1/4 & proteksi warna kulit alami',
                'Sekarang tersedia 34 built-in Film Stock 33×33×33 3D LUT asli di kamera & Gallery Editor',
              ]
            : const [
                'New Built-in Film Stock — Nocturne 200T (Stadium Rain · Cyan 200°): calibrated low-key night chiaroscuro with midnight-obsidian shadows, 200.8° Petroleum Cyan mist/rain, Warm Champagne lamp core, Pro-Mist bloom & skin-tone protection',
                'Now featuring 34 built-in 33×33×33 3D LUT film stocks across Camera & Gallery Editor',
              ],
      ),
      (
        version: 'v3.10.0 PRO',
        tag: 'FOUNDER',
        items: isId
            ? const [
                'Sistem Lisensi Offline & Crowdfunding Founder Pass (lynk.id/wisnu135): aktivasi instan dengan License Key (`CINE-FNDR-...` / `CINE-PROX-...`) tanpa butuh server atau internet',
                'Akses Gratis 8 Film Stock Utama + Fitur Kamera 4K 50Hz Anti-Flicker untuk semua pengguna, sementara Founder / PRO License Key membuka permanen seluruh 33 Film Stock, Custom Tone Studio, dan Import .cube 3D LUT',
                'Tombol cepat `GET PRO` / `FOUNDER` di Control Drawer & layar About yang langsung membuka toko resmi https://lynk.id/wisnu135 di Safari',
              ]
            : const [
                'Offline Signed License Key & App Store Crowdfunding Founder Pass (lynk.id/wisnu135): instant offline activation with `CINE-FNDR-...` / `CINE-PROX-...` keys',
                'Free tier includes 8 classic film stocks & full 4K 50Hz Anti-Flicker camera; PRO / Founder License Key permanently unlocks all 33 Film Stocks, Custom Tone Studio & .cube 3D LUT import',
                'Quick `GET PRO` / `FOUNDER` pill in the Control Drawer & About screen linking directly to https://lynk.id/wisnu135',
              ],
      ),
      (
        version: 'v3.9.1 PRO',
        tag: 'FIX',
        items: isId
            ? const [
                'Fix Live Preview Lonjong / Ketarik saat Pindah Lensa (13mm Ultrawide ↔ 24mm Normal) di Landscape: hilangkan bug double-swap dimensi `previewWidth`/`previewHeight` antara Swift & Flutter `FittedBox` sehingga rasio viewfinder selalu presisi 1:1 di Portrait maupun Landscape',
                'Fix Drift Orientasi saat Pindah Focal Fast-Path (`24mm` ↔ `35mm` ↔ `48mm`) & Rotasi Cepat: sinkronkan ulang `videoOrientation` dan mirroring setelah setiap commit sesi serta tambahkan self-healing orientasi 2-tahap (80ms & 320ms)',
                'Upgrade Ketajaman Live Metal Viewfinder (1280px idle / 960px rekam) + Letterbox Anamorphic Desqueeze tanpa memotong sisi kiri-kanan atau menarik rasio tekstur',
              ]
            : const [
                'Fixed Stretched / Elongated Live Preview after Switching Lenses (13mm Ultrawide ↔ 24mm Normal) in Landscape: eliminated the Swift↔Dart double-swap on `previewWidth`/`previewHeight` so viewfinder aspect ratio always stays 1:1 across Portrait and Landscape',
                'Fixed Orientation Drift on Same-Hardware Lens Switches (`24mm` ↔ `35mm` ↔ `48mm`) & Fast Rotations: re-asserts `videoOrientation` & mirroring after session commits plus 2-stage self-healing orientation sync (80ms & 320ms)',
                'Upgraded Live Metal Viewfinder sharpness (1280px idle / 960px recording) + full-FOV letterboxed Anamorphic Desqueeze preview with zero texture stretching',
              ],
      ),
      (
        version: 'v3.9.0 PRO',
        tag: 'AUDIT',
        items: isId
            ? const [
                'Audit Menyeluruh Seluruh Script Swift & Dart (~33.000 Baris) — 40+ Perbaikan Kritis:',
                'Stabilitas Native Kamera & Audio (Swift): fix crash mirroring foto kamera depan, fix crash `CMTime` Manual Exposure, aktifkan 60fps sejati (`.inputPriority`), harmonik Anti-Flicker 50Hz/60Hz hingga 1/12800s (siang terik), fix audio stereo 48kHz/Bluetooth & timestamp Pause/Resume, fix izin kamera pertama kali, dan cegah musik latar terpotong saat mode Foto',
                'Fix Editor & Export Pipeline: fix heap buffer overflow Normalisasi Audio `-14 LUFS`, fix GPU timeout Lens Blur 48MP/4K, pertahankan metadata EXIF/TIFF/GPS pada export JPEG & 10-bit HEIF + import PHPicker, fix sRGB Social Export, fix B&W Split-Toning, fix HSL chroma-gating (awan/abu-abu tidak lagi berubah warna), fix `Match Color` NaN, dan fix preview watermark Video Editor',
                'Fix Broadcast Scopes & Interaksi Editor: fix Vectorscope kosong (parsing nested `[cb, cr]`) & Waveform terbalik 90°, fix crash dialog Simpan Preset, fix Undo/Redo + simpan FilmLook di preset + saring AI Mask saat Copy/Paste/Batch, fix pinch-zoom tidak lagi meloncatkan EV, dan proteksi `PopScope` selama export',
                'Fix Galeri, Preview & UI Responsive: fix ikon Play/Pause nyangkut di Video Preview, auto-unlock orientasi jika rekam berhenti di background, fix `RenderFlex` overflow di kamera & batch bar Galeri, sinkronisasi tombol Grid, dan pemulihan otomatis resep `C1–C4` dalam 1 rebuild',
              ]
            : const [
                'Exhaustive Full-Codebase Audit (~33,000 lines of Swift & Dart) — 40+ Verified Fixes:',
                'Native Camera & Recording Engine (Swift): fixed front-cam mirror crash, CMTime-clamped Manual Exposure, true 60fps format selection, daylight Anti-Flicker harmonics up to 1/12800s, native 48kHz stereo/BT audio + monotonic Pause/Resume PTS, first-launch camera TCC threading, and non-intrusive Photo audio session',
                'Photo/Video Editor & Export Hardening: fixed `-14 LUFS` audio heap buffer overflow, eliminated 48MP/4K Lens Blur GPU timeouts, preserved EXIF/TIFF/GPS across JPEG/10-bit HEIF/PHPicker, fixed true sRGB Social Export, B&W Split-Toning order, neutral-grey HSL chroma gating, `Match Color` NaN guard, and Video Editor watermark preview parity',
                'Broadcast Scopes & Editor UX: fixed blank Vectorscope (`[[cb, cr]]` parser) & transposed Waveform, fixed Save Preset dialog controller crash, hardened Undo/Redo + saved `FilmLook` in presets + stripped media-specific AI masks on copy/batch, fixed pinch-to-zoom EV jump, and blocked mid-export swipe-back',
                'Gallery, Preview & Responsive Polish: fixed stuck Video Preview play icon, auto-unlock orientation after background abort, fixed narrow-screen `RenderFlex` overflows in Camera & Gallery batch bar, synced Grid toggles, and collapsed `C1–C4` recipe recall into a single session rebuild',
              ],
      ),
      (
        version: 'v3.8.2 PRO',
        tag: 'HOTFIX',
        items: isId
            ? const [
                'Fix Total Error Preview Video (-17913) & GalException Apple Photos: setelah 0-byte APFS move dari /tmp/ ke Galeri CineLens, path final yang valid (`stored.path`) kini diteruskan konsisten ke Apple Photos maupun layar Preview Video (HEVC & ProRes)',
                'Proteksi Path Temp `storeVideo()` & Sweep Menyeluruh: pindahkan hanya file dari folder sementara iOS (tidak pernah menyentuh file asli di `Documents/cinelens_media`), plus sapu sisa `CINELENS_REC_`, `CINELENS_PRORES_`, dan `CINELENS_EDIT_`',
                'Fix Video Editor Memaksa 30fps: export & Batch Edit video kini menjaga frame rate asli klip (24fps tetap murni 24fps, 60fps tetap 60fps) + nama file unik UUID anti-tabrakan ekspor beruntun',
                'Tombol EDIT & Info EXIF (i) kini langsung tersedia di layar Preview tepat setelah memotret tanpa harus keluar ke Galeri dulu',
              ]
            : const [
                'Fixed Video Preview (-17913) & Apple Photos GalException after Stop Recording: all HEVC & ProRes stop flows now pass the final moved `stored.path` into both Apple Photos (`Gal.putVideo`) and `CapturedPreviewScreen`',
                'Hardened `storeVideo()` temp-file guard (never touches existing files inside `Documents/cinelens_media`) + expanded startup temp cleanup to cover `CINELENS_REC_`, `CINELENS_PRORES_`, and `CINELENS_EDIT_`',
                'Fixed Gallery Video Editor & Batch Edit forcing 30fps on 24fps/60fps clips: now preserves true native source frame rate (`fps: 0`) + UUID-unique temp filenames to prevent consecutive export collisions',
                'Enabled instant EDIT & (i) EXIF Specs actions on the post-capture Photo Preview screen by passing `filePath` directly into `CapturedPreviewArgs.photo`',
              ],
      ),
      (
        version: 'v3.8.1 PRO',
        tag: 'HARDWARE',
        items: isId
            ? const [
                'Audit Hardware Langsung iPhone 14 Pro Max (4 Perbaikan Storage, Galeri, Baterai & Audio):',
                'Fix Kebocoran Storage /tmp/ Video: hasil rekam 4K/ProRes kini langsung dipindah instan (0-byte APFS rename) ke Galeri CineLens tanpa menyisakan file duplikat di /tmp/, plus pembersihan otomatis file temp lama saat aplikasi dibuka',
                'Auto-Heal Indeks Galeri Anti-Rotasi UUID iOS: jika UUID sandbox aplikasi berubah setelah update iOS / restore / re-sign, seluruh foto & video di Galeri CineLens otomatis ditemukan kembali tanpa hilang',
                'Optimasi Baterai & Suhu Gyroscope Horizon: samakan interval CoreMotion 10Hz + otomatis hentikan sensor gyroscope saat masuk Galeri, Preview, atau Background',
                'Fix Audio Route-Change Storm saat membuka drawer M: cegah pergantian ulang kategori AVAudioSession yang tidak perlu dan lindungi Volume Shutter',
              ]
            : const [
                'Live iPhone 14 Pro Max Hardware & Syslog Audit (4 Storage, Gallery, Battery & Audio Fixes):',
                'Fixed /tmp/ Video Storage Leak: recorded 4K/ProRes clips now move instantaneously via 0-byte APFS rename into CineLens Gallery (eliminating duplicate /tmp/ copies) + automatic startup sweep for orphaned temp recordings',
                'Auto-Healing Gallery Index across Container UUID Rotations: automatically resolves gallery files inside Documents/cinelens_media if iOS rotates the sandbox UUID after updates, restores, or re-signing',
                'CoreMotion Gyroscope Battery & Thermal Optimization: aligned sensor rate to 10Hz and cleanly pauses/resumes motion updates when navigating to Gallery, Preview, or background',
                'Prevented unnecessary AVAudioSession category flips & route-change storms when opening the M control drawer',
              ],
      ),
      (
        version: 'v3.8.0 PRO',
        tag: 'ANTI-FLICKER',
        items: isId
            ? const [
                'Anti-Flicker Video 50Hz/60Hz Shutter-Priority Auto-ISO (Default 50Hz Aktif): mengunci shutter secara ketat di kelipatan murni listrik PLN Indonesia (1/50s, 1/100s, 1/200s, 1/400s...) agar lampu LED minimarket/kafe/indoor TIDAK lagi berkedip atau bergaris, sambil mengatur ISO secara halus (anti-pumping) dan menjaga sudut 180°/172.8° (1/50s @ 24fps)',
                'Proteksi Highlight Video & Filmic Roll-Off ACES/AgX Otomatis: headroom eksposur lembut -0.30 EV saat rekam video + kompresi highlight filmic aktif secara seragam di Live Viewfinder maupun file rekaman (menghentikan putih plafon/lampu pecah over-exposure)',
                'Fix 6 Bug Mendalam Exposure & Lensa: matikan Video HDR otomatis iOS tanpa syarat (anti-pindah HDR di tengah rekam), Tap-to-Focus & AE/AF Lock kini tidak lagi merusak Manual Exposure / Anti-Flicker, sinkronisasi status Manual↔Auto dengan mesin kamera native, fix race pembacaan batas ISO/shutter saat cold-launch, serta pertahankan bias Highlight Metering saat ganti kamera depan/belakang',
              ]
            : const [
                'Native 50Hz/60Hz Anti-Flicker Shutter-Priority Auto-ISO (Default 50Hz ON): strictly quantizes video shutter to pure mains multiples (1/50s, 1/100s, 1/200s, 1/400s...) to eliminate indoor LED light flicker & rolling-shutter banding while smoothly gliding ISO with anti-pumping damping, plus 172.8° (1/50s @ 24fps) support in 180° Shutter Lock',
                'Video Highlight Protection & Automatic ACES/AgX Filmic Roll-Off: soft -0.30 EV video highlight headroom + unified filmic highlight knee applied identically on both Live Metal Preview and recorded 4K/1080p video so bright overhead lamps & ceilings roll off smoothly without blowing out',
                '6 Deep Exposure & Lens-Switch Fixes: unconditional automatic Video HDR disable, Tap-to-Focus & Long-Press AE/AF Lock no longer clobber Manual Exposure or Anti-Flicker locks, full native Manual↔Auto state sync, cold-launch capabilities race fix, and preserved Highlight Metering EV bias across camera flips',
              ],
      ),
      (
        version: 'v3.7.1 PRO',
        tag: 'STABILITY',
        items: isId
            ? const [
                'Audit Bug Mendalam & Stabilitas Menyeluruh (5 Perbaikan Edge-Case Swift & Dart):',
                'Fix Duplikat Foto 10-Bit HEIF di Apple Photos (C1/C2 & Photo Editor): kini hanya menyimpan 1 file 10-bit Display P3 .heic (dengan fallback otomatis & permintaan izin Photos pertama kali), serta menghormati opsi simpan Galeri CineLens saja & Batch Edit',
                'Fix Fokus & AE/AF Lock Kamera Depan (Selfie): titik ketuk fokus & tahan kunci eksposur kini tidak lagi terbalik kiri-kanan pada preview cermin kamera depan',
                'Fix Multi-Select Galeri + Ganti Tab Filter: berpindah filter (ALL/PHOTO/VIDEO/IMPORTED) saat mode Select kini otomatis menyaring pilihan agar item tersembunyi tidak ikut terhapus atau ter-Batch Edit',
                'Pelindung ProRes 422 & Timestamp Video: cek kompatibilitas hardware ProRes otomatis (fallback aman ke HEVC 80 Mbps di iPhone non-Pro/dimensi khusus) + proteksi timestamp monotonik anti-error setelah Pause/Resume cepat',
              ]
            : const [
                'Deep Full-Codebase Bug Audit & Hardening (5 Swift & Dart Edge-Case Fixes):',
                'Fixed 10-Bit HEIF Duplicate Photo Saves in Apple Photos (C1/C2 & Photo Editor): now writes a single true 10-bit Display P3 .heic (with automatic JPEG fallback & first-run addOnly permission prompt) and honors CineLens-only / Batch Edit saves',
                'Fixed Front Camera (Selfie) Tap-to-Focus & Long-Press AE/AF Lock: mirrored preview X-coordinates now map accurately to sensor space across all 4 orientations',
                'Fixed Gallery Multi-Select across Filter Tabs: switching filters while Select mode is active now scopes & prunes selection strictly to visible items so hidden media can never be deleted or batch-edited',
                'Hardened ProRes 422 & Video Writer Stability: automatic hardware ProRes capability check (graceful 80 Mbps HEVC fallback on non-Pro iPhones/custom frame sizes) + monotonic PTS guard against rapid Pause/Resume stalls',
              ],
      ),
      (
        version: 'v3.7.0 PRO',
        tag: 'COOL LUTS',
        items: isId
            ? const [
                'Rombak Total 6 3D LUT Cool & Cinema + CineStill 800T (Kalibrasi Color-Science Baru): tiap tone kini punya karakter dingin yang sangat berbeda & tegas bahkan di cahaya kafe kuning (Metro Teal Night dingin cyan-petrol elektrik, Blue Hour Rooftop biru safir + kulit ivory cerah, Nordic Slate steel-blue dingin tanpa hijau, Tokyo Petrol 500T hijau zamrud Wong Kar-wai + merah neon, Cool Chrome 100 putih salju bersih, Orange & Teal dual-tone sejati dengan Skin-Tone Recovery dari RGB asli)',
                'Fix Total Bug ProRes Merekam Sendiri & Tidak Bisa Dihentikan: pindahkan ProRes 422 langsung ke engine single-session NativeCinemaCameraEngine (hapus konflik dual AVCaptureSession audio & mendukung Pause/Resume!), blokir pemicu palsu Volume Shutter saat keluar dari Preview Video/ganti rute audio, dan jamin tombol Stop selalu bisa diketuk kapan saja',
                'Live Metal 3D LUT Preview kini aktif otomatis secara default agar layar kamera 100% cocok dengan hasil 3D LUT + Skin-Tone Recovery, plus isolasi timer rekam (0 rebuild selama rekam 4K/ProRes)',
              ]
            : const [
                'Complete Color-Science Overhaul of all 6 Cool & Cinema 3D LUTs + CineStill 800T: every stock now delivers an unmistakable, distinct cool character even under warm tungsten lighting (electric cyan Metro Teal, sapphire twilight Blue Hour Rooftop, pure steel-blue Nordic Slate, Wong Kar-wai emerald Tokyo Petrol 500T, crisp ice-white Cool Chrome 100, and true dual-tone Orange & Teal with Original-RGB Skin-Tone Recovery)',
                'Fixed ProRes Runaway Auto-Recording & Unstoppable Lock: unified ProRes 422 directly inside single-session NativeCinemaCameraEngine (eliminating competing audio sessions and enabling Pause/Resume), suppressed phantom Volume Shutter KVO triggers on audio-route changes / preview return, and guaranteed Stop button responsiveness at all times',
                'Enabled Live Metal 3D LUT Preview by default so live viewfinder matches final 3D LUT renders 1:1, plus isolated SMPTE recording clock to eliminate 10Hz camera rebuilds during 4K/ProRes takes',
              ],
      ),
      (
        version: 'v3.6.0 PRO',
        tag: '120HZ UX',
        items: isId
            ? const [
                '120Hz ProMotion Fluid UI & Transisi Cinema: isolasi total sensor Horizon, Audio VU Meter & Live Scope ke ValueNotifier + RepaintBoundary (0% rebuild layar kamera utama), Cupertino swipe-back & Hero Zoom Galeri → Preview, AnimatedSwitcher tab Editor, animasi halus rasio FRAME, tactile press-scale & scroll bouncing khas iOS',
                'Gallery Slide-to-Select (ala Apple Photos): saat mode Select aktif di Galeri, cukup geser jari menyamping (dan turun/naik lintas baris dengan auto-scroll tepi) untuk memilih atau membatalkan banyak foto/video sekaligus tanpa mengetuk satu per satu',
                'Pelindung Desqueeze Anti-Foto Ketarik: badge peringatan merah DESQ 1.33× ✕ di kamera (tap langsung matikan ke 1.0×) + keterangan jelas bahwa Desqueeze khusus lensa fisik clip-on Anamorphic',
                'Input Photographer Signature + SAVE kini tersedia langsung di tombol WM pada layar Kamera (selain di tab Watermark Gallery Editor)',
              ]
            : const [
                '120Hz ProMotion Fluid UI & Cinema Transitions: isolated Horizon, Audio VU Meter & Live Scope onto ValueNotifiers + RepaintBoundaries (zero full-screen camera rebuilds), Cupertino swipe-back & Hero Zoom from Gallery to Preview, smooth Editor tab switcher, animated FRAME aspect masks, tactile press-scale & native iOS bouncing scroll',
                'Apple Photos-Style Gallery Slide-to-Select: when Select mode is active, slide sideways (and diagonally across rows with automatic edge-scroll) to multi-select or deselect items effortlessly',
                'Anamorphic Desqueeze Guard: prominent tappable red DESQ warning pill on the viewfinder (1-tap reset to 1.0×) + clear physical-lens helper copy so normal iPhone shots never get accidentally stretched',
                'Photographer Signature + SAVE input is now accessible directly inside the Camera WM sheet as well as the Gallery Editor Watermark tab',
              ],
      ),
      (
        version: 'v3.5.3 PRO',
        tag: 'WM POLISH',
        items: isId
            ? const [
                'Fix preview kamera mengecil & bergaris hitam kiri-kanan saat WM aktif: viewfinder kamera kini selalu penuh (full-screen), bersih tanpa menumpuk tombol kontrol atau tergelapkan mask 1:1, sementara Watermark Frame tetap otomatis terpasang rapi ke setiap Foto & Video yang direkam',
                'Fix matikan Watermark (WM): tap ulang kartu frame yang sedang aktif untuk langsung menonaktifkan (OFF), tambah tombol cepat OFF di bagian atas pemilih Watermark, plus tekan-tahan tombol WM di kamera untuk langsung mematikan Watermark',
                'Badge aktif di kamera kini menampilkan nama frame yang sedang aktif (mis. WM · CLASSIC BAR)',
              ]
            : const [
                'Fixed shrunk/pillarboxed camera preview when WM is active: live viewfinder now stays clean full-screen with zero overlap on HUD buttons or 1:1 frame mask, while Watermark Frames bake cleanly onto every captured Photo & recorded Video',
                'Fixed Watermark toggle-off: tapping the currently active frame card a second time now turns Watermark OFF immediately, plus added a 1-tap OFF pill in the header and Long-Press WM shortcut on the viewfinder',
                'Active camera badge now shows the exact selected frame name (e.g. WM · CLASSIC BAR)',
              ],
      ),
      (
        version: 'v3.5.2 PRO',
        tag: 'VIDEO WM',
        items: isId
            ? const [
                'Watermark Frame Video Penuh (Kamera + Live Preview + Gallery Video Editor): 12 frame editorial & film (White | Black | Glass + model iPhone + spesifikasi 4K/FPS + Date Stamp) kini tampil live di viewfinder dan terekam/terekspor mulus ke Video 4K/1080p tanpa distorsi',
                'Tombol WM & Tab Watermark kini aktif di mode Photo maupun Video (Portrait & Landscape)',
                'Fix Audio Preview Video: hasil rekaman kini langsung berbunyi saat diputar di Preview dengan tombol Mute/Unmute cepat',
                'Fix Resep C4 CINE 24P agar tidak memotong video Portrait menjadi letterbox bar hitam + hapus blok duplikat Watermark di tab Crop',
              ]
            : const [
                'Full Video Watermark Frames (Live Camera Viewfinder + Video Recording + Gallery Video Editor): all 12 editorial & film frames (White | Black | Glass + iPhone model + 4K/FPS specs + Date Stamp) now preview live on Metal GPU and bake cleanly into 4K/1080p videos',
                'WM quick button & dedicated Watermark Editor tab are now enabled for both Photo and Video modes',
                'Fixed muted Video Preview playback (audio now plays by default with a floating Mute/Unmute toggle)',
                'Fixed C4 CINE 24P recipe default aspect ratio for vertical video + removed duplicate Watermark controls from the Crop tab',
              ],
      ),
      (
        version: 'v3.5.1 PRO',
        tag: 'SKIN & RECIPES',
        items: isId
            ? const [
                'Fix warna kulit terlalu oranye pada Orange & Teal, Metro Teal Night & Blue Hour Rooftop: perlindungan Skin-Vector penuh untuk cahaya indoor/daylight sambil mempertahankan Petrol Teal (#005F60/#008083/#249EA0) yang tajam',
                'Fix Resep C1–C4: tambah tombol STD di kiri strip resep + tap ulang slot aktif untuk langsung mematikan resep & kembali ke Standar',
                'Akses Watermark Frame 1-Tap: tombol WM langsung di viewfinder kamera + tab khusus "Watermark" di bar bawah Gallery Photo Editor',
              ]
            : const [
                'Fixed over-orange indoor skin tones on Orange & Teal, Metro Teal Night & Blue Hour Rooftop with full Skin-Vector protection while keeping crisp Petrol Teal separation',
                'Fixed C1–C4 Recipes toggle-off: added STD reset pill and tapping the active recipe slot now cleanly turns it off back to Standard',
                'Added 1-tap WM button directly on the camera viewfinder and a dedicated Watermark tab in the Gallery Photo Editor',
              ],
      ),
      (
        version: 'v3.5.0 PRO',
        tag: 'WATERMARK',
        items: isId
            ? const [
                'Watermark Frame Studio (12 Gaya Editorial & Film): deteksi otomatis model iPhone/kamera asli (mis. iPhone 14 Pro Max) + EXIF 2 baris (24mm f/1.8 / 1/250s ISO 100) + pilihan tema White | Black | Glass',
                'Kategori Signature Cinema (Classic Bar, Side Strip, Gallery Frame, Corner Glass), Film Heritage (35mm Kodak, 120 Medium Format, Director Slate, Polaroid) & Minimal — tersedia langsung di Kamera (auto-stamp saat foto) maupun Gallery Editor',
              ]
            : const [
                'Watermark Frame Studio (12 Editorial & Film Styles): automatic iPhone/camera model detection (e.g. iPhone 14 Pro Max) + 2-line EXIF specs (24mm f/1.8 / 1/250s ISO 100) + White | Black | Glass themes',
                'Grouped into Signature Cinema (Classic Bar, Side Strip, Gallery Frame, Corner Glass), Film Heritage (35mm Kodak, 120 Medium Format, Director Slate, Polaroid) & Minimal — available both as live Camera auto-watermark and in Gallery Editor',
              ],
      ),
      (
        version: 'v3.4.0 PRO',
        tag: 'COLOR & PRO',
        items: isId
            ? const [
                'Rombak total 3D LUT Orange & Teal sesuai palet sinema asli (#FD5901/#F78104/#FAAB36 × #249EA0/#008083/#005F60) + 5 Film Stock Cool Non-Warm baru: Metro Teal Night, Blue Hour Rooftop, Nordic Slate, Tokyo Petrol 500T & Cool Chrome 100',
                'Kamera Pro Baru: tekan-tahan AE/AF LOCK + geser vertikal EV langsung di layar, Resep Cepat C1–C4 (tap muat, tahan simpan), Pin Favorit LUT (★), fokal lensa asli 13·24·35·48·77mm, Pause/Resume Video + Timecode SMPTE + sisa storage, Timelapse 4K (1s–10s), Live Split RAW|LUT & Zen Mode',
                'Gallery & Editor Baru: 4K Frame Grab langsung dari video, Signature Fotografer kustom permanen + EXIF otomatis pada Frame Vintage, serta 1-Tap Social Export Safe sRGB (IG 4:5, Reels 9:16, WA HD)',
              ]
            : const [
                'Overhauled 3D LUT Orange & Teal calibrated to exact cinema palette (#FD5901/#F78104/#FAAB36 × #249EA0/#008083/#005F60) + 5 new Cool/Non-Warm Film Stocks: Metro Teal Night, Blue Hour Rooftop, Nordic Slate, Tokyo Petrol 500T & Cool Chrome 100',
                'Pro Camera Upgrades: Long-Press AE/AF LOCK + vertical EV swipe on viewfinder, C1–C4 Film Recipes, Pin Favorite LUTs (★), true 13·24·35·48·77mm focal pills, Pause/Resume Video + SMPTE Timecode + storage estimate, 4K Timelapse (1s–10s), Live Split RAW|LUT & Zen Mode',
                'Gallery & Editor Upgrades: 4K Still Frame Grab from Video, saved custom Photographer Signature + auto-EXIF on Vintage Frames, and 1-Tap Safe sRGB Social Export (IG 4:5, Reels 9:16, WA HD)',
              ],
      ),
      (
        version: 'v3.3.0 PRO',
        tag: 'PURE ENGINE',
        items: isId
            ? const [
                'Fokus penuh ke 2 mode utama PHOTO & VIDEO yang super stabil, cepat, dan bebas error (hapus mode Portrait & Cinematic dari kamera beserta overhead sensor LiDAR/virtual camera)',
                'Lensa fisik 0.5× · 1× · 2× · 3× selalu terkunci murni tanpa pindah otomatis ke makro 14mm; efek blur/bokeh optik tetap tersedia di Gallery Photo Editor',
              ]
            : const [
                'Streamlined into a rock-solid, ultra-fast 2-mode Pro Cinema Camera (PHOTO | VIDEO), removing Portrait & Cinematic modes along with LiDAR/virtual-camera overhead',
                'Discrete physical lenses (0.5× · 1× · 2× · 3×) always stay cleanly locked with zero macro hijack; optical Lens Blur / Bokeh remains available in the Gallery Photo Editor',
              ],
      ),
      (
        version: 'v3.2.0 PRO',
        tag: 'LANDSCAPE',
        items: isId
            ? const [
                'Fix mode Landscape miring 90°: rotasi otomatis 4 arah real-time untuk preview kamera, sensor LiDAR, hasil foto/video, dan titik tap-to-focus',
                'Rombak total UI Landscape 3 kolom ala Blackmagic Camera (Rail Kiri: Grid/Flash/Timer/HL/180°, Tengah: Viewfinder bebas hambatan + pill Lensa/Mode/LUT lipat, Rail Kanan: Shutter jempol + M + Flip + Galeri) aman dari Dynamic Island & nol tombol bertumpuk',
              ]
            : const [
                'Fixed sideways 90° Landscape camera preview: full real-time 4-orientation tracking for live preview, LiDAR depth, still/video capture, and tap-to-focus coordinates',
                'Complete 3-column Pro Landscape UI redesign (Left Tools Rail, Unobstructed Center Viewfinder + collapsible LUT tray, Right Thumb Shutter Grip) with Dynamic Island SafeArea and zero overlapping controls',
              ],
      ),
      (
        version: 'v3.1.3 PRO',
        tag: 'RECOVERY',
        items: isId
            ? const [
                'Fix error no_frames / kamera berhenti setelah putar preview video (hapus bentrok AVAudioRecorder kedua & auto-resume sesi kamera saat kembali dari Preview/Galeri atau selesai interupsi iOS)',
                'Upgrade bokeh Cinematic f/1.4–f/2.0 lebih creamy di latar belakang jauh sambil menjaga tepi subjek tetap super tajam',
              ]
            : const [
                'Fixed no_frames / stalled camera after returning from video preview (removed competing AVAudioRecorder & added automatic AVCaptureSession recovery on interruption/route return)',
                'Enhanced Cinematic Video f/1.4–f/2.0 deep background creaminess while keeping razor-sharp subject edges',
              ],
      ),
      (
        version: 'v3.1.2 PRO',
        tag: 'DOF & AF',
        items: isId
            ? const [
                'Fix Cinematic Video blur memotong objek dekat (kurva LiDAR DOF dilebarkan hingga 28 cm + feather 5px agar gelas/objek utuh tajam dari atas ke bawah)',
                'Aktifkan Smooth Continuous Autofocus otomatis saat masuk mode Video/Cinematic (lensa langsung tajam dari detik ke-0 tanpa perlu tap dulu)',
              ]
            : const [
                'Refined Cinematic Video LiDAR DOF curve (uncapped down to 28cm + softer 5px mask feather so close subjects stay sharp top-to-bottom with zero slice line)',
                'Enabled instant Smooth Continuous Autofocus on Video/Cinematic entry so the lens locks sharp from frame 1',
              ],
      ),
      (
        version: 'v3.1.1 PRO',
        tag: 'ROTATION & REC',
        items: isId
            ? const [
                'Fix Portrait Photo miring 90° & ketarik (apply EXIF orientation asli pada output Apple CIDepthBlurEffect)',
                'Fix gagal rekam Cinematic & error "Recording already active" (pisah delegate LiDAR depth dari videoOutput agar 24fps & LiDAR 30fps tidak deadlock + auto-reset watchdog)',
              ]
            : const [
                'Fixed Portrait Photo rotated 90° and stretched (properly applies EXIF orientation to Apple CIDepthBlurEffect output)',
                'Fixed Cinematic Video recording failure & "Recording already active" lock by decoupling LiDAR depth delegate from videoOutput (zero 24fps-vs-30fps deadlock) + auto-reset watchdog',
              ],
      ),
      (
        version: 'v3.1.0 PRO',
        tag: 'LiDAR & SPEED',
        items: isId
            ? const [
                'Fix Portrait Photo anti-loncat lensa 14mm makro: kunci sensor Hardware LiDAR 24mm + autofocus plane CIDepthBlurEffect asli',
                'Fix Cinematic Video LiDAR Z-Depth aktif 100% (format 1080p inputPriority + DisparityFloat32, auto-track subjek & bokeh optik 2-tier progresif)',
                'Fix stabilizer delay video: ganti mode .cinematic (delay ~0.8s) ke .standard (OIS+EIS zero-delay)',
                'Fix lag saat pertama buka aplikasi: bangun LUT 3D asinkron di background, pasang mikrofon hanya saat mode Video, dan paralelkan init Dart',
              ]
            : const [
                'Fixed Portrait Photo 14mm UltraWide macro hijack: prioritizes dedicated 24mm LiDAR depth camera & preserves native CIDepthBlurEffect AF plane',
                'Fixed Cinematic Video hardware LiDAR depth stream via explicit inputPriority 1080p DisparityFloat32 format + live subject auto-tracking & 2-tier progressive bokeh',
                'Eliminated ~0.8s video stabilizer preview lag by switching from .cinematic buffering to zero-delay .standard OIS+EIS',
                'Eliminated cold-launch lag via async background 3D LUT build, lazy microphone session attach, and parallel Dart startup',
              ],
      ),
      (
        version: 'v3.0.1 PRO',
        tag: '60FPS FIX',
        items: isId
            ? const [
                'Fix preview kamera patah-patah & berat: Zero-Copy IOSurface 60fps pass-through (< 0.1ms/frame) untuk viewfinder standar',
                'Dedicated 8-bit Metal previewContext tanpa Lanczos/RGBAh (10× lebih ringan & mulus di Live Metal LUT dan Cinematic Video)',
                'Matikan buffer stabilisasi video di mode Foto/Portrait agar viewfinder zero-latency',
              ]
            : const [
                'Fixed choppy/heavy camera preview via Zero-Copy IOSurface 60fps pass-through (< 0.1ms/frame) for standard viewfinder',
                'Added dedicated 8-bit Metal previewContext without RGBAh/Lanczos overhead (~10× faster Live Metal LUT & Cinematic Video)',
                'Disabled multi-frame video stabilization latency on Photo & Portrait viewfinders',
              ],
      ),
      (
        version: 'v3.0.0 PRO',
        tag: 'NATIVE ENGINE',
        items: isId
            ? const [
                'Mesin Kamera 100% Native Swift (AVFoundation + Metal GPU 60fps), tanpa plugin kamera Flutter',
                'Mode PORTRAIT pakai Sensor Hardware LiDAR / TripleCamera + Apple CIDepthBlurEffect asli (bokeh optik alami tanpa halo cat air)',
                'Mode CINEMATIC Video pakai Hardware LiDAR Z-Depth real-time + Smooth Rack Focus ke objek apa pun (tanpa patah-patah)',
                'Rekam Video + Audio dalam 1 sesi tunggal (tidak lagi terputus di 0.1 detik, simpan instan HEVC Display P3 + AAC 192kbps)',
                'Manajemen RAM super aman (autoreleasepool + CIContext.clearCaches) — anti hang / Jetsam OOM meski foto 48MP berulang kali',
              ]
            : const [
                '100% Native Swift Single-Session Camera Engine (AVFoundation + 60fps Metal GPU), completely removing the Flutter camera plugin',
                'True Hardware LiDAR / TripleCamera PORTRAIT Photo depth via Apple CIDepthBlurEffect (natural optical falloff, zero watercolor halo)',
                'True Hardware LiDAR Z-Depth CINEMATIC Video with smooth real-time Rack Focus on any subject and stutter-free recording',
                'Unified single-session Video + Audio recording (fixes 0.125s cutoff, instant Display P3 HEVC + 192kbps AAC save)',
                'Ultra-safe RAM pipeline (autoreleasepool + CIContext.clearCaches) preventing Jetsam OOM hangs across consecutive 48MP captures',
              ],
      ),
      (
        version: 'v2.4.1 PRO',
        tag: 'DEPTH FIX',
        items: isId
            ? const [
                'Fix Portrait Photo pakai Hardware LiDAR/Dual-Cam Depth (Apple CIDepthBlurEffect) agar bokeh alami tanpa halo cat air',
                'Fix Mode Cinematic Video patah-patah & hang (0.25× GPU blur, Vision .fast & async writer queue 1080p P3 HEVC)',
                'Foto standar kembali 100% tajam tanpa blur tepi tambahan + Deep Shadow bersih 0% grain',
              ]
            : const [
                'Fixed Portrait Photo to use real Hardware LiDAR/Dual-Cam Depth (Apple CIDepthBlurEffect) for natural optical falloff with zero watercolor halos',
                'Fixed Cinematic Video stutter & freeze (fast 0.25× GPU blur, .fast Vision segmentation & non-blocking async HEVC writer)',
                'Restored razor-sharp native Photo edge fidelity with clean 0%-grain deep shadows',
              ],
      ),
      (
        version: 'v2.4.0 PRO',
        tag: '48MP & BOKEH',
        items: isId
            ? const [
                'Deep Shadow jauh lebih bersih (0% grain di hitam pekat + Shadow-Only Chroma NR)',
                'Auto-Defringe optik & HEIF 10-Bit P3 efisien (~4–5 MB, kualitas 10-bit tetap penuh)',
                'Mode 48MP HI-RES (bypass Quad-Bayer / ProRAW 48MP) & tombol lensa 2× (48mm crop murni)',
                'Mode PORTRAIT (Foto Bokeh Optik f/1.4–f/16 via Vision AI + Film LUT & 10-Bit P3)',
                'Mode CINEMATIC (Video Bokeh Real-Time f/1.4–f/16 + Smooth Rack Focus + Direct 10-Bit P3 HEVC)',
              ]
            : const [
                'Cleaner deep shadows (0% ink-black grain + Shadow-Only Chroma Denoise)',
                'Optical micro-defringe & efficient 10-Bit Display P3 HEIF (~4–5 MB master)',
                '48MP HI-RES sensor bypass (ProRAW / Quad-Bayer 48MP) & 2× (48mm lossless crop) lens pill',
                'PORTRAIT Photo Mode (f/1.4–f/16 Optical Disc Bokeh via Vision Neural Engine + Film LUT)',
                'CINEMATIC Video Mode (Real-Time f/1.4–f/16 Bokeh + Smooth Rack Focus + 10-Bit P3 HEVC)',
              ],
      ),
      (
        version: 'v2.3.0 PRO',
        tag: 'OUTPUT & AI',
        items: isId
            ? const [
                'Fix Live Metal LUT layar hitam saat zoom 2× / pindah lensa',
                'Ekspor Master 10-Bit Display P3 HEIF & ACES Filmic Highlight Roll-Off',
                'Process Zero Night Stack (fusi 3× Bayer RAW 16-bit tanpa efek minyak)',
                'Silver-Halide Grain berbasis luminansi, Color Density & Skin Protection',
                'Offline Vision AI Smart Masking (+ Subject AI & + Sky / BG AI)',
                'Ekspor 3D LUT (.cube 33³) dari Editor langsung ke Kamera atau Share',
                'Bingkai Film Vintage (Leica, Dark Matte, 35mm, Polaroid) + EXIF & Tanggal',
                'Gallery Video Poster Thumbnail, Edit Massal, Timeline Scrub & Info EXIF',
                'Self-Timer (3s/10s), Shutter Tombol Volume/Bluetooth & Pemilih Mic Eksternal',
              ]
            : const [
                'Fixed Live Metal LUT black screen when zooming 2× or switching lenses',
                '10-Bit Display P3 HEIF export & ACES/AgX Filmic Highlight Roll-Off',
                'Process Zero Night Stack (3× 16-bit Bayer RAW fusion, zero Smart HDR oil)',
                'Luminance-weighted Silver-Halide Grain, Color Density & Skin Protection',
                'Offline Vision AI Smart Masking (+ Subject AI & + Sky / BG AI)',
                'Export 33³ .cube 3D LUT from Editor straight to Camera or Share',
                'Vintage Film Borders (Leica, Dark Matte, 35mm, Polaroid) + EXIF & Date Stamp',
                'Gallery Video Poster Thumbnails, Batch Edit, Live Video Scrub & EXIF Specs',
                'Self-Timer (3s/10s), Volume/Bluetooth Remote Shutter & External Mic Picker',
              ],
      ),
      (
        version: 'v2.2.0 PRO',
        tag: 'UI & OPENFILM',
        items: isId
            ? const [
                'Rombak UI Pro Obsidian Matte × Cinema Amber & auto-bahasa OS (ID/EN)',
                'Multi-Select Gallery (Hapus & Simpan Massal) & Rasio Frame Vintage (1:1–XPan)',
                'Live Metal 60fps LUT Viewfinder, Direct HEVC LUT Rec & Simpan RAW DNG',
                'Multi-Log IDT (Apple/S-Log3/D-Log M/C-Log3/F-Log2), Color Match & 3-Mode Scopes',
                'DOP Overlays (Focus Peaking, Zebra, False Color, Horizon, Audio dB, Live Scope)',
              ]
            : const [
                'Pro Obsidian Matte × Cinema Amber UI redesign with OS language detection',
                'Gallery Multi-Select Batch Delete/Save & Vintage Frame Ratios (1:1–XPan)',
                'Live Metal 60fps LUT Viewfinder, Direct HEVC LUT Rec & Save DNG RAW',
                'Multi-Log IDT (Apple/S-Log3/D-Log M/C-Log3/F-Log2), Color Match & 3-Mode Scopes',
                'DOP Overlays (Focus Peaking, Zebra, False Color, Horizon, Audio dB, Live Scope)',
              ],
      ),
      (
        version: 'v2.1.0 PRO',
        tag: 'EDITOR & RAW',
        items: isId
            ? const [
                'Process Zero Bayer RAW pipeline anti oil-painting + Optical Multi-Lens',
                'Editor 16-bit lengkap ala Lightroom (Kurva, 8-band HSL, 3-Way Grading, Bokeh, Mask)',
                'Undo/Redo 40 langkah, Auto Tone, Copy/Paste Edit & Simpan Preset',
              ]
            : const [
                'Process Zero Bayer RAW capture pipeline + Optical Multi-Lens switcher',
                'Full 16-bit Lightroom-class editor (Curves, 8-band HSL, 3-Way Wheels, Bokeh, Masks)',
                '40-step Undo/Redo, Auto Tone, Copy/Paste Settings & Saved Presets',
              ],
      ),
      (
        version: 'v2.0.0 PRO',
        tag: 'CORE ENGINE',
        items: isId
            ? const [
                '18 Stok Film 33³ Core Image native + Impor LUT .cube',
                'Kontrol manual sensor penuh (Shutter, ISO, WB Kelvin, Focus) & 180° Rule',
                'Apple Log, ProRes 422 10-bit, dan Impor Media dari Apple Photos',
              ]
            : const [
                '18 Native 33³ Core Image Film Stocks + Custom .cube LUT Import',
                'Full manual sensor controls (Shutter, ISO, WB Kelvin, Focus) & 180° Rule',
                'Apple Log, ProRes 422 10-bit & Apple Photos Media Import',
              ],
      ),
    ];

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppTheme.surfaceDark,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (sheetCtx) => SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(sheetCtx).size.height * 0.78,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 10),
              Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.white24,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 14, 14, 10),
                child: Row(
                  children: [
                    const Icon(
                      Icons.history_rounded,
                      color: AppTheme.cinemaAmber,
                      size: 18,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      s.changelogTitle,
                      style: const TextStyle(
                        color: AppTheme.textPrimary,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 1.1,
                      ),
                    ),
                    const Spacer(),
                    IconButton(
                      icon: const Icon(
                        Icons.close_rounded,
                        color: AppTheme.textSecondary,
                        size: 20,
                      ),
                      onPressed: () => Navigator.of(sheetCtx).pop(),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1, thickness: 0.7, color: AppTheme.hairline),
              Flexible(
                child: ListView.separated(
                  padding: const EdgeInsets.fromLTRB(18, 14, 18, 22),
                  itemCount: releases.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 16),
                  itemBuilder: (_, idx) {
                    final rel = releases[idx];
                    return Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: AppTheme.cardDark,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: idx == 0
                              ? AppTheme.cinemaAmber.withValues(alpha: 0.45)
                              : AppTheme.hairline,
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Text(
                                rel.version,
                                style: AppTheme.monoStyle(
                                  color: idx == 0
                                      ? AppTheme.cinemaAmber
                                      : AppTheme.textPrimary,
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 7,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: idx == 0
                                      ? AppTheme.cinemaAmber
                                          .withValues(alpha: 0.16)
                                      : Colors.white.withValues(alpha: 0.06),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  rel.tag,
                                  style: TextStyle(
                                    color: idx == 0
                                        ? AppTheme.cinemaAmber
                                        : AppTheme.textSecondary,
                                    fontSize: 9,
                                    fontWeight: FontWeight.w800,
                                    letterSpacing: 0.6,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          for (final line in rel.items)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 5),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Padding(
                                    padding: EdgeInsets.only(top: 5, right: 8),
                                    child: Icon(
                                      Icons.circle,
                                      size: 4.5,
                                      color: AppTheme.cinemaAmber,
                                    ),
                                  ),
                                  Expanded(
                                    child: Text(
                                      line,
                                      style: const TextStyle(
                                        color: AppTheme.textSecondary,
                                        fontSize: 11.5,
                                        height: 1.4,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = AppStrings.of(context);
    final license = ref.watch(licenseProvider);

    return Scaffold(
      backgroundColor: AppTheme.backgroundBlack,
      appBar: AppBar(
        backgroundColor: AppTheme.backgroundBlack,
        title: Text(s.aboutApp.toUpperCase()),
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
          children: [
            // Hero Brand Card
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
              decoration: BoxDecoration(
                color: AppTheme.surfaceDark,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: AppTheme.hairline),
              ),
              child: Column(
                children: [
                  Container(
                    width: 64,
                    height: 64,
                    decoration: BoxDecoration(
                      color: AppTheme.cinemaAmber.withValues(alpha: 0.14),
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: AppTheme.cinemaAmber.withValues(alpha: 0.7),
                        width: 1.4,
                      ),
                    ),
                    child: const Icon(
                      Icons.camera_rounded,
                      color: AppTheme.cinemaAmber,
                      size: 32,
                    ),
                  ),
                  const SizedBox(height: 14),
                  const Text(
                    'CineLens iOS',
                    style: TextStyle(
                      color: AppTheme.textPrimary,
                      fontSize: 20,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.4,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    s.isId
                        ? 'Kamera Sinema 16-Bit & Studio Color Grading'
                        : '16-Bit Cinema Camera & Color Grading Studio',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: AppTheme.textSecondary,
                      fontSize: 12,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: AppTheme.cinemaAmber.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(
                        color: AppTheme.cinemaAmber.withValues(alpha: 0.45),
                      ),
                    ),
                    child: Text(
                      'v$appVersion',
                      style: AppTheme.monoStyle(
                        color: AppTheme.cinemaAmber,
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),

            // Founder Pass / Offline License Key & Crowdfunding Card
            InkWell(
              onTap: () {
                HapticFeedback.selectionClick();
                showLicenseActivationSheet(context);
              },
              borderRadius: BorderRadius.circular(14),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                decoration: BoxDecoration(
                  color: license.isPro
                      ? AppTheme.cinemaAmber.withValues(alpha: 0.12)
                      : AppTheme.surfaceDark,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: AppTheme.cinemaAmber.withValues(
                      alpha: license.isPro ? 0.75 : 0.45,
                    ),
                    width: license.isPro ? 1.2 : 1.0,
                  ),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        color: AppTheme.cinemaAmber.withValues(alpha: 0.18),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Icon(
                        license.isPro
                            ? CupertinoIcons.checkmark_seal_fill
                            : Icons.workspace_premium_rounded,
                        color: AppTheme.cinemaAmber,
                        size: 19,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            license.isPro
                                ? (license.holderName != null &&
                                        license.holderName!.isNotEmpty
                                    ? '${license.tier.badgeLabel} · ${license.holderName}'
                                    : license.tier.badgeLabel)
                                : (s.isId
                                    ? 'Aktivasi License Key / Founder Pass'
                                    : 'Activate License Key / Founder Pass'),
                            style: const TextStyle(
                              color: AppTheme.cinemaAmber,
                              fontSize: 13,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            license.isPro
                                ? (license.licenseKey ?? 'Lifetime PRO Unlocked')
                                : (s.isId
                                    ? 'Dukung Crowdfunding App Store di lynk.id/wisnu135'
                                    : 'Support App Store launch at lynk.id/wisnu135'),
                            style: const TextStyle(
                              color: AppTheme.textSecondary,
                              fontSize: 10.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Icon(
                      Icons.chevron_right_rounded,
                      color: AppTheme.cinemaAmber,
                      size: 20,
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),

            // Collapsible Changelog Action Button (details shown only on tap)
            InkWell(
              onTap: () => _showChangelogSheet(context, s),
              borderRadius: BorderRadius.circular(14),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                decoration: BoxDecoration(
                  color: AppTheme.surfaceDark,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: AppTheme.cinemaAmber.withValues(alpha: 0.4),
                  ),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: AppTheme.cinemaAmber.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(9),
                      ),
                      child: const Icon(
                        Icons.history_rounded,
                        color: AppTheme.cinemaAmber,
                        size: 18,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            s.changelogBtn,
                            style: const TextStyle(
                              color: AppTheme.textPrimary,
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'v$appVersion · ${s.isId ? 'Ketuk untuk detail pembaruan' : 'Tap to view release notes'}',
                            style: const TextStyle(
                              color: AppTheme.textSecondary,
                              fontSize: 10.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Icon(
                      Icons.chevron_right_rounded,
                      color: AppTheme.cinemaAmber,
                      size: 20,
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 14),

            // Developer Card
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: AppTheme.surfaceDark,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: AppTheme.hairline),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'DEVELOPER',
                    style: TextStyle(
                      color: AppTheme.textSecondary,
                      fontSize: 10,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 1.1,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      CircleAvatar(
                        radius: 21,
                        backgroundColor:
                            AppTheme.cinemaAmber.withValues(alpha: 0.16),
                        child: Text(
                          'WS',
                          style: AppTheme.monoStyle(
                            color: AppTheme.cinemaAmber,
                            fontSize: 13.5,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              developerName,
                              style: TextStyle(
                                color: AppTheme.textPrimary,
                                fontSize: 14,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              s.isId
                                  ? 'Kreator & Pengembang CineLens iOS'
                                  : 'Creator & Developer of CineLens iOS',
                              style: const TextStyle(
                                color: AppTheme.textSecondary,
                                fontSize: 11.5,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),

            // Support & Feedback Card
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: AppTheme.surfaceDark,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: AppTheme.hairline),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    s.supportTitle,
                    style: const TextStyle(
                      color: AppTheme.textSecondary,
                      fontSize: 10,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 1.1,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      const Icon(
                        Icons.mail_outline_rounded,
                        color: AppTheme.cinemaAmber,
                        size: 16,
                      ),
                      const SizedBox(width: 8),
                      Text(
                        supportEmail,
                        style: AppTheme.monoStyle(
                          color: AppTheme.textPrimary,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () => _copyEmail(context, s),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: AppTheme.textPrimary,
                            side: const BorderSide(color: AppTheme.hairline),
                            padding: const EdgeInsets.symmetric(vertical: 10),
                          ),
                          icon: const Icon(Icons.copy_rounded, size: 15),
                          label: Text(
                            s.copyEmail,
                            style: const TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: () => _sendFeedback(s),
                          style: FilledButton.styleFrom(
                            backgroundColor: AppTheme.cinemaAmber,
                            foregroundColor: Colors.black,
                            padding: const EdgeInsets.symmetric(vertical: 10),
                          ),
                          icon: const Icon(Icons.send_rounded, size: 15),
                          label: Text(
                            s.sendFeedback,
                            style: const TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
