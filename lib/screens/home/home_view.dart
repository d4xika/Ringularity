import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:ringularity/screens/details/goals_screen.dart';
import 'package:ringularity/services/ble/ble_api_sync.dart';
import 'package:ringularity/services/ble/ble_service.dart';
import 'package:ringularity/services/network_status_service.dart';
import 'package:ringularity/services/user/storage_service.dart';

import '../../services/health/vitals_storage_service.dart';
import '../../theme/text_styles.dart';
import '../../widgets/common/custom_scrollbar.dart';
import '../../widgets/goals/activity_rings_card.dart';
import '../../widgets/goals/battery_indicator.dart';
import '../../widgets/stat_cards/stat_card.dart';
import '../details/history_screen.dart';

/// The primary dashboard of the application.
///
/// Displays a high-level overview of the user's daily goals (Activity Rings)
/// alongside detailed metrics (Steps, HR, Sleep, Stress, HRV, Distance) in a grid layout.
/// Handles manual pull-to-refresh synchronization with the smart ring and the cloud.
class HomeView extends StatefulWidget {
  /// An optional callback used to programmatically switch to the settings tab.
  final VoidCallback? onNavigateToSettings;

  /// Creates a new [HomeView] instance.
  const HomeView({super.key, this.onNavigateToSettings});

  @override
  State<HomeView> createState() => _HomeViewState();
}

/// Coordinates the selected day, account goals and health summaries shown on the dashboard.
/// Constrains long profile names beside the sync controls and exposes the full name through a tooltip.
class _HomeViewState extends State<HomeView> {
  final ScrollController _gridScrollController = ScrollController();
  String _userName = "stranger";

  @override
  void initState() {
    super.initState();

    _loadUserData();

    // Injects the historical vitals storage into the live BLE service.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final storage = Provider.of<VitalsStorageService>(context, listen: false);
      BleService().initVitalsStorage(storage);
      debugPrint("Dashboard initialized: 7-days-cache is active.");
    });
  }

  @override
  void dispose() {
    _gridScrollController.dispose();
    super.dispose();
  }

  /// Fetches the user's profile from local secure storage to display their name.
  Future<void> _loadUserData() async {
    final version = StorageService.revision;
    final user = await StorageService.getUserProfile();
    if (!mounted || version != StorageService.revision) {
      return;
    }
    if (user != null) {
      setState(() {
        _userName = user.name;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<BleService>(
      builder: (context, service, child) {
        final apiSync = Provider.of<BleApiSync>(context);
        return Container(
          decoration: const BoxDecoration(
            image: DecorationImage(
              image: AssetImage('assets/starry_night_bg.png'),
              fit: BoxFit.cover,
            ),
          ),
          child: SafeArea(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20.0),
              child: RefreshIndicator(
                onRefresh: () async {
                  await service.triggerSmartSync(force: true);
                },
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Spacer(flex: 1),

                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                "Welcome home,",
                                style: AppTextStyles.subsubtitle,
                              ),
                              Tooltip(
                                message: _userName,
                                child: Text(
                                  _userName,
                                  style: AppTextStyles.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        Row(
                          children: [
                            if (service.isSyncing || apiSync.isSyncing)
                              const Padding(
                                padding: EdgeInsets.only(right: 8.0),
                                child: SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    valueColor: AlwaysStoppedAnimation<Color>(
                                      Colors.white,
                                    ),
                                  ),
                                ),
                              ),
                            Consumer<NetworkStatusService>(
                              builder: (context, networkStatus, _) {
                                if (StorageService.isDemo) {
                                  return const SizedBox.shrink();
                                }
                                final isOffline = !networkStatus.isOnline;
                                return IconButton(
                                  icon: Icon(
                                    Icons.cloud_sync,
                                    color: isOffline
                                        ? Colors.white38
                                        : Colors.white,
                                  ),
                                  onPressed: isOffline
                                      ? () {
                                          ScaffoldMessenger.of(
                                            context,
                                          ).showSnackBar(
                                            const SnackBar(
                                              content: Text(
                                                "Offline – cloud sync unavailable",
                                              ),
                                              backgroundColor: Colors.orange,
                                            ),
                                          );
                                        }
                                      : () async {
                                          final success = await apiSync
                                              .syncWithCloud(
                                                date: service.selectedDate,
                                                dataManager:
                                                    service.dataManager,
                                              );

                                          if (!context.mounted) return;

                                          ScaffoldMessenger.of(
                                            context,
                                          ).showSnackBar(
                                            SnackBar(
                                              content: Text(
                                                success
                                                    ? "Cloud Sync Completed"
                                                    : "Cloud Sync Failed",
                                              ),
                                              backgroundColor: success
                                                  ? Colors.green
                                                  : Colors.red,
                                            ),
                                          );
                                        },
                                );
                              },
                            ),
                            const SizedBox(width: 10),
                            BatteryIndicator(
                              percentage: service.displayBatteryLevel / 100.0,
                              isConnected: service.displayConnected,
                              onTap: widget.onNavigateToSettings,
                            ),
                          ],
                        ),
                      ],
                    ),

                    const Spacer(flex: 1),

                    Flexible(
                      flex: 11,
                      child: GestureDetector(
                        onTap: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (context) => const GoalsScreen(),
                          ),
                        ),
                        child: const ActivityRingsCard(),
                      ),
                    ),

                    const Spacer(flex: 1),

                    Expanded(
                      flex: 12,
                      child: CustomScrollbar(
                        controller: _gridScrollController,
                        child: GridView.count(
                          controller: _gridScrollController,
                          physics: const BouncingScrollPhysics(),
                          crossAxisCount: 2,
                          crossAxisSpacing: 16,
                          mainAxisSpacing: 16,
                          childAspectRatio: 1.1,
                          padding: const EdgeInsets.only(
                            bottom: 100,
                            right: 20,
                          ),
                          children: [
                            StatCard(
                              icon: Icons.directions_run,
                              value: service.steps.toString(),
                              label: "Steps",
                              onTap: () => _navigateToHistory(
                                context,
                                "Steps",
                                service.steps.toString(),
                                "steps",
                              ),
                            ),
                            StatCard(
                              icon: Icons.favorite,
                              value: service.heartRate.toString(),
                              label: "HR",
                              onTap: () => _navigateToHistory(
                                context,
                                "HR",
                                service.heartRate.toString(),
                                "bpm",
                              ),
                            ),
                            StatCard(
                              icon: Icons.nightlight_round,
                              value: service.totalSleepTimeFormatted,
                              label: "Sleep",
                              onTap: () => _navigateToHistory(
                                context,
                                "Sleep",
                                service.totalSleepTimeFormatted,
                                "",
                              ),
                            ),
                            StatCard(
                              icon: Icons.sentiment_satisfied,
                              value: service.stress.toString(),
                              label: "Stress",
                              onTap: () => _navigateToHistory(
                                context,
                                "Stress",
                                service.stress.toString(),
                                "score",
                              ),
                            ),
                            StatCard(
                              icon: Icons.monitor_heart,
                              value: service.avgHrv.toString(),
                              label: "Avg HRV",
                              onTap: () => _navigateToHistory(
                                context,
                                "HRV",
                                service.avgHrv.toString(),
                                "ms",
                              ),
                            ),
                            StatCard(
                              icon: Icons.route,
                              value:
                                  "${(service.distance / 1000).toStringAsFixed(2)}km",
                              label: "Distance",
                              onTap: () => _navigateToHistory(
                                context,
                                "Distance",
                                (service.distance / 1000).toStringAsFixed(2),
                                "km",
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  /// Navigates the user to the detailed chart view for the selected metric.
  void _navigateToHistory(
    BuildContext context,
    String title,
    String value,
    String unit,
  ) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) =>
            HistoryScreen(title: title, currentValue: value, unit: unit),
      ),
    );
  }
}
