import 'dart:ui';

/// Material 3 Medium/Expanded threshold that reliably captures unfolded
/// foldables (e.g., Honor Magic V2 at ~718dp, Galaxy Z Fold at ~673dp,
/// Pixel Fold at ~700dp) as well as landscape tablets.
const double kFoldableDualPaneBreakpoint = 600.0;

enum FoldablePosture { flat, book, tabletop }

final class FoldableLayout {
  const FoldableLayout({
    required this.posture,
    required this.primary,
    this.auxiliary,
    this.occlusion,
  });

  final FoldablePosture posture;
  final Rect primary;
  final Rect? auxiliary;
  final Rect? occlusion;

  bool get hasSeparatedRegions => auxiliary != null;

  /// True when the window should arrange primary + auxiliary panes side by side
  /// (either physically split in book posture, or wide enough on an unfolded
  /// foldable / tablet).
  bool useDualPane(
    Size size, {
    double breakpoint = kFoldableDualPaneBreakpoint,
  }) {
    if (posture == FoldablePosture.book && auxiliary != null) return true;
    return size.width >= breakpoint;
  }

  /// Width reserved for a physical vertical hinge occlusion when in book posture.
  double get hingeGapWidth =>
      posture == FoldablePosture.book ? (occlusion?.width ?? 0.0) : 0.0;

  /// Computes a comfortable sidebar / left-pane width for dual-pane layouts.
  double leftPaneWidth(
    Size size, {
    double minWidth = 248.0,
    double maxWidth = 320.0,
    double fraction = 0.36,
  }) {
    if (posture == FoldablePosture.book && auxiliary != null) {
      return auxiliary!.width.clamp(minWidth, maxWidth);
    }
    return (size.width * fraction).clamp(minWidth, maxWidth);
  }

  static FoldableLayout resolve(
    Size size,
    List<DisplayFeature> features, {
    double bottomInset = 0,
  }) {
    final window = Offset.zero & size;
    DisplayFeature? separating;
    for (final feature in features) {
      final bounds = feature.bounds;
      final intersectsWindow = bounds.right >= 0 &&
          bounds.bottom >= 0 &&
          bounds.left <= size.width &&
          bounds.top <= size.height &&
          (bounds.width > 0 || bounds.height > 0);
      if (intersectsWindow &&
          (feature.type == DisplayFeatureType.hinge ||
              feature.state == DisplayFeatureState.postureHalfOpened)) {
        separating = feature;
        break;
      }
    }
    if (separating == null) {
      return FoldableLayout(posture: FoldablePosture.flat, primary: window);
    }
    final hinge = separating.bounds.intersect(window);
    if (hinge.height >= hinge.width) {
      return FoldableLayout(
        posture: FoldablePosture.book,
        auxiliary: Rect.fromLTRB(0, 0, hinge.left, size.height),
        primary: Rect.fromLTRB(hinge.right, 0, size.width, size.height),
        occlusion: hinge,
      );
    }
    final top = Rect.fromLTRB(0, 0, size.width, hinge.top);
    final bottom = Rect.fromLTRB(
      0,
      hinge.bottom,
      size.width,
      (size.height - bottomInset).clamp(hinge.bottom, size.height),
    );
    final bottomUsable = bottom.height;
    final primaryIsBottom =
        bottomUsable >= top.height * 0.72 && bottomUsable >= 240;
    return FoldableLayout(
      posture: FoldablePosture.tabletop,
      auxiliary: primaryIsBottom ? top : bottom,
      primary: primaryIsBottom ? bottom : top,
      occlusion: hinge,
    );
  }
}
