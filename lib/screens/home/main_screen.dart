import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../services/network_status_service.dart';
import '../../services/user/storage_service.dart';
import '../../theme/app_colors.dart';
import '../../widgets/common/bottom_navigation.dart';
import 'activity_view.dart';
import 'home_view.dart';
import 'settings_view.dart';

/// The root navigation shell of the authenticated application.
///
/// Contains the main scaffold and the bottom navigation bar. Manages the state
/// to seamlessly switch between the Home, Activities, and Settings tabs.
/// Additionally monitors background network status to display offline warnings.
class MainScreen extends StatefulWidget {
  /// Creates a new [MainScreen] instance.
  const MainScreen({super.key});

  @override
  State<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends State<MainScreen> {
  int _currentIndex = 0;
  late List<Widget> _pages;
  bool _offlineSnackbarShown = false;

  @override
  void initState() {
    super.initState();
    // Inject the callback to allow child views to switch tabs
    _pages = [
      HomeView(onNavigateToSettings: _goToSettings),
      const ActivityView(),
      const SettingsView(),
    ];
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();

    // Evaluate the network stream. Show a warning snackbar exactly once per offline event.
    final networkStatus = context.watch<NetworkStatusService>();
    if (!networkStatus.isOnline && !_offlineSnackbarShown) {
      _offlineSnackbarShown = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                "Cloud sync is not working. Entering Offline Mode.",
              ),
              backgroundColor: Colors.orange,
              duration: Duration(seconds: 4),
            ),
          );
        }
      });
    } else if (networkStatus.isOnline) {
      _offlineSnackbarShown = false;
    }
  }

  /// Programmatically changes the active tab to the Settings screen (index 2).
  void _goToSettings() {
    setState(() {
      _currentIndex = 2;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBody: true,
      body: StorageService.isDemo
          ? Stack(children: [_pages[_currentIndex], const _DemoModeBadge()])
          : _pages[_currentIndex],
      bottomNavigationBar: CustomNavBar(
        selectedIndex: _currentIndex,
        onTap: (index) {
          setState(() {
            _currentIndex = index;
          });
        },
      ),
    );
  }
}

/// A small label at the top edge that reminds users they are looking at sample data.
class _DemoModeBadge extends StatelessWidget {
  const _DemoModeBadge();

  @override
  Widget build(BuildContext context) {
    return Positioned(
      top: MediaQuery.of(context).padding.top + 2,
      left: 0,
      right: 0,
      child: IgnorePointer(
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
    );
  }
}
