import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:ringularity/models/activity_model.dart';
import 'package:ringularity/models/sleep_data_model.dart';
import 'package:ringularity/services/health/vitals_storage_service.dart';
import 'package:ringularity/services/network_status_service.dart';
import 'package:ringularity/services/notifications_service.dart';
import 'package:ringularity/services/user/storage_service.dart';

import 'ble_api_sync.dart';
import 'ble_constants.dart';
import 'ble_history_sync.dart';
import 'ble_connection_manager.dart';
import 'ble_data_manager.dart';
import 'ble_data_processor.dart';
import 'ble_logger.dart';
import 'ble_scanner.dart';
import 'ble_sensor_controller.dart';
import 'packet_factory.dart';

/// The central Facade service orchestrating all BLE interactions and state.
///
/// Designed as a Singleton, it simplifies access for the UI layer by delegating
/// specific domains (Scanning, Connecting, Processing, Logging) to dedicated sub-managers.
/// Also handles application lifecycle events to trigger "Smart Syncs" when the app opens.
class BleService extends ChangeNotifier with WidgetsBindingObserver {
  BluetoothAdapterState _adapterState = BluetoothAdapterState.unknown;

  /// Exposes the physical state of the phone's Bluetooth chip (On, Off, Unauthorized).
  BluetoothAdapterState get adapterState => _adapterState;

  static final BleService _instance = BleService._internal();

  /// Returns the singleton instance of the [BleService].
  factory BleService() => _instance;

  /// Creates an isolated service for exercising the complete sync with a fake ring.
  @visibleForTesting
  factory BleService.test({
    required BleConnectionManager Function(BleDataProcessor) connectionFactory,
    required BleDataManager dataManager,
    required BleApiSync apiSync,
    BleSensorController? sensorController,
  }) => BleService._internal(
    connectionFactory: connectionFactory,
    dataManager: dataManager,
    apiSync: apiSync,
    sensorController: sensorController,
  );

  /// Wires protocol, connection and account listeners, with injectable sync dependencies for tests.
  BleService._internal({
    BleConnectionManager Function(BleDataProcessor)? connectionFactory,
    BleDataManager? dataManager,
    BleApiSync? apiSync,
    BleSensorController? sensorController,
  }) {
    _logger = BleLogger();
    _scanner = BleScanner();
    _networkStatus = NetworkStatusService();
    _apiSync =
        apiSync ?? BleApiSync(logger: _logger, networkStatus: _networkStatus);

    _dataManager = dataManager ?? BleDataManager(logger: _logger);

    _processor = BleDataProcessor(_dataManager);
    _historySync = BleHistorySync(processor: _processor);

    _connectionManager =
        connectionFactory?.call(_processor) ??
        BleConnectionManager(
          logger: _logger,
          onDataReceived: (data) async {
            await _processor.processData(data);
          },
          onBigDataReceived: _processor.processBigData,
        );

    _sensorController =
        sensorController ?? BleSensorController(logger: _logger);
    _sensorController.onHeartRateStopped = _dataManager.stopManualHrMeasurement;
    _dataManager.onMeasurementErrorCallback =
        _sensorController.onMeasurementError;

    _scanner.addListener(notifyListeners);
    _logger.addListener(notifyListeners);
    _sensorController.addListener(notifyListeners);

    _connectionManager.addListener(_onConnectionChanged);
    _dataManager.addListener(notifyListeners);

    _dataManager.onHeartRateReceivedCallback =
        _sensorController.onHeartRateReceived;
    _dataManager.onStressReceivedCallback = _sensorController.onStressReceived;
    _dataManager.onHrvReceivedCallback = _sensorController.onHrvReceived;
    _dataManager.onNotificationCallback = _onNotificationReceived;
    _dataManager.onActivityReceivedCallback = _checkForRunawayActivity;

    WidgetsBinding.instance.addObserver(this);
    StorageService.changes.addListener(_onAccountChanged);
  }

  Future<void> _accountDisconnect = Future.value();
  bool _disposed = false;

  /// Cancels old syncs and scans, resets account state and disconnects the previous ring.
  /// Reconnects only after loading the new account’s remembered device and goals.
  void _onAccountChanged() {
    _historySync.cancelAll();
    _stopPeriodicSyncTimer();
    final stoppedScan = _scanner.resetAccount();
    _sensorController.resetAccount();
    _fullSyncFuture = null;
    _isSyncing = false;
    _lastSyncTime = null;
    _isAutoConnecting = false;
    _lastAutoConnectAttempt = null;
    _isActivitySessionActive = false;
    _lastRunawayStopTimestamp = null;
    _logger.clearLogs();
    final previousDisconnect = _accountDisconnect;
    final disconnect = _connectionManager.resetAccount();
    _accountDisconnect =
        Future.wait([
          previousDisconnect,
          disconnect,
          stoppedScan,
        ]).then<void>((_) {}).catchError((Object error) {
          debugPrint('Ring disconnect failed: $error');
        });
    final owner = StorageService.currentSession;
    if (owner != null) {
      Future<void>(
        () => StorageService.inSession(() async {
          await _accountDisconnect;
          if (_disposed || !owner.isCurrent) {
            return;
          }
          await _connectionManager.loadLastDeviceId();
          if (_disposed || !owner.isCurrent) {
            return;
          }
          await loadGoals();
          if (!_disposed && owner.isCurrent) {
            _checkAutoConnect();
          }
        }, session: owner),
      ).catchError((Object error) {
        debugPrint('Account ring setup: $error');
      });
    }
    notifyListeners();
  }

  late final BleLogger _logger;
  late final BleScanner _scanner;
  late final BleSensorController _sensorController;
  late final BleConnectionManager _connectionManager;
  late final BleDataManager _dataManager;
  late final BleDataProcessor _processor;
  late final BleHistorySync _historySync;
  Future<bool>? _fullSyncFuture;
  late BleApiSync _apiSync;
  late NetworkStatusService _networkStatus;

  /// Replaces the temporary network status tracker with the global one from the Provider tree.
  void initNetworkStatus(NetworkStatusService networkStatus) {
    _networkStatus = networkStatus;
    _apiSync.dispose();
    _apiSync = BleApiSync(logger: _logger, networkStatus: _networkStatus);
  }

  // --- Facade: Expose properties for UI ---

  List<String> get protocolLog => _logger.protocolLog;
  String get lastLog => _logger.lastLog;
  void addToProtocolLog(String message, {bool isTx = false}) =>
      _logger.addToProtocolLog(message, isTx: isTx);

  bool get isScanning => _scanner.isScanning;
  List<ScanResult> get scanResults => _scanner.scanResults;
  List<BluetoothDevice> get bondedDevices => _scanner.bondedDevices;

  /// Selectable rings from current advertisements and supported system connections.
  List<BluetoothDevice> get availableDevices => _scanner.availableDevices;

  /// Starts discovery for the current account after previous scan and connection cleanup completes.
  Future<void> startScan() => StorageService.inSession(() async {
    if (StorageService.isDemo) return;
    await _accountDisconnect;
    StorageService.requireSession();
    await _scanner.startScan();
    StorageService.requireSession();
  });
  Future<void> stopScan() => _scanner.stopScan();
  Future<void> loadBondedDevices() => _scanner.loadBondedDevices();

  String get status => _connectionManager.status;
  bool get isConnected => _connectionManager.isConnected;

  /// Connection state for display only; the demo account shows a simulated ring.
  bool get displayConnected => isConnected || StorageService.isDemo;
  bool get isConnecting => _connectionManager.isConnecting;
  String? get currentDeviceId => _connectionManager.currentDeviceId;
  String? get currentDeviceName => _connectionManager.currentDeviceName;
  String? get lastKnownId => _connectionManager.lastDeviceId;

  /// Latest requested pulse reading for the live panel, separate from the daily average.
  int? get heartRateReading => _sensorController.heartRateReading;

  /// Latest requested stress reading, retained after the measurement stops.
  int? get stressReading => _sensorController.stressReading;

  /// Latest requested HRV reading, retained after the measurement stops.
  int? get hrvReading => _sensorController.hrvReading;

  bool get isMeasuringHeartRate => _sensorController.isMeasuringHeartRate;
  bool get isMeasuringStress => _sensorController.isMeasuringStress;
  bool get isMeasuringHrv => _sensorController.isMeasuringHrv;
  bool get isMeasuringRawPPG => _sensorController.isMeasuringRawPPG;

  BleDataManager get dataManager => _dataManager;
  int get batteryLevel => _dataManager.batteryLevel;

  /// Battery level for display only; the demo account shows a fixed simulated value.
  int get displayBatteryLevel =>
      StorageService.isDemo ? 76 : _dataManager.batteryLevel;
  int get heartRate => _dataManager.heartRate;
  String get heartRateTime => _dataManager.heartRateTime;
  int get stress => _dataManager.stress;
  String get stressTime => _dataManager.stressTime;
  int get hrv => _dataManager.hrv;
  int get avgHrv => _dataManager.avgHrv;
  String get hrvTime => _dataManager.hrvTime;
  int get steps => _dataManager.steps;
  int get realTimeSteps => _dataManager.realTimeSteps;
  String get stepsTime => _dataManager.stepsTime;
  int get distance => _dataManager.distance;
  int get activeMinutes => _dataManager.activeMinutes;
  int get totalSleepMinutes => _dataManager.totalSleepMinutes;

  int get goalSteps => _dataManager.goalSteps;
  double get goalSleep => _dataManager.goalSleep;
  int get goalActivity => _dataManager.goalActivity;

  /// Loads locally cached user fitness goals into the data manager.
  Future<void> loadGoals() async {
    final prefs = await AccountPreferences.getInstance();
    final int steps = prefs.getInt('targetSteps') ?? 10000;
    final double sleep = prefs.getDouble('targetSleep') ?? 8.0;
    final int activity = prefs.getInt('targetActivity') ?? 30;
    _dataManager.setGoals(steps: steps, sleep: sleep, activity: activity);
  }

  /// Persists new fitness goals locally and applies them to the current session.
  Future<void> updateGoals(int steps, double sleep, int activity) async {
    return StorageService.inSession(() async {
      _dataManager.setGoals(steps: steps, sleep: sleep, activity: activity);
      final prefs = await AccountPreferences.getInstance();
      StorageService.requireSession();
      await prefs.setInt('targetSteps', steps);
      StorageService.requireSession();
      await prefs.setDouble('targetSleep', sleep);
      StorageService.requireSession();
      await prefs.setInt('targetActivity', activity);
      StorageService.requireSession();
    });
  }

  int get activitySteps => _dataManager.activitySteps;
  int get activityDuration => _dataManager.activityDuration;

  List<Point> get hrHistory => _dataManager.hrHistory;
  List<Point> get stressHistory => _dataManager.stressHistory;
  List<Point> get hrvHistory => _dataManager.hrvHistory;
  List<Point> get stepsHistory => _dataManager.stepsHistory;
  List<SleepData> get sleepHistory => _dataManager.sleepHistory;

  /// Returns a date-specific snapshot without switching the global history selection.
  DailyVitals getVitalsForDate(DateTime date) =>
      _dataManager.vitalsForDate(date);

  /// Returns valid sleep minutes for one date without reusing the selected day’s totals.
  int getSleepMinutesForDate(DateTime date) =>
      _dataManager.getSleepMinutesForDate(date);

  List<SleepData> getSleepDataForDate(DateTime date) =>
      _dataManager.getSleepDataForDate(date);

  String get totalSleepTimeFormatted => _dataManager.totalSleepTimeFormatted;

  Stream<List<int>> get accelStream => _dataManager.accelStream;
  Stream<List<int>> get ppgStream => _dataManager.ppgStream;

  DateTime get selectedDate => _dataManager.selectedDate;

  /// Requests the underlying data manager to swap context to a new date, triggering API downloads if necessary.
  void setSelectedDate(DateTime date) async {
    _dataManager.setSelectedDate(date);

    if (!DateUtils.isSameDay(date, DateTime.now())) {
      await _apiSync.downloadForDate(date: date, dataManager: _dataManager);
    }
  }

  bool get hrAutoEnabled => _dataManager.hrAutoEnabled;
  int get hrInterval => _dataManager.hrInterval;
  bool get stressAutoEnabled => _dataManager.stressAutoEnabled;
  bool get hrvAutoEnabled => _dataManager.hrvAutoEnabled;

  bool _isSyncing = false;
  bool get isSyncing => _isSyncing;

  DateTime? _lastSyncTime;
  Timer? _periodicSyncTimer;
  final Duration _syncInterval = const Duration(minutes: 60);
  final Duration _minSyncDelay = const Duration(minutes: 15);

  bool _isActivitySessionActive = false;
  bool get isActivitySessionActive => _isActivitySessionActive;

  DateTime? _lastRunawayStopTimestamp;

  @override
  void dispose() {
    _disposed = true;
    StorageService.changes.removeListener(_onAccountChanged);
    WidgetsBinding.instance.removeObserver(this);
    _sensorController.dispose();
    _periodicSyncTimer?.cancel();
    _scanner.removeListener(_checkAutoConnect);
    _historySync.cancelAll();
    _connectionManager.removeListener(_onConnectionChanged);
    _connectionManager.dispose();
    _dataManager.dispose();
    _logger.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      debugPrint(
        "App Resumed - Checking Smart Sync... Connected: $isConnected",
      );

      if (isConnected) {
        getBatteryLevel();
      }

      if (!isConnected) {
        _scanner.loadBondedDevices(notify: false).then((_) {
          _checkAutoConnect();
        });
      }

      triggerSmartSync();
    }
  }

  /// Bootstraps the BLE architecture by requesting OS permissions and configuring baseline tracking logic.
  Future<void> init() async {
    _dataManager.onActivityReceivedCallback = _checkForRunawayActivity;

    if (Platform.isAndroid) {
      await [
        Permission.location,
        Permission.bluetoothScan,
        Permission.bluetoothConnect,
        Permission.notification,
      ].request();
    }

    FlutterBluePlus.adapterState.listen((state) {
      _adapterState = state;
      notifyListeners();
      debugPrint("Bluetooth Adapter State: $state");
    });

    await _scanner.loadBondedDevices();
    if (StorageService.currentSession != null) {
      try {
        await StorageService.inSession(() async {
          await _connectionManager.loadLastDeviceId();
          StorageService.requireSession();
          await loadGoals();
        });
      } on SessionExpired {
        return;
      }
    }

    _scanner.removeListener(_checkAutoConnect);
    _scanner.addListener(_checkAutoConnect);

    _checkAutoConnect();
  }

  /// Wires the  storage engine directly into the fast-moving memory manager.
  void initVitalsStorage(VitalsStorageService storage) {
    _dataManager.setStorageService(storage);
    debugPrint("BleService: VitalsStorageService connected with DataManager.");
  }

  bool _isAutoConnecting = false;
  DateTime? _lastAutoConnectAttempt;
  final Duration _autoConnectCooldown = const Duration(seconds: 30);

  /// Evaluates whether the system should silently attempt to reconnect to the most recent ring.
  void _checkAutoConnect() {
    if (StorageService.currentSession == null || StorageService.isDemo) {
      return;
    }
    if (_connectionManager.isConnected ||
        _connectionManager.status.startsWith("Connecting") ||
        _isAutoConnecting) {
      return;
    }

    if (_lastAutoConnectAttempt != null &&
        DateTime.now().difference(_lastAutoConnectAttempt!) <
            _autoConnectCooldown) {
      return;
    }

    if (_connectionManager.lastDeviceId == null) {
      return;
    }

    final String targetId = _connectionManager.lastDeviceId!;

    BluetoothDevice? target;

    try {
      target = _scanner.bondedDevices.firstWhere(
        (d) => d.remoteId.toString() == targetId,
      );
    } catch (_) {}

    if (target == null) {
      try {
        final match = _scanner.scanResults.firstWhere(
          (r) => r.device.remoteId.toString() == targetId,
        );
        target = match.device;

        if (isScanning) {
          stopScan();
        }
      } catch (_) {}
    }

    if (target != null) {
      _isAutoConnecting = true;
      _lastAutoConnectAttempt = DateTime.now();
      debugPrint("Triggering Auto-Connect to: ${target.remoteId.toString()}");
      final owner = StorageService.requireSession();
      connectToDevice(target)
          .then((_) {
            if (_disposed || !owner.isCurrent) {
              return;
            }
            _isAutoConnecting = false;
          })
          .catchError((e) {
            if (_disposed || !owner.isCurrent) {
              return;
            }
            _isAutoConnecting = false;
          });
    } else {
      if (!isScanning) {
        debugPrint(
          "Auto-Connect: Device not visible, starting scan to find $targetId...",
        );
        startScan();
      }
    }
  }

  /// Attaches the service layer to a physical device and executes initial handshake protocols.
  Future<void> connectToDevice(BluetoothDevice device) async {
    if (StorageService.isDemo) return;
    return StorageService.inSession(() async {
      try {
        await _accountDisconnect;
        StorageService.requireSession();
        await _connectionManager.connectToDevice(device);
        StorageService.requireSession();

        _sensorController.sendCommand = _connectionManager.sendData;

        await startPairing();
        StorageService.requireSession();

        await syncSettingsToRing();
        StorageService.requireSession();

        _startPeriodicSyncTimer();
        triggerSmartSync();
      } catch (e) {
        // Errors bubbled up from Manager
      }
    });
  }

  /// Terminates the BLE link cleanly.
  Future<void> disconnect() async {
    _historySync.cancelAll();
    _stopPeriodicSyncTimer();
    _sensorController.resetAccount();
    await _connectionManager.disconnect();
  }

  /// Routes asynchronous notifications (like sync completion triggers) to the correct processing logic.
  void _onNotificationReceived(int type) {
    if (_isSyncing) {
      return;
    }
    if (type == 0x01) {
      _syncNotificationHistory();
    } else if (type == 0x03 || type == 0x2C) {
      _syncNotificationHistory(includeStress: true);
    }
  }

  /// Refreshes notification-triggered history without starting overlapping requests.
  Future<void> _syncNotificationHistory({bool includeStress = false}) async {
    return StorageService.inSession(() async {
      final owner = StorageService.requireSession();
      try {
        await syncHeartRateHistory(date: DateTime.now());
        StorageService.requireSession();
        if (includeStress) {
          await syncStressHistory(date: DateTime.now());
          StorageService.requireSession();
        }
      } catch (error) {
        if (!owner.isCurrent) {
          return;
        }
        _logger.setLastLog('History refresh failed: $error');
      }
    });
  }

  /// Cancels a waiting transfer immediately when the BLE connection drops.
  void _onConnectionChanged() {
    if (!isConnected) {
      _historySync.cancel(
        StateError('Ring disconnected during history transfer'),
      );
    }
    notifyListeners();
  }

  /// Detects if the ring enters a workout state without the app's consent and forcefully terminates it.
  void _checkForRunawayActivity() {
    if (!_isActivitySessionActive) {
      final now = DateTime.now();

      if (_lastRunawayStopTimestamp != null &&
          now.difference(_lastRunawayStopTimestamp!) <
              const Duration(seconds: 15)) {
        return;
      }

      debugPrint("Runaway Activity Detected! Sending FORCE STOP...");
      addToProtocolLog("Runaway Activity - Force Stopping", isTx: true);

      _lastRunawayStopTimestamp = now;

      _connectionManager.sendData(PacketFactory.endActivity());

      final owner = StorageService.currentSession;
      Future.delayed(const Duration(milliseconds: 300), () {
        if (owner == null || !owner.isCurrent) {
          return;
        }
        _connectionManager.sendData(
          PacketFactory.createPacket(command: 0x77, data: [0x02]),
        );
      });
    }
  }

  /// Evaluates timing constraints before allowing a full sequential sync with both the ring and the cloud.
  Future<bool> triggerSmartSync({bool force = false}) async {
    final running = _fullSyncFuture;
    if (running != null) {
      return running;
    }
    if (!isConnected || StorageService.currentSession == null) {
      return false;
    }
    final now = DateTime.now();
    if (!force &&
        _lastSyncTime != null &&
        now.difference(_lastSyncTime!) < _minSyncDelay) {
      return true;
    }
    final owner = StorageService.requireSession();
    final success = await startFullSyncSequence();
    if (!owner.isCurrent) {
      return false;
    }
    if (success) {
      _lastSyncTime = DateTime.now();
    }
    return success;
  }

  /// Bypasses timing locks and forces an immediate data pull.
  Future<void> syncAllData() async {
    await triggerSmartSync(force: true);
  }

  void _startPeriodicSyncTimer() {
    _periodicSyncTimer?.cancel();
    _periodicSyncTimer = Timer.periodic(_syncInterval, (timer) {
      triggerSmartSync();
    });
  }

  void _stopPeriodicSyncTimer() {
    _periodicSyncTimer?.cancel();
    _periodicSyncTimer = null;
  }

  /// Submits the initial setup properties required to register the phone as a master device to the ring.
  Future<void> startPairing() async {
    return StorageService.inSession(() async {
      addToProtocolLog("TX: 04 ... (Set Name)", isTx: true);
      await _connectionManager.sendData(
        PacketFactory.createSetPhoneNamePacket(),
      );
      StorageService.requireSession();
      await Future.delayed(const Duration(milliseconds: 200));
      StorageService.requireSession();

      addToProtocolLog("TX: 01 ... (Set Time)", isTx: true);
      await _connectionManager.sendData(PacketFactory.createSetTimePacket());
      StorageService.requireSession();
      await Future.delayed(const Duration(milliseconds: 200));
      StorageService.requireSession();

      addToProtocolLog("TX: Battery", isTx: true);
      await getBatteryLevel();
      StorageService.requireSession();
    });
  }

  Future<void> syncTime() => normalizeTime();

  /// Forces the ring's internal clock to match the local timezone of the phone.
  Future<void> normalizeTime() async {
    await _connectionManager.sendData(PacketFactory.createSetTimePacket());
  }

  /// Shares one full sync between callers instead of interleaving ring requests.
  Future<bool> startFullSyncSequence() {
    final running = _fullSyncFuture;
    if (running != null) {
      return running;
    }
    if (StorageService.currentSession == null) {
      return Future.value(false);
    }
    final owner = StorageService.requireSession();
    final result = StorageService.inSession(
      () => Future<bool>.microtask(() {
        if (!owner.isCurrent) {
          return false;
        }
        return _runFullSyncSequence();
      }),
    );
    _fullSyncFuture = result;
    return result.whenComplete(() {
      if (identical(_fullSyncFuture, result)) {
        _fullSyncFuture = null;
      }
    });
  }

  /// Fetches yesterday and today independently of the displayed calendar date.
  ///
  /// Verified ring transfers are cached before cloud work. Failed transfers leave
  /// existing records intact and keep the overall result incomplete for retry.
  Future<bool> _runFullSyncSequence() async {
    final owner = StorageService.requireSession();
    if (!isConnected) {
      return false;
    }
    _isSyncing = true;
    notifyListeners();
    final failures = <String>[];
    try {
      await _dataManager.storageReady;
      owner.check();
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      final ringDates = <DateTime>{
        DateTime(now.year, now.month, now.day - 1),
        today,
      };
      final selected = DateTime(
        selectedDate.year,
        selectedDate.month,
        selectedDate.day,
      );
      final selectedOffset = PacketFactory.dayOffset(selected, today);
      if (selectedOffset >= 0 && selectedOffset <= 6) {
        ringDates.add(selected);
      }
      for (final date in ringDates) {
        final requests = <String, Future<void> Function()>{
          'steps': () => syncStepsHistory(date: date),
          'heart rate': () => syncHeartRateHistory(date: date),
          'stress': () => syncStressHistory(date: date),
          'HRV': () => syncHrvHistory(date: date),
        };
        for (final entry in requests.entries) {
          try {
            owner.check();
            await entry.value();
            owner.check();
          } catch (error) {
            owner.check();
            failures.add('${date.toIso8601String()} ${entry.key}: $error');
          }
        }
      }
      owner.check();
      try {
        await syncSleepHistory();
      } catch (error) {
        failures.add('sleep: $error');
      }
      owner.check();
      await _dataManager.flush();
      owner.check();
      final cloudDates = {..._dataManager.cachedDates, ...ringDates};
      for (final date in cloudDates) {
        owner.check();
        if (!await _apiSync.syncWithCloud(
          date: date,
          dataManager: _dataManager,
        )) {
          failures.add('cloud ${date.toIso8601String()}');
        }
      }
      owner.check();
      if (failures.isEmpty) {
        _logger.setLastLog('Full Sync Completed');
        return true;
      }
      _logger.setLastLog('Sync incomplete: ${failures.join('; ')}');
      return false;
    } catch (error) {
      if (!owner.isCurrent) {
        return false;
      }
      _logger.setLastLog('Sync failed: $error');
      return false;
    } finally {
      if (owner.isCurrent) {
        _isSyncing = false;
        notifyListeners();
      }
    }
  }

  // --- Cloud Data Sync Methods ---

  Future<void> uploadDataToCloud() async {
    await _apiSync.uploadForDate(date: selectedDate, dataManager: _dataManager);
  }

  Future<void> downloadDataFromCloud() async {
    await _apiSync.downloadForDate(
      date: selectedDate,
      dataManager: _dataManager,
    );
  }

  Future<void> syncGoals() async {
    await _connectionManager.sendData(PacketFactory.requestGoals());
  }

  /// Requests all advertised heart-rate packets for one calendar date.
  Future<void> syncHeartRateHistory({DateTime? date}) {
    final target = date ?? selectedDate;
    return _historySync.request(
      command: BleConstants.cmdGetHeartRateLog,
      date: target,
      send: (_, _) => _connectionManager.sendData(
        PacketFactory.getHeartRateLogPacket(target),
      ),
    );
  }

  /// Fetches dated stress history, using the echoed day offset in the response.
  Future<void> syncStressHistory({DateTime? date}) {
    final target = date ?? selectedDate;
    return _historySync.request(
      command: BleConstants.cmdStressSync,
      date: target,
      send: (_, reference) => _connectionManager.sendData(
        PacketFactory.getStressHistoryPacket(
          dayOffset: PacketFactory.dayOffset(target, reference),
        ),
      ),
    );
  }

  /// Fetches dated HRV history, preserving little-endian sample pairs.
  Future<void> syncHrvHistory({DateTime? date}) {
    final target = date ?? selectedDate;
    return _historySync.request(
      command: BleConstants.cmdHrvSync,
      date: target,
      send: (_, reference) => _connectionManager.sendData(
        PacketFactory.getHrvLogPacket(
          dayOffset: PacketFactory.dayOffset(target, reference),
        ),
      ),
    );
  }

  /// Waits for a complete multi-day sleep frame, falling back to the legacy request.
  Future<void> syncSleepHistory() {
    return _historySync.request(
      command: BleConstants.cmdBigData,
      date: DateTime.now(),
      send: (attempt, _) async {
        await _connectionManager.sendData(PacketFactory.createBindRequest());
        final packet = PacketFactory.createSleepRequestPacket(
          legacy: attempt > 0,
        );
        if (_connectionManager.hasV2Service) {
          await _connectionManager.sendDataV2(packet);
        } else {
          await _connectionManager.sendData(packet);
        }
      },
    );
  }

  Future<void> getBatteryLevel() async =>
      await _connectionManager.sendData(PacketFactory.getBatteryPacket());

  // Auto Settings
  /// Applies the heart-rate interval to the ring and stores it for the owning account.
  /// A non-positive interval disables automatic heart-rate measurements.
  Future<void> setAutoHrInterval(int minutes) async {
    return StorageService.inSession(() async {
      _dataManager.updateAutoConfig("HR", minutes > 0);
      if (minutes > 0) {
        _dataManager.hrInterval = minutes;
      }

      final int enabledVal = minutes > 0 ? 0x01 : 0x00;
      final int intervalVal = minutes > 0 ? minutes : 0;
      await _connectionManager.sendData(
        PacketFactory.createPacket(
          command: 0x16,
          data: [0x02, enabledVal, intervalVal],
        ),
      );
      StorageService.requireSession();

      final prefs = await AccountPreferences.getInstance();
      StorageService.requireSession();
      await prefs.setInt('hrInterval', minutes);
      StorageService.requireSession();
    });
  }

  /// Updates automatic stress monitoring on the ring and in the owning account’s preferences.
  Future<void> setAutoStress(bool enabled) async {
    return StorageService.inSession(() async {
      _dataManager.updateAutoConfig("Stress", enabled);
      await _connectionManager.sendData(
        PacketFactory.createPacket(
          command: 0x36,
          data: [0x02, enabled ? 1 : 0],
        ),
      );
      StorageService.requireSession();
      final prefs = await AccountPreferences.getInstance();
      StorageService.requireSession();
      await prefs.setBool('stressEnabled', enabled);
      StorageService.requireSession();
    });
  }

  /// Updates automatic HRV monitoring on the ring and in the owning account’s preferences.
  Future<void> setAutoHrv(bool enabled) async {
    return StorageService.inSession(() async {
      _dataManager.updateAutoConfig("HRV", enabled);
      await _connectionManager.sendData(
        PacketFactory.createPacket(
          command: 0x38,
          data: [0x02, enabled ? 1 : 0],
        ),
      );
      StorageService.requireSession();
      final prefs = await AccountPreferences.getInstance();
      StorageService.requireSession();
      await prefs.setBool('hrvEnabled', enabled);
      StorageService.requireSession();
    });
  }

  /// Pushes all locally persisted automated measurement interval preferences to the hardware ring.
  Future<void> syncSettingsToRing() async {
    return StorageService.inSession(() async {
      await normalizeTime();
      StorageService.requireSession();
      final prefs = await AccountPreferences.getInstance();
      StorageService.requireSession();
      final int? hr = prefs.getInt('hrInterval');
      if (hr != null) await setAutoHrInterval(hr);
      StorageService.requireSession();
      final bool? stress = prefs.getBool('stressEnabled');
      if (stress != null) await setAutoStress(stress);
      StorageService.requireSession();
      final bool? hrv = prefs.getBool('hrvEnabled');
      if (hrv != null) await setAutoHrv(hrv);
      StorageService.requireSession();

      await Future.delayed(const Duration(milliseconds: 500));
      StorageService.requireSession();
      await readAutoSettings();
      StorageService.requireSession();
    });
  }

  Future<void> setHeartRateMonitoring(bool enabled) =>
      setAutoHrInterval(enabled ? 5 : 0);
  Future<void> setStressMonitoring(bool enabled) => setAutoStress(enabled);

  Future<void> factoryReset() async => await _connectionManager.sendData(
    PacketFactory.createPacket(command: 0xFF, data: [0x66, 0x66]),
  );
  Future<void> rebootRing() async => await _connectionManager.sendData(
    PacketFactory.createPacket(command: 0x08, data: [0x05]),
  );

  Future<void> turnOnBluetooth() async {
    if (Platform.isAndroid) {
      await FlutterBluePlus.turnOn();
    }
  }

  Future<void> sendRawPacket(List<int> packet) async =>
      await _connectionManager.sendData(packet);

  Future<void> enableRawData() async =>
      await _connectionManager.sendData(PacketFactory.enableRawDataPacket());
  Future<void> disableRawData() async =>
      await _connectionManager.sendData(PacketFactory.disableRawDataPacket());

  /// Completely severs the tie to the current ring, clearing caches and breaking the native OS bond.
  Future<void> unpairRing() async {
    debugPrint("Unpairing Ring...");

    BluetoothDevice? deviceToUnpair = _connectionManager.connectedDevice;

    if (deviceToUnpair == null && _connectionManager.lastDeviceId != null) {
      await _scanner.loadBondedDevices();
      try {
        deviceToUnpair = _scanner.bondedDevices.firstWhere(
          (d) => d.remoteId.toString() == _connectionManager.lastDeviceId,
        );
      } catch (_) {}
    }

    if (deviceToUnpair != null) {
      try {
        await deviceToUnpair.removeBond();
        debugPrint("Unpairing: Bond removed for ${deviceToUnpair.remoteId}");
      } catch (e) {
        debugPrint("Unpairing Error: $e");
      }
    } else {
      debugPrint("Unpairing: No device found to unbond.");
    }

    await disconnect();
    await _connectionManager.clearLastDeviceId();
  }

  Future<void> startRealTimeHeartRate() => startHeartRate();
  Future<void> stopRealTimeHeartRate() => stopHeartRate();

  /// Starts a buffered pulse measurement and clears manual buffering if the start command fails.
  Future<void> startHeartRate() async {
    _dataManager.startManualHrMeasurement();
    try {
      await _sensorController.startHeartRate();
    } catch (_) {
      _dataManager.stopManualHrMeasurement();
      rethrow;
    }
  }

  /// Stops pulse streaming and finalizes its median through the sensor completion callback.
  Future<void> stopHeartRate() => _sensorController.stopHeartRate();

  Future<void> startRawPPG() => _sensorController.startRawPPG();
  Future<void> stopRawPPG() => _sensorController.stopRawPPG();
  Future<void> startStressTest() async {
    if (_sensorController.isMeasuringHeartRate) {
      await _sensorController.stopHeartRate();
    }
    await _sensorController.startStressTest();
  }

  Future<void> stopStressTest() => _sensorController.stopStressTest();
  Future<void> startRealTimeHrv() => _sensorController.startRealTimeHrv();
  Future<void> stopRealTimeHrv() => _sensorController.stopRealTimeHrv();

  /// Requests monitoring settings in sequence, stopping if the account changes between commands.
  Future<void> readAutoSettings() async {
    return StorageService.inSession(() async {
      if (!_connectionManager.isConnected) return;
      await _connectionManager.sendData(
        PacketFactory.createPacket(command: 0x16, data: [0x01]),
      );
      StorageService.requireSession();
      await Future.delayed(const Duration(milliseconds: 300));
      StorageService.requireSession();
      await _connectionManager.sendData(
        PacketFactory.createPacket(command: 0x2C, data: [0x01]),
      );
      StorageService.requireSession();
      await Future.delayed(const Duration(milliseconds: 300));
      StorageService.requireSession();
      await _connectionManager.sendData(
        PacketFactory.createPacket(command: 0x36, data: [0x01]),
      );
      StorageService.requireSession();
      await Future.delayed(const Duration(milliseconds: 300));
      StorageService.requireSession();
      await _connectionManager.sendData(
        PacketFactory.createPacket(command: 0x38, data: [0x01]),
      );
      StorageService.requireSession();
    });
  }

  Future<void> findDevice() async {
    if (!_connectionManager.isConnected) return;
    await _connectionManager.sendData(PacketFactory.createFindDevicePacket());
  }

  /// Fetches dated quarter-hour buckets and waits for every advertised row.
  Future<void> syncStepsHistory({DateTime? date}) {
    final target = date ?? selectedDate;
    return _historySync.request(
      command: BleConstants.cmdGetStepsLog,
      date: target,
      send: (_, reference) => _connectionManager.sendData(
        PacketFactory.getStepsPacket(
          dayOffset: PacketFactory.dayOffset(target, reference),
        ),
      ),
    );
  }

  /// Sends termination commands for every possible live measurement, useful for error recovery.
  Future<void> forceStopEverything() async {
    return StorageService.inSession(() async {
      try {
        await disableRawData();
        StorageService.requireSession();
        if (_sensorController.isMeasuringHeartRate) {
          await _sensorController.stopHeartRate();
          StorageService.requireSession();
        }
        if (_sensorController.isMeasuringStress) {
          await _sensorController.stopStressTest();
          StorageService.requireSession();
        }
        if (_sensorController.isMeasuringHrv) {
          await _sensorController.stopRealTimeHrv();
          StorageService.requireSession();
        }
        if (_sensorController.isMeasuringRawPPG) {
          await _sensorController.stopRawPPG();
          StorageService.requireSession();
        }

        await _connectionManager.sendData(PacketFactory.disableHeartRate());
        StorageService.requireSession();
      } catch (e) {
        debugPrint("Error force stopping: $e");
      }
    });
  }

  // --- Activity Control ---

  /// Prepares the ring to track high-fidelity data suitable for a workout session.
  Future<void> startActivity(ActivityType type) async {
    if (StorageService.isDemo) return;
    return StorageService.inSession(() async {
      _isActivitySessionActive = true;
      notifyListeners();

      int typeId = 0x01;
      switch (type) {
        case ActivityType.walk:
          typeId = 0x01;
          break;
        case ActivityType.run:
          typeId = 0x02;
          break;
        case ActivityType.cycling:
          typeId = 0x03;
          break;
        case ActivityType.hiking:
          typeId = 0x04;
          break;
        case ActivityType.swimming:
          typeId = 0x05;
          break;
        case ActivityType.gym:
          typeId = 0x06;
          break;
        case ActivityType.yoga:
          typeId = 0x07;
          break;
        default:
          typeId = 0x01;
      }

      addToProtocolLog("Activity Start: $type ($typeId)", isTx: true);

      _dataManager.resetActivityStats();

      await _connectionManager.sendData(PacketFactory.startActivity(typeId));
      StorageService.requireSession();

      await Future.delayed(const Duration(seconds: 1));
      StorageService.requireSession();
      await startHeartRate();
      StorageService.requireSession();
    });
  }

  /// Finalizes the workout session, stops high-frequency scanning, and clears UI lock states.
  Future<void> stopActivity() async {
    return StorageService.inSession(() async {
      _isActivitySessionActive = false;
      notifyListeners();

      addToProtocolLog("Activity Stop Sequence Initiated", isTx: true);

      await _connectionManager.sendData(
        PacketFactory.createPacket(command: 0x77, data: [0x02]),
      );
      StorageService.requireSession();

      await Future.delayed(const Duration(milliseconds: 200));
      StorageService.requireSession();
      await stopHeartRate();
      StorageService.requireSession();
      await disableRawData();
      StorageService.requireSession();

      await Future.delayed(const Duration(milliseconds: 300));
      StorageService.requireSession();
      await _connectionManager.sendData(PacketFactory.endActivity());
      StorageService.requireSession();

      addToProtocolLog("Activity Stop Sequence Completed", isTx: true);

      NotificationService.showActivityCelebration();
    });
  }
}
