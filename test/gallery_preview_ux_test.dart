import 'package:cinelens_ios/core/routing/capture_args.dart';
import 'package:cinelens_ios/features/cinema_camera/domain/entities/captured_media.dart';
import 'package:cinelens_ios/features/cinema_camera/domain/entities/cinema_tone.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const dummyTone = CinemaTone(
    id: 'teal_orange',
    name: 'Orange & Teal',
    filmReference: 'Kodak 2383',
    description: 'Test',
    accentColorHex: 0xFFE5A93B,
    matrix: CinemaTone.identityMatrix,
  );

  test('CapturedMedia preserves isFavorite across JSON round-trip', () {
    final media = CapturedMedia(
      id: 'photo_1',
      type: CapturedMediaType.photo,
      path: '/tmp/photo_1.jpg',
      createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
      toneId: 'teal_orange',
      toneName: 'Orange & Teal',
      intensity: 1.0,
      isAnamorphic: false,
      isFavorite: true,
    );

    final parsed = CapturedMedia.tryParse(media.toJson());
    expect(parsed, isNotNull);
    expect(parsed!.isFavorite, isTrue);

    final toggled = parsed.copyWith(isFavorite: false);
    expect(toggled.isFavorite, isFalse);
    expect(toggled.id, equals('photo_1'));
  });

  test('CapturedPreviewArgs.gallery clamps initial index and resolves active type', () {
    final items = <CapturedMedia>[
      CapturedMedia(
        id: 'p1',
        type: CapturedMediaType.photo,
        path: '/tmp/p1.jpg',
        createdAt: DateTime(2026, 1, 1),
        toneId: 'teal_orange',
        toneName: 'Orange & Teal',
        intensity: 1.0,
        isAnamorphic: false,
      ),
      CapturedMedia(
        id: 'v1',
        type: CapturedMediaType.video,
        path: '/tmp/v1.mov',
        createdAt: DateTime(2026, 1, 2),
        toneId: 'teal_orange',
        toneName: 'Orange & Teal',
        intensity: 0.8,
        isAnamorphic: true,
      ),
    ];

    final args = CapturedPreviewArgs.gallery(
      items: items,
      index: 99,
      tone: dummyTone,
    );

    expect(args.initialIndex, equals(1));
    expect(args.mediaType, equals(MediaCaptureType.video));
    expect(args.videoFilePath, equals('/tmp/v1.mov'));
    expect(args.mediaId, equals('v1'));
    expect(args.isAnamorphic, isTrue);
    expect(args.galleryItems?.length, equals(2));
  });
}
