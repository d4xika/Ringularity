import 'package:flutter/material.dart';

import '../../services/user/storage_service.dart';
import '../../theme/app_colors.dart';

/// Shows a slim "demo mode" strip above every screen while the demo account is active.
///
/// Wraps the app's navigator, so pushed detail screens and bottom sheets show
/// the strip as well. The screens below are moved down instead of being
/// covered, so headers and back buttons stay fully visible. The widget tree
/// keeps the same shape in both states, so entering or leaving the demo never
/// rebuilds the navigator.
class DemoModeBanner extends StatelessWidget {
  /// The navigator or screen shown below the strip.
  final Widget child;

  /// Creates a new [DemoModeBanner] around the given [child].
  const DemoModeBanner({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: StorageService.changes,
      builder: (context, _, _) {
        final isDemo = StorageService.isDemo;
        return Column(
          children: [
            isDemo ? const _DemoModeStrip() : const SizedBox.shrink(),
            Expanded(
              child: MediaQuery.removePadding(
                context: context,
                removeTop: isDemo,
                child: child,
              ),
            ),
          ],
        );
      },
    );
  }
}

/// The visible strip with the demo label, placed below the system status bar.
class _DemoModeStrip extends StatelessWidget {
  /// Creates the demo label strip.
  const _DemoModeStrip();

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.background,
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
              decoration: BoxDecoration(
                color: AppColors.mainColor.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: AppColors.mainColor.withValues(alpha: 0.6),
                ),
              ),
              child: const Text(
                "DEMO MODE · sample data",
                style: TextStyle(
                  color: AppColors.mainColor,
                  fontSize: 11,
                  fontWeight: FontWeight.bold,
                  letterSpacing: 0.5,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
