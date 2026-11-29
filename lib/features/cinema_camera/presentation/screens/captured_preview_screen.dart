import 'dart:io';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:video_player/video_player.dart';

import '../../../../core/l10n/app_strings.dart';
import '../../../../core/routing/capture_args.dart';
import '../../../../core/theme/app_theme.dart';
import '../providers/cinema_camera_provider.dart';
import '../widgets/media_specs_sheet.dart';

class CapturedPreviewScreen extends ConsumerStatefulWidget {
  final CapturedPreviewArgs args;

  const CapturedPreviewScreen({super.key, required this.args});

  @override
  ConsumerState<CapturedPreviewScreen> createState() =>
      _CapturedPreviewScreenState();
}

class _CapturedPreviewScreenState extends ConsumerState<CapturedPreviewScreen> {
  VideoPlayerController? _videoController;
  bool _isVideoReady = false;
  bool _isInitializingVideo = false;
  bool _isGrabbingFrame = false;
  bool _isMuted = false;
  bool _didEdit = false;
  String? _videoError;

  bool get _isVideo => widget.args.mediaType == MediaCaptureType.video;

  String? get _editablePath =>
      _isVideo ? widget.args.videoFilePath : widget.args.imageFilePath;

  @override
  void initState() {
    super.initState();
    if (_isVideo && widget.args.videoFilePath != null) {
      _initVideoPlayer(widget.args.videoFilePath!);
    }
  }

  @override
  void dispose() {
    _videoController?.pause();
    _videoController?.dispose();
    _videoController = null;
    super.dispose();
  }

  Future<void> _initVideoPlayer(String path) async {
    if (_isInitializingVideo) return;
    _isInitializingVideo = true;

    final previous = _videoController;
    _videoController = null;

    if (mounted) {
      setState(() {
        _isVideoReady = false;
        _videoError = null;
      });
    }

    try {
      await previous?.pause();
      await previous?.dispose();
    } catch (_) {}

    final controller = VideoPlayerController.file(File(path));
    try {
      await controller.initialize();
      if (!mounted) {
        await controller.dispose();
        return;
      }
      await controller.setVolume(_isMuted ? 0.0 : 1.0);
      await controller.setLooping(true);
      await controller.play();

      if (!mounted) {
        await controller.pause();
        await controller.dispose();
        return;
      }
      setState(() {
        _videoController = controller;
        _isVideoReady = true;
        _videoError = null;
      });
    } catch (error) {
      await controller.dispose();
      if (!mounted) return;
      setState(() {
        _videoController = null;
        _isVideoReady = false;
        _videoError = _describeVideoError(error);
      });
    } finally {
      _isInitializingVideo = false;
    }
  }

  String _describeVideoError(Object error) {
    final text = error.toString();
    return text.startsWith('Exception: ') ? text.substring(11) : text;
  }

  void _close() {
    _videoController?.pause();
    context.pop(_didEdit ? true : null);
  }

  Future<void> _grabVideoFrame() async {
    final path = widget.args.videoFilePath;
    if (path == null || _isGrabbingFrame) return;
    setState(() => _isGrabbingFrame = true);
    try {
      final timeMs = _videoController?.value.position.inMilliseconds ?? 0;
      final repo = ref.read(cinemaCameraRepositoryProvider);
      final bytes = await repo.extractVideoFrame(path: path, timeMs: timeMs);
      await repo.storePhoto(
        jpegBytes: bytes,
        toneId: widget.args.tone.id,
        toneName: '${widget.args.tone.name} (4K Frame)',
        intensity: widget.args.intensity,
        isAnamorphic: widget.args.isAnamorphic,
      );
      var savedToPhotos = false;
      try {
        await repo.saveImageToIosGallery(bytes);
        savedToPhotos = true;
      } catch (_) {}
      if (!mounted) return;
      setState(() => _didEdit = true);
      final s = AppStrings.of(context);
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              savedToPhotos
                  ? (s.isId
                      ? 'Frame 4K disimpan ke Galeri & Apple Photos.'
                      : '4K Frame saved to Gallery & Apple Photos.')
                  : (s.isId
                      ? 'Frame 4K disimpan ke Galeri CineLens.'
                      : '4K Frame saved to CineLens Gallery.'),
              style: const TextStyle(fontSize: 12),
            ),
            backgroundColor: AppTheme.cardDark,
            behavior: SnackBarBehavior.floating,
          ),
        );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              'Gagal ambil frame: ${_describeVideoError(error)}',
              style: const TextStyle(fontSize: 12),
            ),
            backgroundColor: AppTheme.cinemaRed,
            behavior: SnackBarBehavior.floating,
          ),
        );
    } finally {
      if (mounted) setState(() => _isGrabbingFrame = false);
    }
  }

  Future<void> _openEditor() async {
    final path = _editablePath;
    if (path == null) return;

    _videoController?.pause();
    final edited = await context.push<bool>(
      '/editor',
      extra: PhotoEditorArgs(
        path: path,
        isVideo: _isVideo,
        bakedToneName: widget.args.tone.name,
      ),
    );
    if (!mounted) return;
    if (edited == true) {
      setState(() => _didEdit = true);
      final s = AppStrings.of(context);
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              s.isId ? 'Hasil edit disimpan.' : 'Edited copy saved.',
              style: const TextStyle(fontSize: 12),
            ),
            backgroundColor: AppTheme.cardDark,
            behavior: SnackBarBehavior.floating,
          ),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context);

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _close();
      },
      child: Scaffold(
      backgroundColor: AppTheme.backgroundBlack,
      appBar: AppBar(
        backgroundColor: AppTheme.backgroundBlack,
        leading: IconButton(
          icon: const Icon(CupertinoIcons.back, color: Colors.white),
          onPressed: _close,
        ),
        title: Text(_isVideo ? s.video : s.photo),
        actions: [
          if (_editablePath != null) ...[
            if (_isVideo)
              IconButton(
                icon: _isGrabbingFrame
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: AppTheme.cinemaAmber,
                        ),
                      )
                    : const Icon(
                        Icons.photo_camera_back_rounded,
                        color: AppTheme.cinemaAmber,
                        size: 20,
                      ),
                tooltip: '4K Frame Grab',
                onPressed: _isGrabbingFrame ? null : _grabVideoFrame,
              ),
            IconButton(
              icon: const Icon(
                Icons.info_outline_rounded,
                color: AppTheme.textSecondary,
                size: 20,
              ),
              tooltip: s.mediaInfo,
              onPressed: () => showMediaSpecsSheet(
                context,
                ref,
                path: _editablePath!,
                isVideo: _isVideo,
              ),
            ),
            TextButton.icon(
              onPressed: _openEditor,
              icon: const Icon(
                Icons.tune_rounded,
                size: 16,
                color: AppTheme.cinemaAmber,
              ),
              label: Text(
                s.editMedia.toUpperCase(),
                style: const TextStyle(
                  color: AppTheme.cinemaAmber,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 0.7,
                ),
              ),
            ),
          ],
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: _isVideo
                      ? _buildVideoPreview(s)
                      : _buildPhotoPreview(),
                ),
              ),
            ),
            Container(
              margin: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: AppTheme.surfaceDark,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: AppTheme.hairline),
              ),
              child: Row(
                children: [
                  const Icon(
                    CupertinoIcons.checkmark_seal_fill,
                    color: AppTheme.cinemaAmber,
                    size: 18,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      '${widget.args.tone.name.toUpperCase()}  ·  '
                      '${(widget.args.intensity * 100).round()}%'
                      '${widget.args.isAnamorphic ? '  ·  2.39:1' : ''}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTheme.monoStyle(
                        color: AppTheme.textPrimary,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 2, 14, 14),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: _close,
                  style: FilledButton.styleFrom(
                    backgroundColor: AppTheme.cinemaAmber,
                    foregroundColor: Colors.black,
                    padding: const EdgeInsets.symmetric(vertical: 13),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  child: Text(
                    s.done.toUpperCase(),
                    style: const TextStyle(
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.8,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
      ),
    );
  }

  Widget _buildPhotoPreview() {
    final bytes = widget.args.imageBytes;
    if (bytes != null) {
      return InteractiveViewer(
        minScale: 1.0,
        maxScale: 5.0,
        child: Image.memory(bytes, fit: BoxFit.contain),
      );
    }

    final path = widget.args.imageFilePath;
    if (path != null) {
      return InteractiveViewer(
        minScale: 1.0,
        maxScale: 5.0,
        child: Hero(
          tag: 'media_$path',
          child: Image.file(
            File(path),
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => const ColoredBox(
              color: Colors.black,
              child: Center(
                child: Icon(
                  Icons.broken_image_outlined,
                  color: Colors.white38,
                  size: 36,
                ),
              ),
            ),
          ),
        ),
      );
    }

    return const ColoredBox(color: Colors.black);
  }

  Widget _buildVideoPreview(AppStrings s) {
    if (_videoError != null) {
      return ColoredBox(
        color: Colors.black,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.videocam_off_rounded,
                  color: Colors.white54,
                  size: 38,
                ),
                const SizedBox(height: 10),
                Text(
                  _videoError!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
                const SizedBox(height: 12),
                TextButton(
                  onPressed: () {
                    final path = widget.args.videoFilePath;
                    if (path != null) _initVideoPlayer(path);
                  },
                  child: Text(
                    s.retry,
                    style: const TextStyle(color: AppTheme.cinemaAmber),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final controller = _videoController;
    if (!_isVideoReady || controller == null) {
      return const ColoredBox(
        color: Colors.black,
        child: Center(
          child: CupertinoActivityIndicator(color: AppTheme.cinemaAmber),
        ),
      );
    }

    final rawRatio = controller.value.aspectRatio;
    final safeRatio =
        (rawRatio.isFinite && rawRatio > 0.05) ? rawRatio : (16.0 / 9.0);

    return ColoredBox(
      color: Colors.black,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          if (controller.value.isPlaying) {
            controller.pause();
          } else {
            controller.play();
          }
        },
        child: Center(
          child: AspectRatio(
            aspectRatio: safeRatio,
            child: Stack(
              alignment: Alignment.center,
              children: [
                VideoPlayer(controller),
                ValueListenableBuilder<VideoPlayerValue>(
                  valueListenable: controller,
                  builder: (_, value, __) {
                    if (value.isPlaying) return const SizedBox.shrink();
                    return Container(
                      padding: const EdgeInsets.all(14),
                      decoration: const BoxDecoration(
                        color: Colors.black54,
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(
                        CupertinoIcons.play_fill,
                        color: Colors.white,
                        size: 34,
                      ),
                    );
                  },
                ),
                Positioned(
                  right: 12,
                  bottom: 12,
                  child: GestureDetector(
                    onTap: () {
                      setState(() {
                        _isMuted = !_isMuted;
                        controller.setVolume(_isMuted ? 0.0 : 1.0);
                      });
                    },
                    child: Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.62),
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.18),
                          width: 0.8,
                        ),
                      ),
                      child: Icon(
                        _isMuted
                            ? Icons.volume_off_rounded
                            : Icons.volume_up_rounded,
                        color: _isMuted ? Colors.white60 : AppTheme.cinemaAmber,
                        size: 18,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
