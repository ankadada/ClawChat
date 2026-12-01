import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

/// Pure GPU-composited horizontal slide page transition for [MaterialPageRoute].
///
/// Replaces Android's default [ZoomPageTransitionsBuilder], which snapshots the
/// outgoing/incoming routes and cross-fades across `colorScheme.surface`
/// (creating a brief bright flash and frame hitch on high-DPI 120Hz screens,
/// especially when pushing directly from a Drawer or bottom sheet).
///
/// Unlike [CupertinoPageTransitionsBuilder], this builder intentionally omits
/// the left-edge swipe-back gesture detector so it never competes with Android
/// system edge-back navigation, [WebViewWidget], [TerminalView], or
/// [InteractiveViewer].
class SmoothSlidePageTransitionsBuilder extends PageTransitionsBuilder {
  const SmoothSlidePageTransitionsBuilder();

  @override
  DelegatedTransitionBuilder? get delegatedTransition =>
      CupertinoPageTransition.delegatedTransition;

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
      return child;
    }
    if (route.fullscreenDialog) {
      return CupertinoFullscreenDialogTransition(
        primaryRouteAnimation: animation,
        secondaryRouteAnimation: secondaryAnimation,
        linearTransition: false,
        child: child,
      );
    }
    return CupertinoPageTransition(
      primaryRouteAnimation: animation,
      secondaryRouteAnimation: secondaryAnimation,
      linearTransition: false,
      child: child,
    );
  }
}

/// Clean opacity cross-fade route used for splash/onboarding -> home handoffs
/// so cold start glides into the workspace without a sudden slide or zoom jump.
class FadePageRoute<T> extends PageRouteBuilder<T> {
  FadePageRoute({
    required WidgetBuilder builder,
    super.settings,
    Duration duration = const Duration(milliseconds: 220),
  }) : super(
          transitionDuration: duration,
          reverseTransitionDuration: const Duration(milliseconds: 180),
          pageBuilder: (context, _, __) => builder(context),
          transitionsBuilder: (context, animation, _, child) {
            if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
              return child;
            }
            return FadeTransition(
              opacity: animation.drive(_fadeTween),
              child: child,
            );
          },
        );

  static final Animatable<double> _fadeTween = Tween<double>(
    begin: 0.0,
    end: 1.0,
  ).chain(CurveTween(curve: Curves.easeOutCubic));
}

/// Runs [action] only after [route]'s entrance push transition has genuinely
/// completed (ignoring Frame 1's synthetic `kAlwaysCompleteAnimation` installed
/// while [HeroController] measures the incoming route offstage).
///
/// If [route] is null or already onstage with `AnimationStatus.completed`
/// (e.g., initial home route or zero-duration transition), [action] runs on
/// the next post-frame callback. If the route is dismissed before completing,
/// [action] is skipped.
void runWhenRouteTransitionCompletes(
  ModalRoute<dynamic>? route,
  VoidCallback action,
) {
  if (route == null) {
    WidgetsBinding.instance.addPostFrameCallback((_) => action());
    return;
  }

  void attach() {
    final anim = route.animation;
    if (anim == null ||
        (!route.offstage && anim.status == AnimationStatus.completed)) {
      action();
      return;
    }
    if (anim.status == AnimationStatus.dismissed) {
      return;
    }
    void listener(AnimationStatus status) {
      if (status == AnimationStatus.dismissed) {
        anim.removeStatusListener(listener);
        return;
      }
      if (status == AnimationStatus.completed && !route.offstage) {
        anim.removeStatusListener(listener);
        action();
      }
    }

    anim.addStatusListener(listener);
  }

  // On Frame 1 of a pushed PageRoute, MaterialApp's HeroController sets
  // `route.offstage = true` and registers a post-frame callback that restores
  // `route.offstage = false` (and the real `forward` animation). Scheduling
  // `attach` on a subsequent post-frame callback ensures we always observe the
  // real transition state — including zero-duration / disableAnimations routes.
  if (route.offstage) {
    WidgetsBinding.instance.addPostFrameCallback((_) => attach());
    return;
  }

  final anim = route.animation;
  if (anim == null || anim.status == AnimationStatus.completed) {
    WidgetsBinding.instance.addPostFrameCallback((_) => action());
    return;
  }
  attach();
}

/// Runs [action] only after the enclosing [ModalRoute]'s push transition has
/// finished, keeping route animations at 120fps by deferring native bridges,
/// filesystem walks, or PTY startup until the incoming page settles.
void runAfterRouteTransition(BuildContext context, VoidCallback action) {
  runWhenRouteTransitionCompletes(ModalRoute.of(context), action);
}
