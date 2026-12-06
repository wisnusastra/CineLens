import 'dart:async';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';

import '../../../../core/l10n/app_strings.dart';
import '../../../../core/routing/capture_args.dart';
import '../../../../core/theme/app_theme.dart';
import '../../../photo_editor/data/edit_clipboard_store.dart';
import '../../domain/entities/captured_media.dart';
import '../providers/cinema_camera_provider.dart';
import '../widgets/media_specs_sheet.dart';

class CapturedPreviewScreen extends ConsumerStatefulWidget {
  final CapturedPreviewArgs args;

  const CapturedPreviewScreen({super.key, required this.args});

  @override
  ConsumerState<CapturedPreviewScreen> createState() =>
      _CapturedPreviewScreenState();
}

class _CapturedPreviewScreenState extends ConsumerState<CapturedPreviewScreen>
    with SingleTickerProviderStateMixin {
  late List<CapturedMedia> _galleryItems;
  late int _currentIndex;
  PageController? _pageController;
  final ScrollController _filmstripController = ScrollController();

  VideoPlayerController? _videoController;
  String? _activeVideoPath;
  bool _isVideoReady = false;
  bool _isInitializingVideo = false;
  bool _isGrabbingFrame = false;
  bool _isSavingPhotos = false;
  bool _isSharing = false;
  bool _isMuted = false;
  double _playbackSpeed = 1.0;
  bool _didMutate = false;
  String? _videoError;

  // Photo zoom + double-tap + swipe-down-to-dismiss state
  final TransformationController _zoomController = TransformationController();
  late final AnimationController _zoomAnimController;
  Animation<Matrix4>? _zoomAnimation;
  bool _isZoomed = false;
  double _dismissDragOffsetY = 0.0;

  // Favorite & Edit Memory (EDITED badge + Hold-to-Compare Before/After)
  bool _singleFavorite = false;
  MediaEditMemory? _currentEditMemory;
  String? _originalComparePath;
  bool _showingOriginalCompare = false;

  // Cached video poster thumbnails for filmstrip
  final Map<String, String?> _filmstripVideoThumbs = <String, String?>{};

  bool get _hasGalleryList => _galleryItems.isNotEmpty;

  CapturedMedia? get _currentMedia =>
      (_hasGalleryList && _currentIndex >= 0 && _currentIndex < _galleryItems.length)
          ? _galleryItems[_currentIndex]
          : null;

  bool get _isVideo {
    final media = _currentMedia;
    if (media != null) return media.isVideo;
    return widget.args.mediaType == MediaCaptureType.video;
  }

  String? get _currentPath {
    final media = _currentMedia;
    if (media != null) return media.path;
    return _isVideo ? widget.args.videoFilePath : widget.args.imageFilePath;
  }

  String? get _currentMediaId => _currentMedia?.id ?? widget.args.mediaId;

  String get _currentToneName =>
      _currentMedia?.toneName ?? widget.args.tone.name;

  String get _currentToneId => _currentMedia?.toneId ?? widget.args.tone.id;

  double get _currentIntensity =>
      _currentMedia?.intensity ?? widget.args.intensity;

  bool get _currentAnamorphic =>
      _currentMedia?.isAnamorphic ?? widget.args.isAnamorphic;

  bool get _isFavorite => _currentMedia?.isFavorite ?? _singleFavorite;

  @override
  void initState() {
    super.initState();
    _galleryItems = widget.args.galleryItems != null
        ? List<CapturedMedia>.from(widget.args.galleryItems!)
        : <CapturedMedia>[];
    _currentIndex = _galleryItems.isEmpty
        ? 0
        : widget.args.initialIndex.clamp(0, _galleryItems.length - 1);
    if (_hasGalleryList) {
      _pageController = PageController(initialPage: _currentIndex);
    }

    _zoomAnimController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
    )..addListener(() {
        final anim = _zoomAnimation;
        if (anim != null) {
          _zoomController.value = anim.value;
        }
      });

    _zoomController.addListener(_onZoomChanged);

    _syncActiveItem();
    if (_galleryItems.length > 1) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scrollFilmstripToCurrent(animate: false);
      });
    }
  }

  @override
  void dispose() {
    _zoomController.removeListener(_onZoomChanged);
    _zoomController.dispose();
    _zoomAnimController.dispose();
    _pageController?.dispose();
    _filmstripController.dispose();
    _videoController?.pause();
    _videoController?.dispose();
    _videoController = null;
    super.dispose();
  }

  void _onZoomChanged() {
    final scale = _zoomController.value.getMaxScaleOnAxis();
    final zoomed = scale > 1.05;
    if (zoomed != _isZoomed && mounted) {
      setState(() => _isZoomed = zoomed);
    }
  }

  void _resetZoom() {
    if (_zoomController.value != Matrix4.identity()) {
      _zoomController.value = Matrix4.identity();
    }
    if (_isZoomed) _isZoomed = false;
  }

  void _handleDoubleTap(Offset localPosition, Size viewportSize) {
    HapticFeedback.selectionClick();
    final currentScale = _zoomController.value.getMaxScaleOnAxis();
    final Matrix4 target;
    if (currentScale > 1.15) {
      target = Matrix4.identity();
    } else {
      const targetScale = 2.6;
      final dx = (-localPosition.dx * (targetScale - 1.0))
          .clamp(-viewportSize.width * (targetScale - 1.0), 0.0);
      final dy = (-localPosition.dy * (targetScale - 1.0))
          .clamp(-viewportSize.height * (targetScale - 1.0), 0.0);
      target = Matrix4.diagonal3Values(targetScale, targetScale, 1.0)
        ..setTranslationRaw(dx, dy, 0.0);
    }
    _zoomAnimation = Matrix4Tween(
      begin: _zoomController.value,
      end: target,
    ).animate(
      CurvedAnimation(parent: _zoomAnimController, curve: Curves.easeOutCubic),
    );
    _zoomAnimController.forward(from: 0.0);
  }

  void _syncActiveItem() {
    _resetZoom();
    _showingOriginalCompare = false;
    _playbackSpeed = 1.0;

    final path = _currentPath;
    if (_isVideo && path != null) {
      if (_activeVideoPath != path || _videoController == null) {
        unawaited(_initVideoPlayer(path));
      }
    } else {
      unawaited(_disposeVideoPlayer());
    }

    if (path != null) {
      unawaited(_loadEditMemoryFor(path));
    } else {
      _currentEditMemory = null;
      _originalComparePath = null;
    }
  }

  Future<void> _loadEditMemoryFor(String path) async {
    final mem = await EditClipboardStore.loadMediaEdit(path);
    final origPath = (mem != null && mem.isBakedOutput)
        ? EditClipboardStore.resolveSiblingPath(path, mem.originalFileName)
        : null;
    final hasDistinctOrig = origPath != null &&
        EditClipboardStore.fileKey(origPath) != EditClipboardStore.fileKey(path);
    if (!mounted || _currentPath != path) return;
    setState(() {
      _currentEditMemory = mem;
      _originalComparePath = hasDistinctOrig ? origPath : null;
      _showingOriginalCompare = false;
    });
  }

  Future<void> _disposeVideoPlayer() async {
    final previous = _videoController;
    _videoController = null;
    _activeVideoPath = null;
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
  }

  Future<void> _initVideoPlayer(String path) async {
    if (_isInitializingVideo && _activeVideoPath == path) return;
    _isInitializingVideo = true;
    _activeVideoPath = path;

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
      if (!mounted || _activeVideoPath != path) {
        await controller.dispose();
        return;
      }
      await controller.setVolume(_isMuted ? 0.0 : 1.0);
      await controller.setPlaybackSpeed(_playbackSpeed);
      await controller.setLooping(true);
      await controller.play();

      if (!mounted || _activeVideoPath != path) {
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
      if (!mounted || _activeVideoPath != path) return;
      setState(() {
        _videoController = null;
        _isVideoReady = false;
        _videoError = _describeError(error);
      });
    } finally {
      if (_activeVideoPath == path) {
        _isInitializingVideo = false;
      }
    }
  }

  void _onPageChanged(int newIndex) {
    if (newIndex == _currentIndex) return;
    HapticFeedback.selectionClick();
    setState(() {
      _currentIndex = newIndex;
    });
    _syncActiveItem();
    _scrollFilmstripToCurrent(animate: true);
  }

  void _scrollFilmstripToCurrent({required bool animate}) {
    if (!_filmstripController.hasClients || _galleryItems.length <= 1) return;
    const itemExtent = 46.0;
    final viewport = _filmstripController.position.viewportDimension;
    final target = (_currentIndex * itemExtent - viewport / 2 + itemExtent / 2)
        .clamp(0.0, _filmstripController.position.maxScrollExtent);
    if (animate) {
      _filmstripController.animateTo(
        target,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    } else {
      _filmstripController.jumpTo(target);
    }
  }

  String _describeError(Object error) {
    final text = error.toString();
    return text.startsWith('Exception: ') ? text.substring(11) : text;
  }

  void _close() {
    _videoController?.pause();
    context.pop(_didMutate ? true : null);
  }

  void _snack(String msg, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(msg, style: const TextStyle(fontSize: 12)),
          backgroundColor: isError ? AppTheme.cinemaRed : AppTheme.cardDark,
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 2),
        ),
      );
  }

  Future<void> _toggleFavorite() async {
    final path = _currentPath;
    final id = _currentMediaId;
    if (path == null && id == null) return;
    HapticFeedback.selectionClick();
    final nextFav = await ref
        .read(cinemaCameraProvider.notifier)
        .toggleCapturedMediaFavorite(id: id, path: path);
    if (!mounted) return;
    setState(() {
      _didMutate = true;
      if (_hasGalleryList && _currentIndex < _galleryItems.length) {
        _galleryItems[_currentIndex] =
            _galleryItems[_currentIndex].copyWith(isFavorite: nextFav);
      } else {
        _singleFavorite = nextFav;
      }
    });
  }

  Future<void> _deleteCurrentWithUndo() async {
    final path = _currentPath;
    if (path == null) return;
    final id = _currentMediaId;
    HapticFeedback.mediumImpact();

    final notifier = ref.read(cinemaCameraProvider.notifier);

    // Post-capture or single preview: defer-delete and pop straight back to camera
    // where the 3.5s "Deleted · UNDO" toast appears immediately!
    if (!_hasGalleryList) {
      notifier.scheduleDeferredDelete(id: id, path: path);
      _videoController?.pause();
      if (mounted) context.pop(true);
      return;
    }

    // Gallery swipe mode: remove from PageView immediately, stay on next item,
    // and offer a 3.5s Undo toast right here!
    final removedIndex = _currentIndex;
    final removedMedia = _galleryItems[removedIndex];
    _videoController?.pause();

    setState(() {
      _didMutate = true;
      _galleryItems.removeAt(removedIndex);
      if (_galleryItems.isNotEmpty) {
        _currentIndex = removedIndex.clamp(0, _galleryItems.length - 1);
      }
    });

    notifier.scheduleDeferredDelete(id: removedMedia.id, path: removedMedia.path);

    if (_galleryItems.isEmpty) {
      if (mounted) context.pop(true);
      return;
    }

    _pageController?.jumpToPage(_currentIndex);
    _syncActiveItem();
    _scrollFilmstripToCurrent(animate: true);

    if (!mounted) return;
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
                  s.isId ? 'Media dihapus.' : 'Media deleted.',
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
                  notifier.cancelDeferredDelete(removedMedia.path);
                  if (!mounted) return;
                  setState(() {
                    final restoreAt = removedIndex.clamp(0, _galleryItems.length);
                    _galleryItems.insert(restoreAt, removedMedia);
                    _currentIndex = restoreAt;
                  });
                  _pageController?.jumpToPage(_currentIndex);
                  _syncActiveItem();
                  _scrollFilmstripToCurrent(animate: true);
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
          duration: const Duration(milliseconds: 3200),
        ),
      );
  }

  Future<void> _saveCurrentToPhotos() async {
    final path = _currentPath;
    if (path == null || _isSavingPhotos) return;
    HapticFeedback.selectionClick();
    setState(() => _isSavingPhotos = true);
    try {
      final repo = ref.read(cinemaCameraRepositoryProvider);
      if (_isVideo) {
        await repo.saveVideoToGallery(path);
      } else {
        final bytes = await File(path).readAsBytes();
        await repo.saveImageToIosGallery(bytes);
      }
      if (!mounted) return;
      final s = AppStrings.of(context);
      _snack(
        s.isId ? 'Disimpan ke Apple Photos.' : 'Saved to Apple Photos.',
      );
    } catch (error) {
      _snack(_describeError(error), isError: true);
    } finally {
      if (mounted) setState(() => _isSavingPhotos = false);
    }
  }

  Future<void> _shareCurrent() async {
    final path = _currentPath;
    if (path == null || _isSharing) return;
    HapticFeedback.selectionClick();
    setState(() => _isSharing = true);
    try {
      final box = context.findRenderObject() as RenderBox?;
      final origin = box != null
          ? box.localToGlobal(Offset.zero) & box.size
          : const Rect.fromLTWH(0, 0, 1, 1);
      final files = <XFile>[XFile(path)];
      final dot = path.lastIndexOf('.');
      if (dot > 0) {
        final gcsvPath = '${path.substring(0, dot)}.gcsv';
        if (File(gcsvPath).existsSync()) {
          files.add(XFile(gcsvPath));
        }
      }
      await Share.shareXFiles(
        files,
        sharePositionOrigin: origin,
      );
    } catch (error) {
      _snack(_describeError(error), isError: true);
    } finally {
      if (mounted) setState(() => _isSharing = false);
    }
  }

  void _copyEditMemoryFromCurrent() {
    final mem = _currentEditMemory;
    if (mem == null) return;
    HapticFeedback.selectionClick();
    EditClipboardStore.copy(mem.toCopiedSettings());
    final s = AppStrings.of(context);
    _snack(
      s.isId
          ? 'Setting edit disalin — siap di-Paste ke media lain.'
          : 'Edit settings copied — ready to Paste onto other media.',
    );
  }

  void _cyclePlaybackSpeed() {
    final ctrl = _videoController;
    if (ctrl == null) return;
    HapticFeedback.selectionClick();
    final next = _playbackSpeed < 0.75
        ? 1.0
        : (_playbackSpeed < 1.5 ? 2.0 : 0.5);
    setState(() => _playbackSpeed = next);
    unawaited(ctrl.setPlaybackSpeed(next));
  }

  Future<void> _stepVideoFrame(int frames) async {
    final ctrl = _videoController;
    if (ctrl == null || !ctrl.value.isInitialized) return;
    HapticFeedback.selectionClick();
    if (ctrl.value.isPlaying) {
      await ctrl.pause();
    }
    const frameMs = 42; // ~1 frame @ 24fps
    final totalMs = ctrl.value.duration.inMilliseconds;
    final nextMs =
        (ctrl.value.position.inMilliseconds + frames * frameMs).clamp(0, totalMs);
    await ctrl.seekTo(Duration(milliseconds: nextMs));
  }

  Future<void> _grabVideoFrame() async {
    final path = _currentPath;
    if (!_isVideo || path == null || _isGrabbingFrame) return;
    setState(() => _isGrabbingFrame = true);
    try {
      final timeMs = _videoController?.value.position.inMilliseconds ?? 0;
      final repo = ref.read(cinemaCameraRepositoryProvider);
      final bytes = await repo.extractVideoFrame(path: path, timeMs: timeMs);
      await repo.storePhoto(
        jpegBytes: bytes,
        toneId: _currentToneId,
        toneName: '$_currentToneName (4K Frame)',
        intensity: _currentIntensity,
        isAnamorphic: _currentAnamorphic,
      );
      var savedToPhotos = false;
      try {
        await repo.saveImageToIosGallery(bytes);
        savedToPhotos = true;
      } catch (_) {}
      if (!mounted) return;
      setState(() => _didMutate = true);
      final s = AppStrings.of(context);
      _snack(
        savedToPhotos
            ? (s.isId
                ? 'Frame 4K disimpan ke Galeri & Apple Photos.'
                : '4K Frame saved to Gallery & Apple Photos.')
            : (s.isId
                ? 'Frame 4K disimpan ke Galeri CineLens.'
                : '4K Frame saved to CineLens Gallery.'),
      );
    } catch (error) {
      if (!mounted) return;
      _snack(AppStrings.of(context).grabFrameFailed(_describeError(error)),
          isError: true);
    } finally {
      if (mounted) setState(() => _isGrabbingFrame = false);
    }
  }

  Future<void> _openEditor() async {
    final path = _currentPath;
    if (path == null) return;

    if (_isVideo) {
      await _disposeVideoPlayer();
    } else {
      _videoController?.pause();
    }
    if (!mounted) return;
    final edited = await context.push<bool>(
      '/editor',
      extra: PhotoEditorArgs(
        path: path,
        isVideo: _isVideo,
        bakedToneName: _currentToneName,
      ),
    );
    if (!mounted) return;
    if (_isVideo) {
      _syncActiveItem();
    }
    if (edited == true) {
      setState(() => _didMutate = true);
      unawaited(_loadEditMemoryFor(path));
      final s = AppStrings.of(context);
      _snack(s.isId ? 'Hasil edit disimpan.' : 'Edited copy saved.');
    }
  }

  String _formatDuration(Duration d) {
    final totalSec = d.inSeconds.clamp(0, 35999);
    final m = (totalSec ~/ 60).toString().padLeft(2, '0');
    final s = (totalSec % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  void _ensureFilmstripThumb(CapturedMedia item) {
    if (!item.isVideo || _filmstripVideoThumbs.containsKey(item.path)) return;
    _filmstripVideoThumbs[item.path] = null;
    ref
        .read(cinemaCameraRepositoryProvider)
        .generateVideoThumbnail(item.path)
        .then((res) {
      if (!mounted) return;
      final thumb = res['thumbPath'] as String?;
      if (thumb != null && thumb.isNotEmpty) {
        setState(() => _filmstripVideoThumbs[item.path] = thumb);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context);
    final path = _currentPath;
    final hasEditMem = _currentEditMemory != null;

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
          titleSpacing: 4,
          title: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _hasGalleryList && _galleryItems.length > 1
                    ? '${_currentIndex + 1} / ${_galleryItems.length}'
                    : (_isVideo ? s.video : s.photo),
                style: AppTheme.monoStyle(
                  color: AppTheme.textPrimary,
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                ),
              ),
              if (hasEditMem) ...[
                const SizedBox(width: 7),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 5.5, vertical: 2),
                  decoration: BoxDecoration(
                    color: AppTheme.cinemaAmber.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(5),
                    border: Border.all(
                      color: AppTheme.cinemaAmber.withValues(alpha: 0.65),
                      width: 0.8,
                    ),
                  ),
                  child: Text(
                    'EDITED',
                    style: AppTheme.monoStyle(
                      color: AppTheme.cinemaAmber,
                      fontSize: 8.5,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
              ],
            ],
          ),
          actions: [
            if (path != null) ...[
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
              if (hasEditMem)
                IconButton(
                  icon: const Icon(
                    Icons.copy_all_rounded,
                    color: AppTheme.textSecondary,
                    size: 19,
                  ),
                  tooltip: s.isId ? 'Salin Setting Edit' : 'Copy Edit Settings',
                  onPressed: _copyEditMemoryFromCurrent,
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
                  path: path,
                  isVideo: _isVideo,
                ),
              ),
              IconButton(
                icon: Icon(
                  _isFavorite ? Icons.star_rounded : Icons.star_outline_rounded,
                  color: _isFavorite
                      ? AppTheme.cinemaAmber
                      : AppTheme.textSecondary,
                  size: 22,
                ),
                tooltip: s.isId ? 'Favorit' : 'Favorite',
                onPressed: _toggleFavorite,
              ),
            ],
          ],
        ),
        body: SafeArea(
          child: Column(
            children: [
              // Main Swipeable + Zoomable + Swipe-Down-to-Dismiss Media Stage
              Expanded(
                child: GestureDetector(
                  onVerticalDragUpdate: _isZoomed
                      ? null
                      : (details) {
                          if (details.delta.dy > 0 || _dismissDragOffsetY > 0) {
                            setState(() {
                              _dismissDragOffsetY =
                                  (_dismissDragOffsetY + details.delta.dy)
                                      .clamp(0.0, 260.0);
                            });
                          }
                        },
                  onVerticalDragEnd: _isZoomed
                      ? null
                      : (details) {
                          final velocity = details.primaryVelocity ?? 0.0;
                          if (_dismissDragOffsetY > 95 || velocity > 700) {
                            _close();
                          } else {
                            setState(() => _dismissDragOffsetY = 0.0);
                          }
                        },
                  onVerticalDragCancel: () {
                    if (_dismissDragOffsetY != 0) {
                      setState(() => _dismissDragOffsetY = 0.0);
                    }
                  },
                  child: AnimatedContainer(
                    duration: _dismissDragOffsetY == 0
                        ? const Duration(milliseconds: 160)
                        : Duration.zero,
                    transform: Matrix4.translationValues(
                      0,
                      _dismissDragOffsetY * 0.55,
                      0,
                    ),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(10, 4, 10, 4),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: _hasGalleryList
                            ? PageView.builder(
                                controller: _pageController,
                                physics: _isZoomed
                                    ? const NeverScrollableScrollPhysics()
                                    : const BouncingScrollPhysics(),
                                itemCount: _galleryItems.length,
                                onPageChanged: _onPageChanged,
                                itemBuilder: (context, index) {
                                  final item = _galleryItems[index];
                                  final isActive = index == _currentIndex;
                                  if (item.isVideo) {
                                    return isActive
                                        ? _buildVideoPreview(s)
                                        : _buildInactiveVideoPlaceholder(item);
                                  }
                                  return _buildPhotoPage(
                                    path: item.path,
                                    isActive: isActive,
                                    s: s,
                                  );
                                },
                              )
                            : (_isVideo
                                ? _buildVideoPreview(s)
                                : _buildSinglePhotoPreview(s)),
                      ),
                    ),
                  ),
                ),
              ),

              // Video Scrubber + Playback Speed + Frame Step Bar (when video is ready)
              if (_isVideo && _isVideoReady && _videoController != null)
                _buildVideoControlBar(s),

              // Filmstrip Thumbnail Scrubber when browsing multiple Gallery items
              if (_galleryItems.length > 1) _buildFilmstripBar(),

              // Tone Meta Info Strip
              Container(
                margin: const EdgeInsets.fromLTRB(12, 6, 12, 6),
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                decoration: BoxDecoration(
                  color: AppTheme.surfaceDark,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: AppTheme.hairline),
                ),
                child: Row(
                  children: [
                    const Icon(
                      CupertinoIcons.checkmark_seal_fill,
                      color: AppTheme.cinemaAmber,
                      size: 16,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '${_currentToneName.toUpperCase()}  ·  '
                        '${(_currentIntensity * 100).round()}%'
                        '${_currentAnamorphic ? '  ·  2.39:1' : ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppTheme.monoStyle(
                          color: AppTheme.textPrimary,
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    if (_originalComparePath != null && !_isVideo)
                      Text(
                        s.isId ? 'Tahan: Asli' : 'Hold: Orig',
                        style: AppTheme.monoStyle(
                          color: AppTheme.textSecondary,
                          fontSize: 9.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                  ],
                ),
              ),

              // Pro Action Dock: Delete | Share | Save | Edit | Done
              _buildBottomActionDock(s, path),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBottomActionDock(AppStrings s, String? path) {
    final canAct = path != null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 2, 12, 10),
      child: Row(
        children: [
          _DockIconButton(
            icon: Icons.delete_outline_rounded,
            label: s.delete,
            color: Colors.redAccent,
            onTap: canAct ? _deleteCurrentWithUndo : null,
          ),
          const SizedBox(width: 6),
          _DockIconButton(
            icon: Icons.ios_share_rounded,
            label: s.isId ? 'Bagikan' : 'Share',
            busy: _isSharing,
            onTap: canAct ? _shareCurrent : null,
          ),
          const SizedBox(width: 6),
          _DockIconButton(
            icon: Icons.download_rounded,
            label: s.isId ? 'Photos' : 'Photos',
            busy: _isSavingPhotos,
            onTap: canAct ? _saveCurrentToPhotos : null,
          ),
          const SizedBox(width: 6),
          _DockIconButton(
            icon: Icons.tune_rounded,
            label: s.editMedia,
            color: AppTheme.cinemaAmber,
            onTap: canAct ? _openEditor : null,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: FilledButton(
              onPressed: _close,
              style: FilledButton.styleFrom(
                backgroundColor: AppTheme.cinemaAmber,
                foregroundColor: Colors.black,
                padding: const EdgeInsets.symmetric(vertical: 13),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(11),
                ),
              ),
              child: Text(
                s.done.toUpperCase(),
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 0.7,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFilmstripBar() {
    return SizedBox(
      height: 52,
      child: ListView.builder(
        controller: _filmstripController,
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
        itemCount: _galleryItems.length,
        itemBuilder: (context, index) {
          final item = _galleryItems[index];
          final active = index == _currentIndex;
          if (item.isVideo) _ensureFilmstripThumb(item);
          final thumbPath =
              item.isVideo ? _filmstripVideoThumbs[item.path] : item.path;

          return GestureDetector(
            onTap: () {
              HapticFeedback.selectionClick();
              _pageController?.animateToPage(
                index,
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOutCubic,
              );
            },
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 140),
              width: active ? 42 : 34,
              margin: const EdgeInsets.symmetric(horizontal: 3),
              decoration: BoxDecoration(
                color: AppTheme.cardDark,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(
                  color: active ? AppTheme.cinemaAmber : AppTheme.hairline,
                  width: active ? 1.8 : 0.7,
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (thumbPath != null && thumbPath.isNotEmpty)
                    Image.file(
                      File(thumbPath),
                      fit: BoxFit.cover,
                      cacheWidth: 110,
                      errorBuilder: (_, __, ___) =>
                          const ColoredBox(color: Color(0xFF18181D)),
                    )
                  else
                    const Center(
                      child: Icon(
                        Icons.videocam_rounded,
                        color: Colors.white38,
                        size: 14,
                      ),
                    ),
                  if (item.isVideo)
                    const Positioned(
                      right: 2,
                      bottom: 2,
                      child: Icon(
                        Icons.play_arrow_rounded,
                        color: Colors.white,
                        size: 11,
                      ),
                    ),
                  if (item.isFavorite)
                    const Positioned(
                      left: 2,
                      top: 2,
                      child: Icon(
                        Icons.star_rounded,
                        color: AppTheme.cinemaAmber,
                        size: 10,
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

  Widget _buildVideoControlBar(AppStrings s) {
    final controller = _videoController!;
    return ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: controller,
      builder: (_, value, __) {
        final durMs = value.duration.inMilliseconds.clamp(1, 36000000);
        final posMs = value.position.inMilliseconds.clamp(0, durMs);
        final speedLabel = _playbackSpeed == 1.0
            ? '1×'
            : (_playbackSpeed == 0.5 ? '0.5×' : '2×');

        return Container(
          margin: const EdgeInsets.fromLTRB(12, 4, 12, 2),
          padding: const EdgeInsets.fromLTRB(10, 4, 10, 6),
          decoration: BoxDecoration(
            color: AppTheme.surfaceDark,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: AppTheme.hairline),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Text(
                    _formatDuration(value.position),
                    style: AppTheme.monoStyle(
                      color: AppTheme.cinemaAmber,
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  Expanded(
                    child: SizedBox(
                      height: 24,
                      child: SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: 2.2,
                          activeTrackColor: AppTheme.cinemaAmber,
                          inactiveTrackColor: Colors.white12,
                          thumbColor: AppTheme.cinemaAmber,
                          thumbShape: const RoundSliderThumbShape(
                            enabledThumbRadius: 5.5,
                          ),
                          overlayShape: const RoundSliderOverlayShape(
                            overlayRadius: 12,
                          ),
                        ),
                        child: Slider(
                          value: posMs.toDouble(),
                          min: 0.0,
                          max: durMs.toDouble(),
                          onChanged: (v) {
                            controller.seekTo(Duration(milliseconds: v.round()));
                          },
                        ),
                      ),
                    ),
                  ),
                  Text(
                    _formatDuration(value.duration),
                    style: AppTheme.monoStyle(
                      color: AppTheme.textSecondary,
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  // Speed toggle
                  GestureDetector(
                    onTap: _cyclePlaybackSpeed,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: _playbackSpeed != 1.0
                            ? AppTheme.cinemaAmber.withValues(alpha: 0.16)
                            : AppTheme.cardDark,
                        borderRadius: BorderRadius.circular(7),
                        border: Border.all(
                          color: _playbackSpeed != 1.0
                              ? AppTheme.cinemaAmber
                              : AppTheme.hairline,
                        ),
                      ),
                      child: Text(
                        speedLabel,
                        style: AppTheme.monoStyle(
                          color: _playbackSpeed != 1.0
                              ? AppTheme.cinemaAmber
                              : AppTheme.textPrimary,
                          fontSize: 10.5,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ),
                  // Frame Step -1f | Play/Pause | +1f
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _MiniStepPill(
                        label: '-1f',
                        onTap: () => _stepVideoFrame(-1),
                      ),
                      const SizedBox(width: 8),
                      GestureDetector(
                        onTap: () {
                          HapticFeedback.selectionClick();
                          if (value.isPlaying) {
                            controller.pause();
                          } else {
                            controller.play();
                          }
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: AppTheme.cardDark,
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(color: AppTheme.hairline),
                          ),
                          child: Icon(
                            value.isPlaying
                                ? CupertinoIcons.pause_fill
                                : CupertinoIcons.play_fill,
                            color: Colors.white,
                            size: 16,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      _MiniStepPill(
                        label: '+1f',
                        onTap: () => _stepVideoFrame(1),
                      ),
                    ],
                  ),
                  // Mute toggle
                  GestureDetector(
                    onTap: () {
                      HapticFeedback.selectionClick();
                      setState(() {
                        _isMuted = !_isMuted;
                        controller.setVolume(_isMuted ? 0.0 : 1.0);
                      });
                    },
                    child: Container(
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                        color: AppTheme.cardDark,
                        borderRadius: BorderRadius.circular(7),
                        border: Border.all(color: AppTheme.hairline),
                      ),
                      child: Icon(
                        _isMuted
                            ? Icons.volume_off_rounded
                            : Icons.volume_up_rounded,
                        color: _isMuted ? Colors.white54 : AppTheme.cinemaAmber,
                        size: 16,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildSinglePhotoPreview(AppStrings s) {
    final bytes = widget.args.imageBytes;
    final path = widget.args.imageFilePath;
    if (bytes != null) {
      return _wrapPhotoInteractive(
        imageWidget: Image.memory(bytes, fit: BoxFit.contain),
        s: s,
      );
    }
    if (path != null) {
      return _buildPhotoPage(path: path, isActive: true, s: s);
    }
    return const ColoredBox(color: Colors.black);
  }

  Widget _buildPhotoPage({
    required String path,
    required bool isActive,
    required AppStrings s,
  }) {
    final displayPath =
        (isActive && _showingOriginalCompare && _originalComparePath != null)
            ? _originalComparePath!
            : path;

    final img = Hero(
      tag: 'media_$path',
      child: Image.file(
        File(displayPath),
        fit: BoxFit.contain,
        gaplessPlayback: true,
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
    );

    if (!isActive) {
      return ColoredBox(color: Colors.black, child: Center(child: img));
    }

    return _wrapPhotoInteractive(imageWidget: img, s: s);
  }

  Widget _wrapPhotoInteractive({
    required Widget imageWidget,
    required AppStrings s,
  }) {
    final canCompare = _originalComparePath != null;
    return LayoutBuilder(
      builder: (context, constraints) {
        return Stack(
          fit: StackFit.expand,
          children: [
            ColoredBox(
              color: Colors.black,
              child: GestureDetector(
                onDoubleTapDown: (details) => _handleDoubleTap(
                  details.localPosition,
                  constraints.biggest,
                ),
                onDoubleTap: () {},
                onLongPressStart: canCompare
                    ? (_) {
                        HapticFeedback.selectionClick();
                        setState(() => _showingOriginalCompare = true);
                      }
                    : null,
                onLongPressEnd: canCompare
                    ? (_) => setState(() => _showingOriginalCompare = false)
                    : null,
                onLongPressCancel: canCompare
                    ? () => setState(() => _showingOriginalCompare = false)
                    : null,
                child: InteractiveViewer(
                  transformationController: _zoomController,
                  minScale: 1.0,
                  maxScale: 5.0,
                  panEnabled: _isZoomed,
                  child: Center(child: imageWidget),
                ),
              ),
            ),
            if (_showingOriginalCompare)
              Positioned(
                top: 12,
                left: 0,
                right: 0,
                child: Center(
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.72),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: AppTheme.cinemaAmber,
                        width: 0.9,
                      ),
                    ),
                    child: Text(
                      s.isId ? 'ORIGINAL (SEBELUM EDIT)' : 'ORIGINAL (BEFORE)',
                      style: AppTheme.monoStyle(
                        color: AppTheme.cinemaAmber,
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildInactiveVideoPlaceholder(CapturedMedia item) {
    _ensureFilmstripThumb(item);
    final thumb = _filmstripVideoThumbs[item.path];
    return ColoredBox(
      color: Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (thumb != null && thumb.isNotEmpty)
            Image.file(File(thumb), fit: BoxFit.contain),
          const Center(
            child: CupertinoActivityIndicator(color: AppTheme.cinemaAmber),
          ),
        ],
      ),
    );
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
                    final path = _currentPath;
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
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DockIconButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color? color;
  final bool busy;
  final VoidCallback? onTap;

  const _DockIconButton({
    required this.icon,
    required this.label,
    this.color,
    this.busy = false,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final fg = onTap == null
        ? Colors.white24
        : (color ?? AppTheme.textPrimary);
    return GestureDetector(
      onTap: busy ? null : onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: BoxDecoration(
          color: AppTheme.surfaceDark,
          borderRadius: BorderRadius.circular(11),
          border: Border.all(
            color: color == AppTheme.cinemaAmber
                ? AppTheme.cinemaAmber.withValues(alpha: 0.45)
                : AppTheme.hairline,
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (busy)
              SizedBox(
                width: 17,
                height: 17,
                child: CircularProgressIndicator(
                  strokeWidth: 1.8,
                  color: fg,
                ),
              )
            else
              Icon(icon, color: fg, size: 18),
            const SizedBox(height: 2),
            Text(
              label,
              style: TextStyle(
                color: fg,
                fontSize: 8.5,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MiniStepPill extends StatelessWidget {
  final String label;
  final VoidCallback onTap;

  const _MiniStepPill({required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: AppTheme.cardDark,
          borderRadius: BorderRadius.circular(7),
          border: Border.all(color: AppTheme.hairline),
        ),
        child: Text(
          label,
          style: AppTheme.monoStyle(
            color: AppTheme.textSecondary,
            fontSize: 10,
            fontWeight: FontWeight.w800,
          ),
        ),
      ),
    );
  }
}
