// lib/core/routing/capture_args.dart

import 'dart:typed_data';

import '../../features/cinema_camera/domain/entities/captured_media.dart';
import '../../features/cinema_camera/domain/entities/cinema_tone.dart';

enum MediaCaptureType { photo, video }

/// Extra payload used by the `/preview` route.
class CapturedPreviewArgs {
  final MediaCaptureType mediaType;
  final Uint8List? imageBytes;
  final String? imageFilePath;
  final String? videoFilePath;
  final CinemaTone tone;
  final double intensity;
  final bool isAnamorphic;
  final String? mediaId;
  final List<CapturedMedia>? galleryItems;
  final int initialIndex;
  final bool isPostCapture;

  const CapturedPreviewArgs.photo({
    required Uint8List this.imageBytes,
    this.imageFilePath,
    required this.tone,
    required this.intensity,
    required this.isAnamorphic,
    this.mediaId,
    this.isPostCapture = true,
  })  : mediaType = MediaCaptureType.photo,
        videoFilePath = null,
        galleryItems = null,
        initialIndex = 0;

  /// Same as [CapturedPreviewArgs.photo] but reads the still from disk, which
  /// is what the gallery uses to avoid loading every capture into memory.
  const CapturedPreviewArgs.photoFile({
    required String this.imageFilePath,
    required this.tone,
    required this.intensity,
    required this.isAnamorphic,
    this.mediaId,
    this.isPostCapture = false,
  })  : mediaType = MediaCaptureType.photo,
        imageBytes = null,
        videoFilePath = null,
        galleryItems = null,
        initialIndex = 0;

  const CapturedPreviewArgs.video({
    required String this.videoFilePath,
    required this.tone,
    required this.intensity,
    required this.isAnamorphic,
    this.mediaId,
    this.isPostCapture = true,
  })  : mediaType = MediaCaptureType.video,
        imageBytes = null,
        imageFilePath = null,
        galleryItems = null,
        initialIndex = 0;

  /// Opens the swipeable full-screen gallery viewer starting at [initialIndex].
  CapturedPreviewArgs.gallery({
    required List<CapturedMedia> items,
    required int index,
    required this.tone,
  })  : galleryItems = items,
        initialIndex = items.isEmpty ? 0 : index.clamp(0, items.length - 1),
        isPostCapture = false,
        mediaType = (items.isNotEmpty &&
                items[index.clamp(0, items.length - 1)].isVideo)
            ? MediaCaptureType.video
            : MediaCaptureType.photo,
        imageBytes = null,
        imageFilePath = (items.isNotEmpty &&
                !items[index.clamp(0, items.length - 1)].isVideo)
            ? items[index.clamp(0, items.length - 1)].path
            : null,
        videoFilePath = (items.isNotEmpty &&
                items[index.clamp(0, items.length - 1)].isVideo)
            ? items[index.clamp(0, items.length - 1)].path
            : null,
        intensity = items.isNotEmpty
            ? items[index.clamp(0, items.length - 1)].intensity
            : 1.0,
        isAnamorphic = items.isNotEmpty &&
            items[index.clamp(0, items.length - 1)].isAnamorphic,
        mediaId =
            items.isNotEmpty ? items[index.clamp(0, items.length - 1)].id : null;
}

/// Extra payload used by the `/editor` route.
///
/// The editor only needs the file on disk; the native Core Image pipeline
/// decodes it, so a 4K clip never has to fit in Dart memory.
class PhotoEditorArgs {
  final String path;
  final bool isVideo;

  /// Tone that was already baked into the capture, shown as a hint so the user
  /// does not double-grade a CineLens shot by stacking the same stock twice.
  final String bakedToneName;

  const PhotoEditorArgs({
    required this.path,
    required this.isVideo,
    this.bakedToneName = '',
  });
}
