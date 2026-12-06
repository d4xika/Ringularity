import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:ringularity/models/sleep_data_model.dart';
import 'package:ringularity/services/health/vitals_storage_service.dart';
import 'package:ringularity/services/api/api_service.dart';
import 'package:ringularity/services/ble/ble_data_manager.dart';
import 'package:ringularity/services/ble/ble_logger.dart';
import 'package:ringularity/services/network_status_service.dart';
import 'package:ringularity/services/user/storage_service.dart';
import '../user/consent_service.dart';

/// Handles API-related data synchronization independently from the active Bluetooth connection.
///
/// Responsible for formatting local metrics and pushing them to the backend,
/// as well as pulling historical data from the cloud and injecting it into the [BleDataManager]
/// to power the UI charts. This architecture allows the app to display data without an active ring connection.
class BleApiSync extends AccountService {
  final ApiService _apiService;
  final BleLogger _logger;
  final NetworkStatusService _networkStatus;

  bool _isSyncing = false;

  /// Indicates if an upload or download process is currently in progress.
  bool get isSyncing => _isSyncing;

  /// Creates a new [BleApiSync] instance.
  BleApiSync({
    ApiService? apiService,
    required BleLogger logger,
    required NetworkStatusService networkStatus,
  }) : _apiService = apiService ?? ApiService(),
       _logger = logger,
       _networkStatus = networkStatus {
    bindAccount();
  }

  /// Clears sync state and API logs when the account changes.
  @override
  void resetAccount() {
    _isSyncing = false;
    _apiService.clearLogs();
  }

  /// Requires no disk restoration because cloud sync state is transient.
  @override
  Future<void> loadAccount() async {}

  /// Downloads cloud data for the specified [date] and populates the [dataManager].
  /// Skips requests when offline, logged out or lacking backend consent.
  Future<bool> downloadForDate({
    required DateTime date,
    required BleDataManager dataManager,
  }) {
    if (StorageService.currentSession == null ||
        StorageService.isDemo ||
        !ConsentService.instance.hasConsent) {
      return Future.value(false);
    }
    return StorageService.inSession(
      () => _downloadForDate(date: date, dataManager: dataManager),
    );
  }

  /// Downloads one day for the captured account and ignores results after ownership changes.
  Future<bool> _downloadForDate({
    required DateTime date,
    required BleDataManager dataManager,
  }) async {
    final owner = StorageService.requireSession();
    if (!_networkStatus.isOnline) {
      debugPrint('BleApiSync.downloadForDate: offline, skipping.');
      _logger.setLastLog('Cloud DL Skipped (offline)');
      return false;
    }
    _isSyncing = true;
    notifyListeners();
    try {
      await _performDownload(date, dataManager);
      owner.check();
      _networkStatus.setOnline(true);
      _logger.setLastLog('Cloud DL Success');
      return true;
    } catch (e) {
      if (!owner.isCurrent) {
        return false;
      }
      debugPrint('Download Failed: $e');
      _logger.setLastLog('Cloud DL Err: $e');
      await _networkStatus.checkNow();
      return false;
    } finally {
      if (owner.isCurrent) {
        _isSyncing = false;
        notifyListeners();
      }
    }
  }

  /// Uploads cached data from the [dataManager] for a given [date] to the cloud.
  /// Converts all local timestamps to UTC before transmission and requires an active account with consent.
  Future<bool> uploadForDate({
    required DateTime date,
    required BleDataManager dataManager,
  }) {
    if (StorageService.currentSession == null ||
        StorageService.isDemo ||
        !ConsentService.instance.hasConsent) {
      return Future.value(false);
    }
    return StorageService.inSession(
      () => _uploadForDate(date: date, dataManager: dataManager),
    );
  }

  /// Uploads one day while keeping completion state and logs bound to the original account.
  Future<bool> _uploadForDate({
    required DateTime date,
    required BleDataManager dataManager,
  }) async {
    final owner = StorageService.requireSession();
    if (!_networkStatus.isOnline) {
      debugPrint('BleApiSync.uploadForDate: offline, skipping.');
      _logger.setLastLog('Cloud Upload Skipped (offline)');
      return false;
    }
    _isSyncing = true;
    notifyListeners();
    try {
      await _performUpload(date, dataManager);
      owner.check();
      _networkStatus.setOnline(true);
      _logger.setLastLog('Cloud Upload Success');
      return true;
    } catch (e) {
      if (!owner.isCurrent) {
        return false;
      }
      debugPrint(e.toString());
      _logger.setLastLog('Cloud Err: $e');
      await _networkStatus.checkNow();
      return false;
    } finally {
      if (owner.isCurrent) {
        _isSyncing = false;
        notifyListeners();
      }
    }
  }

  /// Downloads missing slots before uploading a stable, merged snapshot for the date.
  /// Returns false without starting transfers when the account or backend consent is missing.
  Future<bool> syncWithCloud({
    required DateTime date,
    required BleDataManager dataManager,
  }) {
    if (StorageService.currentSession == null ||
        StorageService.isDemo ||
        !ConsentService.instance.hasConsent) {
      return Future.value(false);
    }
    return StorageService.inSession(
      () => _syncWithCloud(date: date, dataManager: dataManager),
    );
  }

  /// Downloads and uploads within one account session, stopping after an ownership change.
  Future<bool> _syncWithCloud({
    required DateTime date,
    required BleDataManager dataManager,
  }) async {
    final owner = StorageService.requireSession();
    if (!_networkStatus.isOnline) {
      debugPrint('BleApiSync.syncWithCloud: offline, skipping.');
      _logger.setLastLog('Cloud Sync Skipped (offline)');
      return false;
    }
    _isSyncing = true;
    notifyListeners();
    try {
      _logger.setLastLog('Cloud Syncing...');
      await _performDownload(date, dataManager);
      owner.check();
      await _performUpload(date, dataManager);
      owner.check();
      _networkStatus.setOnline(true);
      _logger.setLastLog('Cloud Sync Success');
      return true;
    } catch (e) {
      if (!owner.isCurrent) {
        return false;
      }
      debugPrint('Sync Failed: $e');
      _logger.setLastLog('Cloud Sync Err: $e');
      await _networkStatus.checkNow();
      return false;
    } finally {
      if (owner.isCurrent) {
        _isSyncing = false;
        notifyListeners();
      }
    }
  }

  /// Internal task pulling metrics from the [ApiService] and structuring them into Points for the UI.
  Future<void> _performDownload(
    DateTime date,
    BleDataManager dataManager,
  ) async {
    final hrList = await _apiService.getHeartRate(date);
    StorageService.requireSession();
    final Map<int, Point> hrMap = {};
    for (var item in hrList) {
      final dt = DateTime.parse(item['recorded_at']).toLocal();
      if (_isSameDay(dt, date)) {
        final int minutes = dt.hour * 60 + dt.minute;
        hrMap[minutes] = Point(minutes, item['bpm'] as int);
      }
    }

    final stressList = await _apiService.getStress(date);
    StorageService.requireSession();
    final Map<int, Point> stressMap = {};
    for (var item in stressList) {
      final dt = DateTime.parse(item['recorded_at']).toLocal();
      if (_isSameDay(dt, date)) {
        final int minutes = dt.hour * 60 + dt.minute;
        stressMap[minutes] = Point(minutes, item['stress_level'] as int);
      }
    }

    final hrvList = await _apiService.getHrv(date);
    StorageService.requireSession();
    final Map<int, Point> hrvMap = {};
    for (var item in hrvList) {
      final dt = DateTime.parse(item['recorded_at']).toLocal();
      if (_isSameDay(dt, date)) {
        final int minutes = dt.hour * 60 + dt.minute;
        hrvMap[minutes] = Point(minutes, item['hrv_val'] as int);
      }
    }

    final stepsList = await _apiService.getSteps(date);
    StorageService.requireSession();
    final Map<int, Point> stepsMap = {};
    for (var item in stepsList) {
      final dt = DateTime.parse(item['recorded_at']).toLocal();
      if (_isSameDay(dt, date)) {
        final int minutes = dt.hour * 60 + dt.minute;
        final int quarter = minutes ~/ 15;
        // API logs are deltas per 15 mins. Overwrite duplicates instead of summing to prevent inflation.
        stepsMap[quarter] = Point(quarter, item['steps'] as int);
      }
    }

    final sleepList = await _apiService.getSleep(date);
    StorageService.requireSession();
    final Map<String, SleepData> sleepMap = {};
    for (var item in sleepList) {
      final dt = DateTime.parse(item['recorded_at']).toLocal();
      final key = "${dt.millisecondsSinceEpoch}_${item['sleep_stage']}";
      sleepMap[key] = SleepData(
        timestamp: dt,
        stage: item['sleep_stage'] as int,
        durationMinutes: item['duration_minutes'] as int,
      );
    }
    dataManager.mergeCloudData(
      DailyVitals(
        date: date,
        steps: 0,
        distance: 0,
        avgHr: 0,
        avgStress: 0,
        avgHrv: 0,
        totalSleepMinutes: 0,
        hrTrace: hrMap.values.toList(),
        stressTrace: stressMap.values.toList(),
        hrvTrace: hrvMap.values.toList(),
        stepsTrace: stepsMap.values.toList(),
        sleepTrace: sleepMap.values.toList(),
      ),
    );
    await dataManager.flush();
  }

  /// Uploads one stable daily snapshot, using minute-keyed sleep records.
  ///
  /// Stable sleep timestamps let backend upserts correct stage boundaries without
  /// leaving obsolete overlapping segments from a previous sync.
  Future<void> _performUpload(DateTime date, BleDataManager dataManager) async {
    final snapshot = dataManager.vitalsForDate(date);
    final session = await StorageService.getUserSession();
    StorageService.requireSession();
    final String userId = session['user_id'].toString();

    final DateTime normalizedDate = DateTime(date.year, date.month, date.day);

    final hrData = snapshot.hrTrace
        .map(
          (p) => {
            "recorded_at": _pointToTime(
              normalizedDate,
              p.x,
            ).toUtc().toIso8601String(),
            "bpm": p.y.toInt(),
            "user_id": userId,
          },
        )
        .toList();
    await _apiService.saveHeartRate(hrData);
    StorageService.requireSession();

    final stressData = snapshot.stressTrace
        .map(
          (p) => {
            "recorded_at": _pointToTime(
              normalizedDate,
              p.x,
            ).toUtc().toIso8601String(),
            "stress_level": p.y.toInt(),
            "user_id": userId,
          },
        )
        .toList();
    await _apiService.saveStress(stressData);
    StorageService.requireSession();

    final hrvData = snapshot.hrvTrace
        .map(
          (p) => {
            "recorded_at": _pointToTime(
              normalizedDate,
              p.x,
            ).toUtc().toIso8601String(),
            "hrv_val": p.y.toInt(),
            "user_id": userId,
          },
        )
        .toList();
    await _apiService.saveHrv(hrvData);
    StorageService.requireSession();

    final stepsData = snapshot.stepsTrace.map((p) {
      final int totalMinutes = p.x.toInt() * 15;
      final time = _pointToTime(normalizedDate, totalMinutes);
      return {
        "recorded_at": time.toUtc().toIso8601String(),
        "steps": p.y.toInt(),
        "user_id": userId,
      };
    }).toList();
    await _apiService.saveSteps(stepsData);
    StorageService.requireSession();

    final sleepData = [
      for (final stage in snapshot.sleepTrace)
        for (var minute = 0; minute < stage.durationMinutes; minute++)
          {
            "recorded_at": stage.timestamp
                .add(Duration(minutes: minute))
                .toUtc()
                .toIso8601String(),
            "sleep_stage": stage.stage,
            "duration_minutes": 1,
            "user_id": userId,
          },
    ];
    await _apiService.saveSleep(sleepData);
    StorageService.requireSession();
  }

  /// Converts a conceptual graph X-coordinate (representing minutes) back into a concrete timestamp.
  DateTime _pointToTime(DateTime baseDate, num x) {
    return DateTime(
      baseDate.year,
      baseDate.month,
      baseDate.day,
      x ~/ 60,
      x.toInt() % 60,
    );
  }

  bool _isSameDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;
}
