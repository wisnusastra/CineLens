import 'package:flutter/services.dart';

class AppConstants {
  AppConstants._();

  static const String appName = 'CineLens iOS';
  static const String albumName = 'CineLens Cinema';
  static const String prefSelectedToneId = 'selected_cinema_tone_id';
  static const String prefToneIntensity = 'selected_cinema_intensity';
  static const String prefCustomTonesJson = 'custom_cinema_tones_json';
  static const String prefCaptureResolution = 'capture_resolution_preset';
  static const String prefCaptureFrameRate = 'capture_frame_rate';
  static const String prefMediaLibraryJson = 'captured_media_library_json';
  static const String prefFilmLookJson = 'film_look_json';
  static const String prefBakeLookIntoProRes = 'bake_look_into_prores';
  static const String prefToneIntensityFullV2 = 'tone_intensity_full_v2';
  static const String prefProcessZeroRaw = 'process_zero_raw_photo';
  static const String prefAnamorphicCrop = 'anamorphic_true_crop';
  static const String prefAnamorphicDesqueeze = 'anamorphic_desqueeze_factor';
  static const String prefHighlightMetering = 'highlight_weighted_metering';
  static const String prefFrameFormat = 'camera_frame_format_v1';
  static const String prefSaveDngRaw = 'save_dng_raw_v1';
  static const String prefDirectLutRecording = 'direct_lut_recording_v1';
  static const String prefLiveMetalPreview = 'live_metal_preview_v1';
  static const String prefHeif10Bit = 'heif_10bit_p3_v1';
  static const String prefNightStack = 'process_zero_night_stack_v1';
  static const String prefVolumeShutter = 'hardware_volume_shutter_v1';
  static const String prefTimerSeconds = 'camera_timer_seconds_v1';
  static const String prefHiRes48MP = 'camera_hires_48mp_v1';
  static const String prefApertureFStop = 'camera_aperture_fstop_v1';
  static const String prefFavoriteToneIds = 'favorite_cinema_tone_ids_v1';
  static const String prefCameraRecipesJson = 'camera_recipes_c1_c4_v1';
  static const String prefPhotographerSignature = 'photographer_signature_v1';
  static const String prefCameraWatermarkStyle = 'camera_watermark_style_v1';
  static const String prefCameraWatermarkTheme = 'camera_watermark_theme_v1';
  static const String prefCameraWatermarkDateStamp =
      'camera_watermark_date_stamp_v1';
  static const String prefAntiFlickerMode = 'camera_anti_flicker_mode_v1';
  static const String prefAutoPreviewAfterCapture = 'camera_auto_preview_v1';
  static const String prefZebraMode = 'dop_zebra_mode_v1';
  static const String prefZebraThreshold = 'dop_zebra_threshold_v1';
  static const String prefFalseColorPreLut = 'dop_false_color_pre_lut_v1';
  static const String prefPeakingColor = 'dop_peaking_color_v1';
  static const String prefPeakingSensitivity = 'dop_peaking_sensitivity_v1';
  static const String prefVideoStabilizationMode = 'video_stabilization_mode_v1';
  static const String prefGeometricDistortion = 'lens_geometric_distortion_v1';
  static const String prefOpenGateDualGuide = 'open_gate_dual_guide_v1';
  static const String prefVideoCodec = 'video_codec_v1';
  static const String prefBitrateTier = 'video_bitrate_tier_v1';
  static const String prefCineLogEnabled = 'cinelog_curve_enabled_v1';
  static const String prefLutPrecisionMaster = 'lut_precision_65_master_v1';
  static const String prefLutDitherEnabled = 'lut_8bit_dither_v1';
  static const String prefAudioFormat = 'video_audio_format_v1';
  static const String prefAudioStereo = 'video_audio_stereo_v1';
  static const String prefGyroflowEnabled = 'gyroflow_gcsv_sidecar_v1';
  static const String prefZoomRampSpeed = 'zoom_ramp_speed_v1';
  static const String prefFocusPullDuration = 'focus_pull_duration_v1';

  /// Set once the first-install opening clip has been shown. Keeping this as a
  /// versioned key means a future opening can be shown again if needed.
  static const String prefOpeningSeen = 'opening_video_seen_v1';
  static const String videoGraderChannel = 'com.cinelens.ios/video_grader';

  static const int presetJsonSchemaVersion = 1;
  static const double anamorphicAspectRatio = 2.39;
  static const int cinemaTargetFps = 24;

  /// Folder inside the app documents directory that keeps a local copy of
  /// every capture so the in-app gallery works without Photos permission.
  static const String mediaFolderName = 'cinelens_media';

  /// Folder that keeps imported `.cube` LUTs as raw RGBA float cubes.
  static const String lutFolderName = 'cinelens_luts';

  /// How many captures the gallery index keeps. Older entries are pruned from
  /// the index (and their files deleted) so preferences cannot grow forever.
  static const int maxGalleryEntries = 300;

  /// Orientations the app is allowed to rotate into.
  ///
  /// Keep this in sync with `UISupportedInterfaceOrientations` in
  /// `ios/Runner/Info.plist`; iOS intersects both lists.
  static const List<DeviceOrientation> supportedOrientations = [
    DeviceOrientation.portraitUp,
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ];

  static const List<DeviceOrientation> portraitOnly = [
    DeviceOrientation.portraitUp,
  ];

  static const List<DeviceOrientation> landscapeOnly = [
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ];
}
