import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:ringularity/screens/auth/register_screen.dart';
import 'package:ringularity/screens/home/main_screen.dart';
import 'package:ringularity/services/demo/demo_data.dart';
import 'package:ringularity/services/network_status_service.dart';
import 'package:ringularity/widgets/common/big_button.dart';

import '../../theme/app_colors.dart';
import '../../theme/text_styles.dart';
import 'login_screen.dart';

/// The initial landing screen of the application.
///
/// Provides navigation options to either log in as an existing user, register a new account
/// or explore the app with sample data in demo mode.
/// It also detects and blocks navigation if the device currently lacks an active internet connection.
class StartScreen extends StatefulWidget {
  /// Indicates whether the application is currently running without an active internet connection.
  final bool isOffline;

  /// Creates a new [StartScreen] instance.
  const StartScreen({super.key, this.isOffline = false});

  @override
  State<StartScreen> createState() => _StartScreenState();
}

class _StartScreenState extends State<StartScreen> {
  @override
  void initState() {
    super.initState();

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (widget.isOffline) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text("You are offline!")));
        return;
      }
    });
  }

  /// Evaluates the network state and navigates to the provided [screen].
  /// Triggers a warning Snackbar if the app is offline instead of navigating.
  void _navigateTo(Widget screen) {
    if (widget.isOffline) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text("You are offline! Login/Register not available."),
        ),
      );
      return;
    }

    Navigator.push(context, MaterialPageRoute(builder: (context) => screen));
  }

  /// Prevents a second demo start while the sample data is being written.
  bool _startingDemo = false;

  /// Opens the app with local sample data; works offline and never contacts the backend or a ring.
  Future<void> _startDemo() async {
    if (_startingDemo) return;
    setState(() => _startingDemo = true);
    final networkStatus = context.read<NetworkStatusService>();
    await DemoData.startDemo();
    networkStatus.setOnline(true);
    if (!mounted) return;
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(builder: (context) => const MainScreen()),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBody: true,
      body: Container(
        decoration: const BoxDecoration(
          image: DecorationImage(
            image: AssetImage('assets/starry_night_bg.png'),
            fit: BoxFit.cover,
          ),
        ),
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20.0),
            child: Column(
              children: [
                const Spacer(flex: 1),

                Align(
                  alignment: Alignment.centerLeft,
                  child: Text("Hello stranger!", style: AppTextStyles.title),
                ),

                const Spacer(flex: 1),

                Flexible(
                  flex: 4,
                  child: Image.asset(
                    'assets/logo_transparent.png',
                    fit: BoxFit.contain,
                  ),
                ),

                const Spacer(flex: 1),

                Column(
                  children: [
                    BigButton(
                      child: const Text(
                        "Login",
                        style: AppTextStyles.buttonLabel,
                      ),
                      onPressed: () {
                        _navigateTo(const LoginScreen());
                      },
                    ),

                    const SizedBox(height: 16),

                    BigButton(
                      child: const Text(
                        "Register",
                        style: AppTextStyles.buttonLabel,
                      ),
                      onPressed: () {
                        _navigateTo(const RegisterScreen());
                      },
                    ),

                    const SizedBox(height: 40),

                    SizedBox(
                      width: double.infinity,
                      height: 60,
                      child: OutlinedButton.icon(
                        onPressed: _startingDemo ? null : _startDemo,
                        style: OutlinedButton.styleFrom(
                          backgroundColor: AppColors.mainColor.withValues(
                            alpha: 0.12,
                          ),
                          side: const BorderSide(
                            color: AppColors.mainColor,
                            width: 2,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(16),
                          ),
                        ),
                        icon: const Icon(
                          Icons.play_circle_fill,
                          color: AppColors.mainColor,
                          size: 28,
                        ),
                        label: Text(
                          "Try Demo Mode",
                          style: AppTextStyles.buttonLabel.copyWith(
                            color: AppColors.mainColor,
                            fontSize: 20,
                          ),
                        ),
                      ),
                    ),

                    const SizedBox(height: 8),

                    Text(
                      "No account or ring needed – explore with sample data",
                      textAlign: TextAlign.center,
                      style: AppTextStyles.bodygrey.copyWith(fontSize: 13),
                    ),
                  ],
                ),
                const Spacer(flex: 2),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
