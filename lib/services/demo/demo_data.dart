import 'dart:convert';
import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

import '../user/storage_service.dart';

/// Builds the sample data shown in demo mode and starts the local demo session.
///
/// All values are generated on the device with a fixed seed, so every demo
/// starts with the same week of data. Dates are relative to today because the
/// vitals cache only keeps the last seven days. Nothing is read from or sent to
/// the backend, and no ring is involved.
class DemoData {
  /// Not instantiable; all members are static.
  DemoData._();

  /// Number of past days with full sample data, in addition to today.
  static const int pastDays = 7;

  /// Daily step totals from the oldest day to yesterday; today is scaled to the current time.
  static const List<int> _dailySteps = [
    6420,
    11250,
    18420,
    4180,
    12940,
    9620,
    7830,
    9400,
  ];

  /// Minutes asleep for the night ending on each day, oldest first.
  static const List<int> _sleepMinutes = [
    430,
    380,
    485,
    460,
    350,
    445,
    490,
    450,
  ];

  /// Daily step goal of the demo account.
  static const int _goalSteps = 8000;

  /// Daily sleep goal of the demo account, in hours.
  static const double _goalSleep = 7.5;

  /// Daily activity goal of the demo account, in minutes.
  static const int _goalActivity = 30;

  /// Replaces any previous demo data and opens the demo account.
  static Future<void> startDemo() async {
    await _seed(DateTime.now());
    StorageService.startDemoSession();
  }

  /// Writes a fresh set of sample data into the demo account's preferences namespace.
  static Future<void> _seed(DateTime now) async {
    final prefs = await SharedPreferences.getInstance();
    final prefix = 'account:${StorageService.demoUserId}:';
    for (final key in prefs.getKeys().where((k) => k.startsWith(prefix))) {
      await prefs.remove(key);
    }

    final random = Random(42);
    final today = DateTime(now.year, now.month, now.day);
    final activities = _buildActivities(today, now, random);

    final days = <Map<String, dynamic>>[];
    final summaries = <Map<String, dynamic>>[];
    for (var i = 0; i <= pastDays; i++) {
      final date = DateTime(today.year, today.month, today.day - pastDays + i);
      final isToday = i == pastDays;
      final dayActivities = activities
          .where((a) => _isSameDay(a.start, date))
          .toList();
      final day = _buildDay(
        date: date,
        index: i,
        until: isToday ? now : null,
        activities: dayActivities,
        random: random,
      );
      days.add(day);

      if (!isToday) {
        summaries.add({
          'date': date.toIso8601String(),
          'steps': day['steps'],
          'sleepHours': (day['totalSleepMinutes'] as int) / 60.0,
          'activityMinutes': dayActivities.fold<int>(
            0,
            (sum, a) => sum + a.duration.inMinutes,
          ),
          'goalSteps': _goalSteps,
          'goalSleep': _goalSleep,
          'goalActivity': _goalActivity,
        });
      }
    }

    await prefs.setString('${prefix}vitals_7day_cache', jsonEncode(days));
    await prefs.setString(
      '${prefix}saved_activities',
      jsonEncode(activities.map((a) => a.toJson()).toList()),
    );
    await prefs.setString('${prefix}daily_summaries', jsonEncode(summaries));
    await prefs.setString(
      '${prefix}weekly_goals',
      jsonEncode([
        {
          'id': 'demo-steps',
          'activityType': 'Steps',
          'targetValue': 50000.0,
          'unit': 'steps',
        },
        {
          'id': 'demo-walk',
          'activityType': 'Walk',
          'targetValue': 90.0,
          'unit': 'min',
        },
        {
          'id': 'demo-running',
          'activityType': 'Running',
          'targetValue': 2.0,
          'unit': 'h',
        },
      ]),
    );

    // GoalService and BleService read the daily goals from different keys.
    await prefs.setInt('${prefix}goal_steps', _goalSteps);
    await prefs.setDouble('${prefix}goal_sleep', _goalSleep);
    await prefs.setInt('${prefix}goal_activity', _goalActivity);
    await prefs.setInt('${prefix}targetSteps', _goalSteps);
    await prefs.setDouble('${prefix}targetSleep', _goalSleep);
    await prefs.setInt('${prefix}targetActivity', _goalActivity);

    await prefs.setString(
      '${prefix}cached_user_info',
      jsonEncode({
        'id': int.parse(StorageService.demoUserId),
        'name': 'Demo Student',
        'email': 'demo@ringularity.app',
      }),
    );
  }

  /// Builds one day of vitals in the format of the local vitals cache.
  ///
  /// [until] limits today's traces to the current time. Heart rate and steps
  /// rise during the given [activities] so charts and workouts match.
  static Map<String, dynamic> _buildDay({
    required DateTime date,
    required int index,
    required DateTime? until,
    required List<_DemoActivity> activities,
    required Random random,
  }) {
    final lastMinute = until == null
        ? 24 * 60
        : until.hour * 60 + until.minute + 1;

    final sleep = _buildNight(date, _sleepMinutes[index], random);
    final wakeMinute = _minuteOfDay(sleep.wake, date);
    final bedMinute = 23 * 60 + 5 + random.nextInt(40);

    bool asleep(int minute) => minute < wakeMinute || minute >= bedMinute;
    _DemoActivity? activityAt(int minute) {
      for (final a in activities) {
        final start = a.start.hour * 60 + a.start.minute;
        if (minute >= start && minute < start + a.duration.inMinutes) {
          return a;
        }
      }
      return null;
    }

    final hrTrace = <Map<String, int>>[];
    for (var minute = 0; minute < lastMinute; minute += 5) {
      final activity = activityAt(minute);
      final double base;
      if (activity != null) {
        base = activity.avgHeartRate.toDouble();
      } else if (asleep(minute)) {
        base = 54 + 3 * sin(minute / 90);
      } else {
        base = 70 + 6 * sin((minute - 360) / 230);
      }
      hrTrace.add({'x': minute, 'y': (base + random.nextInt(9) - 4).round()});
    }

    final stressTrace = <Map<String, int>>[];
    final hrvTrace = <Map<String, int>>[];
    final workday = date.weekday <= DateTime.friday;
    for (var minute = 0; minute < lastMinute; minute += 30) {
      if (asleep(minute)) {
        hrvTrace.add({'x': minute, 'y': 52 + random.nextInt(18)});
        continue;
      }
      final peak = workday ? 22 : 10;
      final level = 18 + peak * sin(pi * (minute - wakeMinute) / 900).abs();
      stressTrace.add({
        'x': minute,
        'y': (level + random.nextInt(14)).round().clamp(5, 95),
      });
      hrvTrace.add({'x': minute, 'y': 32 + random.nextInt(14)});
    }

    // Distributes the day's steps over quarter hours with commute, lunch and evening peaks.
    final weights = List<double>.filled(96, 0);
    for (var q = 0; q < 96; q++) {
      final minute = q * 15;
      if (asleep(minute)) continue;
      double w = 0.4 + random.nextDouble() * 0.6;
      if (minute >= 7 * 60 + 15 && minute < 8 * 60 + 30) w += 2.5;
      if (minute >= 12 * 60 && minute < 13 * 60) w += 2;
      if (minute >= 17 * 60 && minute < 19 * 60) w += 1.5;
      final activity = activityAt(minute);
      if (activity != null && activity.steps > 0) w += 8;
      weights[q] = w;
    }
    final totalWeight = weights.fold<double>(0, (sum, w) => sum + w);
    final stepsTrace = <Map<String, int>>[];
    var steps = 0;
    for (var q = 0; q < 96; q++) {
      if (weights[q] == 0 || q * 15 >= lastMinute) continue;
      final value = (_dailySteps[index] * weights[q] / totalWeight).round();
      if (value <= 0) continue;
      stepsTrace.add({'x': q, 'y': value});
      steps += value;
    }

    final nightStages = sleep.stages
        .where((s) => until == null || s.start.isBefore(until))
        .toList();
    final sleepMinutes = nightStages
        .where((s) => s.stage != _awake)
        .fold<int>(0, (sum, s) => sum + s.minutes);

    int average(List<Map<String, int>> trace) => trace.isEmpty
        ? 0
        : (trace.fold<int>(0, (sum, p) => sum + p['y']!) / trace.length)
              .round();

    return {
      'date': date.toIso8601String(),
      'steps': steps,
      'distance': (steps * 0.762).round(),
      'avgHr': average(hrTrace),
      'avgStress': average(stressTrace),
      'avgHrv': average(hrvTrace),
      'totalSleepMinutes': sleepMinutes,
      'hrTrace': hrTrace,
      'stressTrace': stressTrace,
      'hrvTrace': hrvTrace,
      'stepsTrace': stepsTrace,
      'sleepTrace': nightStages
          .map(
            (s) => {
              'timestamp': s.start.toIso8601String(),
              'stage': s.stage,
              'durationMinutes': s.minutes,
            },
          )
          .toList(),
      'ringSlots': <String, List<int>>{},
    };
  }

  /// Ring code for light sleep.
  static const int _light = 2;

  /// Ring code for deep sleep.
  static const int _deep = 3;

  /// Ring code for REM sleep.
  static const int _rem = 4;

  /// Ring code for awake phases, which do not count as sleep.
  static const int _awake = 5;

  /// Builds the night ending on [date] from roughly 90-minute sleep cycles.
  ///
  /// Early cycles contain more deep sleep, later cycles more REM sleep, with
  /// short awake phases in between.
  static _DemoNight _buildNight(
    DateTime date,
    int targetMinutes,
    Random random,
  ) {
    var cursor = DateTime(
      date.year,
      date.month,
      date.day - 1,
      22,
      50 + random.nextInt(40),
    );
    final stages = <_DemoSleepStage>[];
    var asleep = 0;

    void add(int stage, int minutes) {
      if (stage != _awake) {
        minutes = min(minutes, targetMinutes - asleep);
        if (minutes <= 0) return;
        asleep += minutes;
      }
      stages.add(_DemoSleepStage(cursor, stage, minutes));
      cursor = cursor.add(Duration(minutes: minutes));
    }

    var cycle = 0;
    while (asleep < targetMinutes) {
      add(_light, 15 + random.nextInt(20));
      add(_deep, max(5, 45 - cycle * 10 + random.nextInt(10)));
      add(_light, 10 + random.nextInt(15));
      add(_rem, 10 + cycle * 6 + random.nextInt(10));
      if (asleep < targetMinutes && random.nextInt(3) == 0) {
        add(_awake, 2 + random.nextInt(6));
      }
      cycle++;
    }
    add(_awake, 4 + random.nextInt(6));

    return _DemoNight(stages, cursor);
  }

  /// Builds the sample workouts, including GPS routes in Graz for outdoor activities.
  static List<_DemoActivity> _buildActivities(
    DateTime today,
    DateTime now,
    Random random,
  ) {
    DateTime at(int daysAgo, int hour, int minute) =>
        DateTime(today.year, today.month, today.day - daysAgo, hour, minute);

    final activities = [
      _DemoActivity(
        type: 'run',
        start: at(1, 18, 5),
        duration: const Duration(minutes: 32),
        avgHeartRate: 152,
        cadence: 165,
        route: _murRoute,
        random: random,
      ),
      _DemoActivity(
        type: 'yoga',
        start: at(2, 19, 30),
        duration: const Duration(minutes: 45),
        avgHeartRate: 88,
        cadence: 0,
        random: random,
      ),
      _DemoActivity(
        type: 'cycling',
        start: at(3, 7, 20),
        duration: const Duration(minutes: 19),
        avgHeartRate: 128,
        cadence: 0,
        route: _cyclingRoute,
        random: random,
      ),
      _DemoActivity(
        type: 'walk',
        start: at(4, 12, 10),
        duration: const Duration(minutes: 22),
        avgHeartRate: 97,
        cadence: 105,
        route: _parkRoute,
        random: random,
      ),
      _DemoActivity(
        type: 'run',
        start: at(6, 17, 40),
        duration: const Duration(minutes: 27),
        avgHeartRate: 148,
        cadence: 162,
        route: _murRoute,
        random: random,
      ),
      _DemoActivity(
        type: 'hiking',
        start: at(5, 9, 30),
        duration: const Duration(minutes: 135),
        avgHeartRate: 118,
        cadence: 95,
        route: _hikingRoute,
        random: random,
      ),
    ];
    return activities.where((a) => a.start.isBefore(now)).toList();
  }

  /// Loop along the river Mur between Augarten and Kalvarienbrücke.
  static const List<List<double>> _murRoute = [
    [47.0617, 15.4402],
    [47.0652, 15.4361],
    [47.0688, 15.4339],
    [47.0723, 15.4334],
    [47.0760, 15.4331],
    [47.0801, 15.4319],
    [47.0838, 15.4303],
    [47.0841, 15.4285],
    [47.0803, 15.4302],
    [47.0762, 15.4317],
    [47.0724, 15.4320],
    [47.0689, 15.4325],
    [47.0651, 15.4347],
    [47.0619, 15.4389],
  ];

  /// Commute from the FH JOANNEUM campus to the city centre and back.
  static const List<List<double>> _cyclingRoute = [
    [47.0697, 15.4078],
    [47.0702, 15.4140],
    [47.0709, 15.4205],
    [47.0715, 15.4262],
    [47.0721, 15.4310],
    [47.0731, 15.4366],
    [47.0712, 15.4385],
    [47.0690, 15.4350],
    [47.0683, 15.4290],
    [47.0681, 15.4220],
    [47.0686, 15.4150],
    [47.0694, 15.4085],
  ];

  /// Lunch walk through the Stadtpark.
  static const List<List<double>> _parkRoute = [
    [47.0707, 15.4456],
    [47.0731, 15.4470],
    [47.0756, 15.4478],
    [47.0772, 15.4462],
    [47.0760, 15.4440],
    [47.0738, 15.4432],
    [47.0716, 15.4437],
    [47.0707, 15.4456],
  ];

  /// Hike on the Plabutsch ridge west of Graz.
  static const List<List<double>> _hikingRoute = [
    [47.0786, 15.3961],
    [47.0821, 15.3912],
    [47.0858, 15.3868],
    [47.0902, 15.3831],
    [47.0947, 15.3804],
    [47.0981, 15.3797],
    [47.0950, 15.3842],
    [47.0911, 15.3880],
    [47.0866, 15.3911],
    [47.0822, 15.3940],
    [47.0786, 15.3961],
  ];

  /// Minute of the day of [time] on [date], or 0 if [time] falls on another day.
  static int _minuteOfDay(DateTime time, DateTime date) =>
      _isSameDay(time, date) ? time.hour * 60 + time.minute : 0;

  /// Whether both timestamps fall on the same calendar day.
  static bool _isSameDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;
}

/// One contiguous sleep stage of a demo night.
class _DemoSleepStage {
  /// When the stage begins.
  final DateTime start;

  /// Sleep stage code as sent by the ring (2 light, 3 deep, 4 REM, 5 awake).
  final int stage;

  /// Length of the stage in minutes.
  final int minutes;

  /// Creates one sleep stage.
  const _DemoSleepStage(this.start, this.stage, this.minutes);
}

/// The sleep stages of one demo night and the time of waking up.
class _DemoNight {
  /// The night's stages in chronological order.
  final List<_DemoSleepStage> stages;

  /// When the last stage ends.
  final DateTime wake;

  /// Creates a night from its stages and wake-up time.
  const _DemoNight(this.stages, this.wake);
}

/// A sample workout serialized in the format of the local activity cache.
class _DemoActivity {
  /// Name of the matching `ActivityType`, e.g. `run`.
  final String type;

  /// Local start time of the workout.
  final DateTime start;

  /// Length of the workout.
  final Duration duration;

  /// Average heart rate in bpm.
  final int avgHeartRate;

  /// Steps counted during the workout.
  final int steps;

  /// Distance of the GPS route in kilometres, or 0 without a route.
  final double distanceKm;

  /// Heart rate samples in bpm, one every 15 seconds.
  final List<int> hrTrace;

  /// GPS points in the format of `Position.toJson`, or null for indoor workouts.
  final List<Map<String, dynamic>>? route;

  /// Creates a workout from already derived values.
  _DemoActivity._({
    required this.type,
    required this.start,
    required this.duration,
    required this.avgHeartRate,
    required this.steps,
    required this.distanceKm,
    required this.hrTrace,
    required this.route,
  });

  /// Derives heart rate, steps, distance and timed GPS points from the activity's basics.
  ///
  /// [cadence] is in steps per minute (zero for activities without steps). The
  /// route waypoints are interpolated, and their timestamps are spread evenly
  /// over the duration.
  factory _DemoActivity({
    required String type,
    required DateTime start,
    required Duration duration,
    required int avgHeartRate,
    required int cadence,
    required Random random,
    List<List<double>>? route,
  }) {
    final samples = duration.inSeconds ~/ 15;
    final hrTrace = List<int>.generate(samples, (i) {
      final warmUp = min(1.0, i / 12);
      final value = avgHeartRate - 25 * (1 - warmUp) + random.nextInt(9) - 4;
      return value.round();
    });

    List<Map<String, dynamic>>? points;
    var distanceKm = 0.0;
    if (route != null) {
      final path = <List<double>>[];
      for (var i = 0; i < route.length - 1; i++) {
        for (var step = 0; step < 6; step++) {
          final t = step / 6;
          path.add([
            route[i][0] + (route[i + 1][0] - route[i][0]) * t,
            route[i][1] + (route[i + 1][1] - route[i][1]) * t,
          ]);
        }
      }
      path.add(route.last);
      for (var i = 1; i < path.length; i++) {
        distanceKm += _distanceKm(path[i - 1], path[i]);
      }
      final startMs = start.toUtc().millisecondsSinceEpoch;
      final stepMs = duration.inMilliseconds ~/ (path.length - 1);
      final speed = distanceKm * 1000 / duration.inSeconds;
      points = [
        for (var i = 0; i < path.length; i++)
          {
            'latitude': path[i][0] + (random.nextDouble() - 0.5) * 0.00008,
            'longitude': path[i][1] + (random.nextDouble() - 0.5) * 0.00008,
            'timestamp': startMs + i * stepMs,
            'altitude': 360.0 + random.nextDouble() * 15,
            'accuracy': 4.0 + random.nextDouble() * 3,
            'heading': 0.0,
            'speed': speed,
            'speed_accuracy': 0.5,
            'altitude_accuracy': 3.0,
            'heading_accuracy': 0.0,
          },
      ];
    }

    return _DemoActivity._(
      type: type,
      start: start,
      duration: duration,
      avgHeartRate: avgHeartRate,
      steps: cadence * duration.inMinutes,
      distanceKm: double.parse(distanceKm.toStringAsFixed(2)),
      hrTrace: hrTrace,
      route: points,
    );
  }

  /// Great-circle distance between two latitude/longitude pairs.
  static double _distanceKm(List<double> a, List<double> b) {
    const earthRadiusKm = 6371.0;
    final dLat = (b[0] - a[0]) * pi / 180;
    final dLon = (b[1] - a[1]) * pi / 180;
    final h =
        pow(sin(dLat / 2), 2) +
        cos(a[0] * pi / 180) * cos(b[0] * pi / 180) * pow(sin(dLon / 2), 2);
    return 2 * earthRadiusKm * asin(sqrt(h));
  }

  /// Serializes the workout like [ActivityModel.toJson] for the activity cache.
  Map<String, dynamic> toJson() => {
    'type': type,
    'customTitle': null,
    'date': start.toUtc().toIso8601String(),
    'durationSeconds': duration.inSeconds,
    'distanceKm': distanceKm,
    'avgHeartRate': avgHeartRate,
    'steps': steps,
    'hrTrace': hrTrace,
    'route': route,
  };
}
