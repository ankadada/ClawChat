import 'dart:math' as math;

import 'package:flutter/material.dart';

/// A single actionable entry inside a [SmoothPopupMenuButton].
class SmoothPopupMenuItem<T> {
  const SmoothPopupMenuItem({
    this.key,
    required this.value,
    required this.child,
    this.enabled = true,
  });

  final Key? key;
  final T value;
  final Widget child;
  final bool enabled;
}

/// A 120Hz-friendly popup menu button that replaces Material's default
/// [PopupMenuButton] layout-mutating reveal with a pure GPU-composited scale +
/// fade transition over a [RepaintBoundary]-cached surface.
///
/// Flutter's stock [PopupMenuButton] animates `Align(widthFactor, heightFactor)`
/// over linear intervals on every frame while rasterizing a dynamic elevation
/// shadow, causing visible frame drops on high-refresh OLED screens. This widget
/// lays out the menu once, caches it in a GPU texture, and animates only its
/// transform and opacity with snappy ease curves.
class SmoothPopupMenuButton<T> extends StatefulWidget {
  const SmoothPopupMenuButton({
    super.key,
    required this.itemBuilder,
    this.onSelected,
    this.onCanceled,
    this.tooltip,
    this.icon,
    this.iconSize,
    this.padding = const EdgeInsets.all(8.0),
    this.constraints,
    this.enabled = true,
  });

  final List<SmoothPopupMenuItem<T>> Function(BuildContext context) itemBuilder;
  final void Function(T value)? onSelected;
  final VoidCallback? onCanceled;
  final String? tooltip;
  final Widget? icon;
  final double? iconSize;
  final EdgeInsetsGeometry padding;
  final BoxConstraints? constraints;
  final bool enabled;

  @override
  State<SmoothPopupMenuButton<T>> createState() =>
      _SmoothPopupMenuButtonState<T>();
}

class _SmoothPopupMenuButtonState<T> extends State<SmoothPopupMenuButton<T>> {
  bool _menuOpen = false;

  Future<void> _openMenu() async {
    if (!widget.enabled || !mounted || _menuOpen) return;
    final items = widget.itemBuilder(context);
    if (items.isEmpty) return;

    final renderObject = context.findRenderObject();
    final navigator = Navigator.of(context);
    final overlayRenderObject = navigator.overlay?.context.findRenderObject();
    if (renderObject is! RenderBox || overlayRenderObject is! RenderBox) {
      return;
    }

    _menuOpen = true;
    T? result;
    try {
      final anchorRect = Rect.fromPoints(
        renderObject.localToGlobal(Offset.zero, ancestor: overlayRenderObject),
        renderObject.localToGlobal(
          renderObject.size.bottomRight(Offset.zero),
          ancestor: overlayRenderObject,
        ),
      );
      final overlaySize = overlayRenderObject.size;
      final mq = MediaQuery.of(context);
      final textDirection = Directionality.of(context);
      final themes = InheritedTheme.capture(
        from: context,
        to: navigator.context,
      );
      final barrierLabel =
          MaterialLocalizations.of(context).modalBarrierDismissLabel;

      result = await navigator.push<T>(
        _SmoothPopupMenuRoute<T>(
          items: items,
          anchorRect: anchorRect,
          overlaySize: overlaySize,
          safePadding: mq.padding,
          textDirection: textDirection,
          themes: themes,
          barrierLabel: barrierLabel,
          disableAnimations: mq.disableAnimations,
        ),
      );
    } finally {
      _menuOpen = false;
    }

    if (!mounted) return;
    if (result != null) {
      widget.onSelected?.call(result);
    } else {
      widget.onCanceled?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    return IconButton(
      icon: widget.icon ?? const Icon(Icons.more_vert),
      iconSize: widget.iconSize,
      padding: widget.padding,
      constraints: widget.constraints,
      tooltip: widget.tooltip,
      onPressed: widget.enabled ? _openMenu : null,
    );
  }
}

class _SmoothPopupMenuRoute<T> extends PopupRoute<T> {
  _SmoothPopupMenuRoute({
    required this.items,
    required this.anchorRect,
    required this.overlaySize,
    required this.safePadding,
    required this.textDirection,
    required this.themes,
    required this.barrierLabel,
    required this.disableAnimations,
  });

  final List<SmoothPopupMenuItem<T>> items;
  final Rect anchorRect;
  final Size overlaySize;
  final EdgeInsets safePadding;
  final TextDirection textDirection;
  final CapturedThemes themes;
  final bool disableAnimations;

  @override
  final String barrierLabel;

  @override
  Color? get barrierColor => Colors.transparent;

  @override
  bool get barrierDismissible => true;

  @override
  Duration get transitionDuration =>
      disableAnimations ? Duration.zero : const Duration(milliseconds: 180);

  @override
  Duration get reverseTransitionDuration =>
      disableAnimations ? Duration.zero : const Duration(milliseconds: 130);

  static const double _edgeMargin = 10.0;
  static const double _anchorGap = 4.0;

  bool get _openUpward {
    final estimatedHeight = items.length * 46.0 + 16.0;
    final spaceBelow = overlaySize.height -
        safePadding.bottom -
        _edgeMargin -
        (anchorRect.bottom + _anchorGap);
    final spaceAbove =
        (anchorRect.top - _anchorGap) - safePadding.top - _edgeMargin;
    return spaceBelow < estimatedHeight && spaceAbove > spaceBelow;
  }

  bool get _alignToRight {
    if (textDirection == TextDirection.rtl) {
      return anchorRect.center.dx > overlaySize.width * 0.65;
    }
    return anchorRect.center.dx >= overlaySize.width * 0.35;
  }

  Alignment get _scaleAlignment {
    final openUpward = _openUpward;
    final alignRight = _alignToRight;
    if (openUpward) {
      return alignRight ? Alignment.bottomRight : Alignment.bottomLeft;
    }
    return alignRight ? Alignment.topRight : Alignment.topLeft;
  }

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    final menuCard = RepaintBoundary(
      child: _SmoothPopupMenuSurface<T>(
        items: items,
        onSelected: (value) => Navigator.of(context).pop<T>(value),
      ),
    );

    return MediaQuery.removePadding(
      context: context,
      removeTop: true,
      removeBottom: true,
      removeLeft: true,
      removeRight: true,
      child: themes.wrap(
        Directionality(
          textDirection: textDirection,
          child: CustomSingleChildLayout(
            delegate: _SmoothPopupMenuLayoutDelegate(
              anchorRect: anchorRect,
              safePadding: safePadding,
              openUpward: _openUpward,
              alignToRight: _alignToRight,
            ),
            child: _SmoothPopupTransition(
              animation: animation,
              alignment: _scaleAlignment,
              disableAnimations: disableAnimations,
              child: menuCard,
            ),
          ),
        ),
      ),
    );
  }
}

class _SmoothPopupTransition extends StatefulWidget {
  const _SmoothPopupTransition({
    required this.animation,
    required this.alignment,
    required this.disableAnimations,
    required this.child,
  });

  final Animation<double> animation;
  final Alignment alignment;
  final bool disableAnimations;
  final Widget child;

  @override
  State<_SmoothPopupTransition> createState() => _SmoothPopupTransitionState();
}

class _SmoothPopupTransitionState extends State<_SmoothPopupTransition> {
  static final Animatable<double> _scaleTween = Tween<double>(
    begin: 0.92,
    end: 1.0,
  );

  late CurvedAnimation _curved;
  late Animation<double> _scale;

  @override
  void initState() {
    super.initState();
    _initAnimations();
  }

  @override
  void didUpdateWidget(covariant _SmoothPopupTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animation != widget.animation) {
      _curved.dispose();
      _initAnimations();
    }
  }

  void _initAnimations() {
    _curved = CurvedAnimation(
      parent: widget.animation,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    _scale = _curved.drive(_scaleTween);
  }

  @override
  void dispose() {
    _curved.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.disableAnimations) {
      return widget.child;
    }
    return FadeTransition(
      opacity: _curved,
      child: ScaleTransition(
        scale: _scale,
        alignment: widget.alignment,
        child: widget.child,
      ),
    );
  }
}

class _SmoothPopupMenuLayoutDelegate extends SingleChildLayoutDelegate {
  const _SmoothPopupMenuLayoutDelegate({
    required this.anchorRect,
    required this.safePadding,
    required this.openUpward,
    required this.alignToRight,
  });

  final Rect anchorRect;
  final EdgeInsets safePadding;
  final bool openUpward;
  final bool alignToRight;

  static const double _edgeMargin = 10.0;
  static const double _anchorGap = 4.0;
  static const double _minWidth = 140.0;
  static const double _maxWidth = 280.0;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final availW = math.max(
      112.0,
      constraints.maxWidth - safePadding.horizontal - _edgeMargin * 2,
    );
    final availH = math.max(
      80.0,
      constraints.maxHeight - safePadding.vertical - _edgeMargin * 2,
    );
    final maxW = math.min(_maxWidth, availW);
    final minW = math.min(_minWidth, maxW);
    return BoxConstraints(
      minWidth: minW,
      maxWidth: maxW,
      maxHeight: availH,
    );
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final minX = safePadding.left + _edgeMargin;
    final maxX = math.max(
      minX,
      size.width - safePadding.right - _edgeMargin - childSize.width,
    );
    final rawX =
        alignToRight ? (anchorRect.right - childSize.width) : anchorRect.left;
    final x = rawX.clamp(minX, maxX);

    final minY = safePadding.top + _edgeMargin;
    final maxY = math.max(
      minY,
      size.height - safePadding.bottom - _edgeMargin - childSize.height,
    );
    final rawY = openUpward
        ? (anchorRect.top - _anchorGap - childSize.height)
        : (anchorRect.bottom + _anchorGap);
    final y = rawY.clamp(minY, maxY);

    return Offset(x, y);
  }

  @override
  bool shouldRelayout(covariant _SmoothPopupMenuLayoutDelegate oldDelegate) {
    return anchorRect != oldDelegate.anchorRect ||
        safePadding != oldDelegate.safePadding ||
        openUpward != oldDelegate.openUpward ||
        alignToRight != oldDelegate.alignToRight;
  }
}

class _SmoothPopupMenuSurface<T> extends StatelessWidget {
  const _SmoothPopupMenuSurface({
    required this.items,
    required this.onSelected,
  });

  final List<SmoothPopupMenuItem<T>> items;
  final void Function(T value) onSelected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final surfaceColor = isDark ? cs.surfaceContainer : cs.surface;
    final borderColor = cs.outlineVariant;
    final shadowColor = Colors.black.withValues(alpha: isDark ? 0.34 : 0.11);

    return Semantics(
      scopesRoute: true,
      namesRoute: true,
      explicitChildNodes: true,
      label: MaterialLocalizations.of(context).popupMenuLabel,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: surfaceColor,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: borderColor),
          boxShadow: [
            BoxShadow(
              color: shadowColor,
              blurRadius: 18,
              spreadRadius: -2,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(14),
          child: Material(
            type: MaterialType.transparency,
            child: IntrinsicWidth(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final item in items)
                      _SmoothPopupMenuRow<T>(
                        item: item,
                        onTap: item.enabled ? () => onSelected(item.value) : null,
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SmoothPopupMenuRow<T> extends StatelessWidget {
  const _SmoothPopupMenuRow({
    required this.item,
    required this.onTap,
  });

  final SmoothPopupMenuItem<T> item;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final enabled = item.enabled;
    final textColor =
        enabled ? cs.onSurface : cs.onSurface.withValues(alpha: 0.38);
    final iconColor =
        enabled ? cs.onSurfaceVariant : cs.onSurface.withValues(alpha: 0.38);
    final baseStyle = (theme.textTheme.bodyMedium ?? const TextStyle()).copyWith(
      fontSize: 14,
      color: textColor,
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Semantics(
        button: true,
        enabled: enabled,
        child: InkWell(
          key: item.key,
          onTap: onTap,
          borderRadius: BorderRadius.circular(9),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 44),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: DefaultTextStyle.merge(
                  style: baseStyle,
                  child: IconTheme.merge(
                    data: IconThemeData(color: iconColor, size: 18),
                    child: item.child,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
