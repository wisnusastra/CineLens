import 'package:flutter/painting.dart';

/// Project the displayed sensor rectangle, including letterbox and desqueeze.
/// Rotation and front-camera mirroring are applied by AVFoundation afterwards.
class ViewfinderGeometry {
  ViewfinderGeometry({
    required Size viewport,
    required Size sensor,
    required BoxFit fit,
    required double desqueeze,
    required double aspect,
  }) {
    final sizes = applyBoxFit(fit, sensor, viewport);
    final scale = sizes.destination.width / sizes.source.width;
    final bounds = Offset.zero & viewport;
    image = Rect.fromCenter(
      center: bounds.center,
      width: sensor.width * scale,
      height: sensor.height * scale / (desqueeze > 1.01 ? desqueeze : 1.0),
    );
    final cropped = aspect > 0.1
        ? applyBoxFit(BoxFit.contain, Size(aspect, 1), image.size).destination
        : image.size;
    frame = Alignment.center.inscribe(cropped, image).intersect(bounds);
  }

  late final Rect image;
  late final Rect frame;

  Offset? normalized(Offset tap) {
    if (frame.isEmpty || !frame.contains(tap)) return null;
    return Offset((tap.dx - image.left) / image.width,
        (tap.dy - image.top) / image.height);
  }
}
