import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

/// Recordatorios locales de este móvil (no van a ningún servidor ni se mezclan
/// con los del otro usuario). Se programan como alarmas exactas de Android,
/// así que suenan con la app abierta o cerrada y se reprograman al reiniciar.
const _prefsKey = 'reminders_v2';
const _tagsKey = 'reminder_tags_v1';
const _seqKey = 'reminder_seq_v1';
const _dndDeclinedKey = 'reminder_dnd_declined';

const MethodChannel _native = MethodChannel('audiochat/reminders_native');

/// Avisos por defecto: minutos antes de la hora. 0 = a la hora exacta.
const List<int> kDefaultOffsets = [60, 30, 10, 0];

/// Todos los avisos que se pueden elegir.
const List<int> kAllOffsets = [1440, 180, 120, 60, 30, 15, 10, 5, 1, 0];

const List<String> kRepeats = ['none', 'daily', 'weekly', 'monthly', 'yearly', 'weekdays', 'days'];
const List<String> _dayNames = ['lun', 'mar', 'mié', 'jue', 'vie', 'sáb', 'dom'];

String repeatLabel(String r) {
  switch (r) {
    case 'daily':
      return 'Cada día';
    case 'weekly':
      return 'Cada semana';
    case 'monthly':
      return 'Cada mes';
    case 'yearly':
      return 'Cada año';
    case 'weekdays':
      return 'Entre semana (lun a vie)';
    case 'days':
      return 'Días concretos';
    default:
      return 'No se repite';
  }
}

String offsetLabel(int m) {
  if (m == 0) return 'A la hora';
  if (m == 1440) return '1 día antes';
  if (m % 60 == 0) return m == 60 ? '1 hora antes' : '${m ~/ 60} horas antes';
  return '$m min antes';
}

String _offShort(int o) => o == 0 ? 'a la hora' : (o >= 60 && o % 60 == 0 ? '${o ~/ 60 == 24 ? '1 d' : '${o ~/ 60} h'}' : '$o min');

// ───────────────────────── Niveles de aviso y canales ─────────────────────────

int _tierIndex(int offset) {
  if (offset >= 60) return 0;
  if (offset >= 30) return 1;
  if (offset > 0) return 2;
  return 3;
}

const List<String> _prioLetter = ['n', 'i', 'u'];
const List<String> _prioName = ['Normal', 'Importante', 'Urgente'];
const List<String> _tierName = ['1 h antes', '30 min antes', '10 min antes', 'a la hora'];

// Vibración por nivel (más larga cuanto más cerca) y más fuerte según prioridad.
const List<List<int>> _patterns = [
  [0, 150],
  [0, 250, 150, 250],
  [0, 600, 200, 600],
  [0, 900, 250, 900, 250, 1400],
];

List<int> _pattern(int prio, int tier) {
  final base = _patterns[tier];
  if (prio == 0) return base;
  if (prio == 1) return [...base, 200, base.length > 1 ? base[1] : 300];
  return [...base, 200, 700, 200, 700];
}

String _soundName(int prio, int tier) => 'rem_${_prioLetter[prio]}_$tier';

String _channelId(int prio, int tier, bool dnd) => 'audiochat_rem_${_prioLetter[prio]}${tier}_v2${dnd ? '_d' : ''}';

String _channelTitle(int prio, int tier) => 'Recordatorio ${_prioName[prio].toLowerCase()}: ${_tierName[tier]}';

Importance _importance(int prio, int tier) => (prio >= 1 || tier >= 2) ? Importance.max : Importance.high;

// ───────────────────────── Modelo ─────────────────────────

class Reminder {
  Reminder({
    required this.id,
    required this.text,
    required this.whenMs,
    required this.offsets,
    this.repeat = 'none',
    List<int>? days,
    this.priority = 0,
    this.insist = false,
    this.tagId,
  }) : days = days ?? [];

  final int id;
  String text;
  int whenMs;
  List<int> offsets;
  String repeat;
  List<int> days; // 1 = lunes ... 7 = domingo (solo con repeat 'days')
  int priority; // 0 normal, 1 importante, 2 urgente
  bool insist; // el aviso a la hora insiste hasta apagarlo
  String? tagId;

  DateTime get when => DateTime.fromMillisecondsSinceEpoch(whenMs);

  Map<String, dynamic> toJson() => {
        'id': id,
        'text': text,
        'when': whenMs,
        'offsets': offsets,
        'repeat': repeat,
        'days': days,
        'priority': priority,
        'insist': insist,
        'tag': tagId,
      };

  static Reminder fromJson(Map<String, dynamic> j) => Reminder(
        id: (j['id'] as num).toInt(),
        text: '${j['text'] ?? ''}',
        whenMs: (j['when'] as num).toInt(),
        offsets: ((j['offsets'] as List?) ?? kDefaultOffsets).map((e) => (e as num).toInt()).toList(),
        repeat: '${j['repeat'] ?? 'none'}',
        days: ((j['days'] as List?) ?? const []).map((e) => (e as num).toInt()).toList(),
        priority: ((j['priority'] as num?) ?? 0).toInt().clamp(0, 2),
        insist: j['insist'] == true,
        tagId: j['tag'] as String?,
      );
}

class ReminderTag {
  ReminderTag(this.id, this.name);
  final String id;
  String name;
}

/// Próxima fecha en que ocurre el recordatorio, estrictamente posterior a
/// [after]. null si ya no vuelve a ocurrir.
DateTime? nextInstance(Reminder r, DateTime after, {List<int>? onlyDays}) {
  final w = r.when;
  DateTime at(DateTime d) => DateTime(d.year, d.month, d.day, w.hour, w.minute);
  switch (r.repeat) {
    case 'none':
      return w.isAfter(after) ? w : null;
    case 'daily':
      var d = at(after.isAfter(w) ? after : w);
      while (!d.isAfter(after) || d.isBefore(w)) {
        d = at(DateTime(d.year, d.month, d.day + 1));
      }
      return d;
    case 'weekly':
      var d = w;
      var guard = 0;
      while (!d.isAfter(after) && guard++ < 6000) {
        d = DateTime(d.year, d.month, d.day + 7, w.hour, w.minute);
      }
      return d;
    case 'monthly':
      var y = w.year, m = w.month;
      for (var i = 0; i < 2000; i++) {
        final d = DateTime(y, m, w.day, w.hour, w.minute);
        if (d.day == w.day && d.isAfter(after) && !d.isBefore(w)) return d;
        m++;
        if (m > 12) {
          m = 1;
          y++;
        }
      }
      return null;
    case 'yearly':
      for (var y = w.year; y < w.year + 200; y++) {
        final d = DateTime(y, w.month, w.day, w.hour, w.minute);
        if (d.month == w.month && d.day == w.day && d.isAfter(after) && !d.isBefore(w)) return d;
      }
      return null;
    case 'weekdays':
    case 'days':
      final set = onlyDays ?? (r.repeat == 'weekdays' ? [1, 2, 3, 4, 5] : r.days);
      if (set.isEmpty) return null;
      var d = at(after.isAfter(w) ? after : w);
      for (var i = 0; i < 20; i++) {
        if (set.contains(d.weekday) && d.isAfter(after) && !d.isBefore(w)) return d;
        d = at(DateTime(d.year, d.month, d.day + 1));
      }
      return null;
  }
  return null;
}

String repeatSummary(Reminder r) {
  if (r.repeat == 'days') {
    final ds = [...r.days]..sort();
    return ds.map((d) => _dayNames[d - 1]).join(' ');
  }
  return r.repeat == 'none' ? '' : repeatLabel(r.repeat);
}

// ───────────────────────── Servicio ─────────────────────────

/// Respuesta a los botones del aviso cuando la app está cerrada.
@pragma('vm:entry-point')
void reminderBackgroundResponse(NotificationResponse response) {
  unawaited(Reminders.handleResponse(response, background: true));
}

class Reminders {
  Reminders._();
  static final FlutterLocalNotificationsPlugin _plugin = FlutterLocalNotificationsPlugin();
  static final ValueNotifier<List<Reminder>> list = ValueNotifier<List<Reminder>>([]);
  static final ValueNotifier<List<ReminderTag>> tags = ValueNotifier<List<ReminderTag>>([]);
  static bool _tzReady = false;
  static bool _localZone = false;
  static bool dndGranted = false;

  static Future<void> _tzInit({bool wantLocal = true}) async {
    if (!_tzReady) {
      tzdata.initializeTimeZones();
      _tzReady = true;
    }
    if (wantLocal && !_localZone) {
      try {
        final name = await _native.invokeMethod<String>('timezone');
        if (name != null && name.isNotEmpty) {
          tz.setLocalLocation(tz.getLocation(name));
          _localZone = true;
        }
      } catch (_) {}
    }
  }

  static tz.Location get _loc => _localZone ? tz.local : tz.UTC;

  static int _slot(Reminder r, int offset, int dayIdx) =>
      r.id * 128 + kAllOffsets.indexOf(offset).clamp(0, 9) * 8 + dayIdx;
  static int _snoozeId(int rid) => 1000000000 + rid * 2;

  static Future<bool> _checkDnd() async {
    try {
      dndGranted = (await _native.invokeMethod<bool>('hasDndAccess')) ?? false;
    } catch (_) {
      dndGranted = false;
    }
    return dndGranted;
  }

  /// Crea los canales (con "saltar No molestar" cuando hay permiso).
  static Future<void> _createChannels() async {
    final android = _plugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    for (var p = 0; p < 3; p++) {
      for (var t = 0; t < 4; t++) {
        await android?.createNotificationChannel(AndroidNotificationChannel(
          _channelId(p, t, false),
          _channelTitle(p, t),
          description: 'Avisos de tus recordatorios',
          importance: _importance(p, t),
          playSound: true,
          sound: RawResourceAndroidNotificationSound(_soundName(p, t)),
          enableVibration: true,
          vibrationPattern: Int64List.fromList(_pattern(p, t)),
          audioAttributesUsage: AudioAttributesUsage.alarm,
        ));
      }
    }
    if (await _checkDnd()) {
      final specs = <Map<String, dynamic>>[];
      for (var p = 1; p < 3; p++) {
        for (var t = 0; t < 4; t++) {
          specs.add({
            'id': _channelId(p, t, true),
            'name': '${_channelTitle(p, t)} (salta No molestar)',
            'sound': _soundName(p, t),
            'pattern': _pattern(p, t),
          });
        }
      }
      try {
        await _native.invokeMethod('createBypassChannels', {'channels': specs});
      } catch (e) {
        debugPrint('Audiochat recordatorios: canales No molestar: $e');
      }
    }
  }

  /// Lee lo guardado, crea los canales y reprograma las alarmas.
  static Future<void> init() async {
    await _tzInit();
    await _createChannels();
    await _load();
    await rescheduleAll();
  }

  static Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsKey);
    final out = <Reminder>[];
    if (raw != null) {
      try {
        for (final e in jsonDecode(raw) as List) {
          out.add(Reminder.fromJson(Map<String, dynamic>.from(e as Map)));
        }
      } catch (_) {}
    }
    final limit = DateTime.now().subtract(const Duration(days: 7)).millisecondsSinceEpoch;
    out.removeWhere((r) => r.repeat == 'none' && r.whenMs < limit);
    list.value = out..sort((a, b) => _sortKey(a).compareTo(_sortKey(b)));
    final tr = prefs.getString(_tagsKey);
    final ts = <ReminderTag>[];
    if (tr != null) {
      try {
        for (final e in jsonDecode(tr) as List) {
          final m = Map<String, dynamic>.from(e as Map);
          ts.add(ReminderTag('${m['id']}', '${m['name']}'));
        }
      } catch (_) {}
    }
    tags.value = ts;
  }

  static int _sortKey(Reminder r) =>
      (nextInstance(r, DateTime.now().subtract(const Duration(days: 7))) ?? r.when).millisecondsSinceEpoch;

  static Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsKey, jsonEncode(list.value.map((r) => r.toJson()).toList()));
    await prefs.setString(_tagsKey, jsonEncode(tags.value.map((t) => {'id': t.id, 'name': t.name}).toList()));
  }

  static Future<bool> ensureExactPermission() async {
    final android = _plugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    try {
      await android?.requestNotificationsPermission();
      final ok = await android?.canScheduleExactNotifications();
      if (ok == false) {
        await android?.requestExactAlarmsPermission();
        return await android?.canScheduleExactNotifications() ?? false;
      }
      return ok ?? true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> _cancel(Reminder r) async {
    for (final o in kAllOffsets) {
      for (var d = 0; d < 8; d++) {
        try {
          await _plugin.cancel(_slot(r, o, d));
        } catch (_) {}
      }
    }
    try {
      await _plugin.cancel(_snoozeId(r.id));
    } catch (_) {}
  }

  static String _hm(DateTime d) =>
      '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

  static String? tagName(String? id) {
    if (id == null) return null;
    for (final t in tags.value) {
      if (t.id == id) return t.name;
    }
    return null;
  }

  static List<AndroidNotificationAction> _actions() => const [
        AndroidNotificationAction('snooze5', 'Posponer 5 min', cancelNotification: true),
        AndroidNotificationAction('snooze10', 'Posponer 10 min', cancelNotification: true),
        AndroidNotificationAction('stop', 'Apagar', cancelNotification: true),
      ];

  static AndroidNotificationDetails _details(Reminder r, int offset, {bool? dnd, DateTime? shownFor}) {
    final tier = _tierIndex(offset);
    final useDnd = (dnd ?? dndGranted) && r.priority >= 1;
    final insistent = offset == 0 && r.insist;
    final body = r.text;
    final when = shownFor ?? r.when;
    return AndroidNotificationDetails(
      _channelId(r.priority, tier, useDnd),
      _channelTitle(r.priority, tier),
      channelDescription: 'Avisos de tus recordatorios',
      importance: _importance(r.priority, tier),
      priority: (offset == 0 || r.priority >= 1) ? Priority.max : Priority.high,
      category: AndroidNotificationCategory.reminder,
      playSound: true,
      sound: RawResourceAndroidNotificationSound(_soundName(r.priority, tier)),
      enableVibration: true,
      vibrationPattern: Int64List.fromList(_pattern(r.priority, tier)),
      audioAttributesUsage: AudioAttributesUsage.alarm,
      autoCancel: !insistent,
      ongoing: insistent,
      additionalFlags: insistent ? Int32List.fromList([4]) : null, // FLAG_INSISTENT
      timeoutAfter: (offset == 0 && !insistent) ? 10 * 60 * 1000 : null,
      actions: _actions(),
      styleInformation: BigTextStyleInformation(
        offset == 0 ? '$body\n\n(${_hm(when)})' : '$body\n(a las ${_hm(when)})',
        contentTitle: _title(r, offset),
      ),
    );
  }

  static String _title(Reminder r, int offset) {
    final tag = tagName(r.tagId);
    final prefix = r.priority == 2 ? '🚨' : (r.priority == 1 ? '❗' : '⏰');
    final what = offset == 0 ? 'Ahora' : offsetLabel(offset).replaceFirst(' antes', '');
    return '$prefix $what${tag == null ? '' : ' · $tag'}';
  }

  static DateTimeComponents? _match(String repeat) {
    switch (repeat) {
      case 'daily':
        return DateTimeComponents.time;
      case 'weekly':
      case 'weekdays':
      case 'days':
        return DateTimeComponents.dayOfWeekAndTime;
      case 'monthly':
        return DateTimeComponents.dayOfMonthAndTime;
      case 'yearly':
        return DateTimeComponents.dateAndTime;
    }
    return null;
  }

  static Future<void> _one(Reminder r, int id, int offset, DateTime at, DateTime instance, String repeat, bool exact) async {
    final details = _details(r, offset, shownFor: instance);
    try {
      await _plugin.zonedSchedule(
        id,
        _title(r, offset),
        r.text,
        tz.TZDateTime.from(at, _loc),
        NotificationDetails(android: details),
        androidScheduleMode: exact ? AndroidScheduleMode.exactAllowWhileIdle : AndroidScheduleMode.inexactAllowWhileIdle,
        uiLocalNotificationDateInterpretation: UILocalNotificationDateInterpretation.absoluteTime,
        matchDateTimeComponents: _match(repeat),
        payload: 'rem:${r.id}:$offset',
      );
    } catch (e) {
      debugPrint('Audiochat recordatorio: no se pudo programar: $e');
    }
  }

  static Future<void> _schedule(Reminder r) async {
    await _tzInit();
    await _checkDnd();
    final android = _plugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    var exact = true;
    try {
      exact = await android?.canScheduleExactNotifications() ?? true;
    } catch (_) {}
    final now = DateTime.now();
    for (final o in r.offsets.toSet()) {
      if (!kAllOffsets.contains(o)) continue;
      final from = now.add(Duration(minutes: o, seconds: 2));
      if (r.repeat == 'none') {
        final inst = nextInstance(r, from);
        if (inst == null) continue;
        await _one(r, _slot(r, o, 0), o, inst.subtract(Duration(minutes: o)), inst, 'none', exact);
      } else if (r.repeat == 'weekdays' || r.repeat == 'days') {
        final set = r.repeat == 'weekdays' ? [1, 2, 3, 4, 5] : r.days;
        for (final d in set) {
          final inst = nextInstance(r, from, onlyDays: [d]);
          if (inst == null) continue;
          await _one(r, _slot(r, o, d), o, inst.subtract(Duration(minutes: o)), inst, 'days', exact);
        }
      } else {
        final inst = nextInstance(r, from);
        if (inst == null) continue;
        await _one(r, _slot(r, o, 0), o, inst.subtract(Duration(minutes: o)), inst, r.repeat, exact);
      }
    }
  }

  static Future<void> rescheduleAll() async {
    for (final r in list.value) {
      await _cancel(r);
      await _schedule(r);
    }
  }

  static Future<int> _nextId() async {
    final prefs = await SharedPreferences.getInstance();
    var n = (prefs.getInt(_seqKey) ?? 0) + 1;
    if (n >= 15000) n = 1;
    while (list.value.any((r) => r.id == n)) {
      n++;
    }
    await prefs.setInt(_seqKey, n);
    return n;
  }

  static Future<Reminder> add({
    required String text,
    required DateTime when,
    required List<int> offsets,
    String repeat = 'none',
    List<int> days = const [],
    int priority = 0,
    bool insist = false,
    String? tagId,
  }) async {
    final r = Reminder(
      id: await _nextId(),
      text: text,
      whenMs: when.millisecondsSinceEpoch,
      offsets: List.of(offsets),
      repeat: repeat,
      days: List.of(days),
      priority: priority,
      insist: insist,
      tagId: tagId,
    );
    list.value = [...list.value, r]..sort((a, b) => _sortKey(a).compareTo(_sortKey(b)));
    await _save();
    await ensureExactPermission();
    await _schedule(r);
    return r;
  }

  static Future<void> update(Reminder r) async {
    await _cancel(r);
    list.value = [...list.value]..sort((a, b) => _sortKey(a).compareTo(_sortKey(b)));
    await _save();
    await _schedule(r);
  }

  static Future<void> remove(Reminder r) async {
    await _cancel(r);
    list.value = list.value.where((x) => x.id != r.id).toList();
    await _save();
  }

  static Future<ReminderTag> addTag(String name) async {
    final t = ReminderTag('t${DateTime.now().millisecondsSinceEpoch}', name.trim());
    tags.value = [...tags.value, t];
    await _save();
    return t;
  }

  static Future<void> removeTag(ReminderTag t) async {
    tags.value = tags.value.where((x) => x.id != t.id).toList();
    for (final r in list.value) {
      if (r.tagId == t.id) r.tagId = null;
    }
    list.value = [...list.value];
    await _save();
    await rescheduleAll();
  }

  // ─────────────── Botones del aviso: posponer / apagar ───────────────

  static Future<void> handleResponse(NotificationResponse response, {bool background = false}) async {
    final payload = response.payload ?? '';
    final parts = payload.split(':');
    if (parts.length < 2 || parts[0] != 'rem') return;
    final rid = int.tryParse(parts[1]) ?? -1;
    final action = response.actionId ?? '';
    if (!(action == 'snooze5' || action == 'snooze10')) return;
    final minutes = action == 'snooze5' ? 5 : 10;
    try {
      if (background) {
        await _plugin.initialize(const InitializationSettings(
          android: AndroidInitializationSettings('@mipmap/ic_launcher'),
        ));
        await _tzInit(wantLocal: false);
      }
      final prefs = await SharedPreferences.getInstance();
      Reminder? r;
      final raw = prefs.getString(_prefsKey);
      if (raw != null) {
        for (final e in jsonDecode(raw) as List) {
          final m = Map<String, dynamic>.from(e as Map);
          if ((m['id'] as num).toInt() == rid) r = Reminder.fromJson(m);
        }
      }
      if (r == null) return;
      final tr = prefs.getString(_tagsKey);
      if (tr != null && tags.value.isEmpty) {
        final ts = <ReminderTag>[];
        for (final e in jsonDecode(tr) as List) {
          final m = Map<String, dynamic>.from(e as Map);
          ts.add(ReminderTag('${m['id']}', '${m['name']}'));
        }
        tags.value = ts;
      }
      final at = DateTime.now().add(Duration(minutes: minutes));
      var dnd = false;
      if (!background) dnd = dndGranted;
      final details = _details(r, 0, dnd: dnd || r.priority >= 1, shownFor: at);
      await _plugin.zonedSchedule(
        _snoozeId(rid),
        '${_title(r, 0)} (pospuesto)',
        r.text,
        tz.TZDateTime.from(at, tz.UTC),
        NotificationDetails(android: details),
        androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
        uiLocalNotificationDateInterpretation: UILocalNotificationDateInterpretation.absoluteTime,
        payload: 'rem:$rid:0',
      );
    } catch (e) {
      debugPrint('Audiochat recordatorio: posponer: $e');
    }
  }

  // ─────────────── No molestar ───────────────

  static Future<bool> hasDnd() => _checkDnd();

  static Future<void> openDndSettings() async {
    try {
      await _native.invokeMethod('openDndSettings');
    } catch (_) {}
  }

  /// Tras conceder el permiso: crea los canales que saltan No molestar y
  /// reprograma para usarlos.
  static Future<void> afterDndGranted() async {
    await _createChannels();
    await rescheduleAll();
  }

  /// Aviso de prueba inmediato de un nivel.
  static Future<void> testTier(int prio, int tier) async {
    final r = Reminder(id: 0, text: 'Así suena este aviso', whenMs: DateTime.now().millisecondsSinceEpoch, offsets: [0], priority: prio);
    final offset = [60, 30, 10, 0][tier];
    await _checkDnd();
    await _plugin.show(
      990000000 + prio * 4 + tier,
      '${_title(r, offset)} · prueba',
      r.text,
      NotificationDetails(android: _details(r, offset)),
    );
  }
}

// ───────────────────────── Voz → recordatorio ─────────────────────────

class ParsedReminder {
  ParsedReminder({required this.text, this.when, this.repeat = 'none', this.days = const [], this.priority = 0});
  String text;
  DateTime? when;
  String repeat;
  List<int> days;
  int priority;
}

const Map<String, int> _numWords = {
  'una': 1, 'uno': 1, 'dos': 2, 'tres': 3, 'cuatro': 4, 'cinco': 5, 'seis': 6, 'siete': 7,
  'ocho': 8, 'nueve': 9, 'diez': 10, 'once': 11, 'doce': 12,
};
const Map<String, int> _weekdayWords = {
  'lunes': 1, 'martes': 2, 'miércoles': 3, 'miercoles': 3, 'jueves': 4, 'viernes': 5, 'sábado': 6,
  'sabado': 6, 'domingo': 7,
};

/// Entiende frases como "mañana a las cinco de la tarde entrar en TikTok" o
/// "todos los lunes a las 9 llamar a mi hijo, urgente".
ParsedReminder parseReminderSpeech(String input, DateTime now) {
  var s = ' ${input.toLowerCase().replaceAll(RegExp(r'[¿?¡!,;]'), ' ')} ';
  s = s.replaceAll(RegExp(r'\s+'), ' ');
  String? take(RegExp re) {
    final m = re.firstMatch(s);
    if (m == null) return null;
    s = s.replaceRange(m.start, m.end, ' ');
    return m.group(0);
  }

  var prio = 0;
  if (take(RegExp(r'\burgente(mente)?\b')) != null) prio = 2;
  if (take(RegExp(r'\b(muy )?importante\b')) != null && prio == 0) prio = 1;

  var repeat = 'none';
  var days = <int>[];
  if (take(RegExp(r'\b(todos los d[ií]as|cada d[ií]a|diariamente)\b')) != null) {
    repeat = 'daily';
  } else if (take(RegExp(r'\b(entre semana|de lunes a viernes)\b')) != null) {
    repeat = 'weekdays';
  } else if (take(RegExp(r'\b(cada mes|todos los meses|mensualmente)\b')) != null) {
    repeat = 'monthly';
  } else if (take(RegExp(r'\b(cada a[ñn]o|todos los a[ñn]os|anualmente)\b')) != null) {
    repeat = 'yearly';
  } else if (take(RegExp(r'\b(cada semana|todas las semanas|semanalmente)\b')) != null) {
    repeat = 'weekly';
  } else {
    final m = RegExp(r'\b(todos los|cada) (lunes|martes|mi[eé]rcoles|jueves|viernes|s[aá]bado|domingo)s?\b').firstMatch(s);
    if (m != null) {
      final key = m.group(2)!;
      days = [_weekdayWords[key] ?? 1];
      repeat = 'days';
      s = s.replaceRange(m.start, m.end, ' ');
    }
  }

  // Momento del día ("de la tarde" mueve la hora a PM).
  var pm = false;
  var am = false;
  if (take(RegExp(r'\bde la (tarde|noche)\b')) != null) pm = true;
  if (take(RegExp(r'\bde la ma[ñn]ana\b')) != null) am = true;
  if (take(RegExp(r'\bde la madrugada\b')) != null) am = true;

  DateTime? date;
  DateTime? relative;
  var m = RegExp(r'\ben (\d+|una|un|dos|tres|cuatro|cinco|diez|quince|veinte|treinta) (minutos?|horas?|d[ií]as?)\b').firstMatch(s);
  if (m != null) {
    final raw = m.group(1)!;
    final n = int.tryParse(raw) ??
        {'una': 1, 'un': 1, 'dos': 2, 'tres': 3, 'cuatro': 4, 'cinco': 5, 'diez': 10, 'quince': 15, 'veinte': 20, 'treinta': 30}[raw] ??
        1;
    final unit = m.group(2)!;
    if (unit.startsWith('min')) {
      relative = now.add(Duration(minutes: n));
    } else if (unit.startsWith('hor')) {
      relative = now.add(Duration(hours: n));
    } else {
      date = DateTime(now.year, now.month, now.day + n);
    }
    s = s.replaceRange(m.start, m.end, ' ');
  } else if (take(RegExp(r'\ben media hora\b')) != null) {
    relative = now.add(const Duration(minutes: 30));
  }
  if (date == null && relative == null) {
    if (take(RegExp(r'\bpasado ma[ñn]ana\b')) != null) {
      date = DateTime(now.year, now.month, now.day + 2);
    } else if (take(RegExp(r'\bma[ñn]ana\b')) != null) {
      date = DateTime(now.year, now.month, now.day + 1);
    } else if (take(RegExp(r'\bhoy\b')) != null) {
      date = DateTime(now.year, now.month, now.day);
    } else {
      final wm = RegExp(r'\b(el |este |pr[oó]ximo )?(lunes|martes|mi[eé]rcoles|jueves|viernes|s[aá]bado|domingo)\b').firstMatch(s);
      if (wm != null && repeat == 'none') {
        final target = _weekdayWords[wm.group(2)!] ?? 1;
        var diff = (target - now.weekday) % 7;
        if (diff == 0) diff = 7;
        date = DateTime(now.year, now.month, now.day + diff);
        s = s.replaceRange(wm.start, wm.end, ' ');
      } else {
        final dm = RegExp(r'\b(el )?(\d{1,2})[/\-](\d{1,2})\b').firstMatch(s);
        if (dm != null) {
          final dd = int.parse(dm.group(2)!), mm = int.parse(dm.group(3)!);
          var cand = DateTime(now.year, mm, dd);
          if (cand.isBefore(DateTime(now.year, now.month, now.day))) cand = DateTime(now.year + 1, mm, dd);
          date = cand;
          s = s.replaceRange(dm.start, dm.end, ' ');
        } else {
          final dm2 = RegExp(r'\bel d[ií]a (\d{1,2})\b').firstMatch(s);
          if (dm2 != null) {
            final dd = int.parse(dm2.group(1)!);
            var cand = DateTime(now.year, now.month, dd);
            if (cand.isBefore(DateTime(now.year, now.month, now.day))) cand = DateTime(now.year, now.month + 1, dd);
            date = cand;
            s = s.replaceRange(dm2.start, dm2.end, ' ');
          }
        }
      }
    }
  }

  int? hour;
  int minute = 0;
  if (relative == null) {
    if (take(RegExp(r'\b(a )?mediod[ií]a\b')) != null) {
      hour = 12;
    } else if (take(RegExp(r'\ba medianoche\b')) != null) {
      hour = 0;
    } else {
      final tm = RegExp(r'\ba las? (\d{1,2}|una|dos|tres|cuatro|cinco|seis|siete|ocho|nueve|diez|once|doce)(?:(?: ?[:.h] ?| y | menos )(\d{1,2}|media|cuarto))?( en punto)?\b').firstMatch(s);
      if (tm != null) {
        final hs = tm.group(1)!;
        hour = int.tryParse(hs) ?? _numWords[hs] ?? 0;
        final full = tm.group(0)!;
        final mm = tm.group(2);
        if (mm != null) {
          final isMenos = full.contains(' menos ');
          var v = mm == 'media' ? 30 : (mm == 'cuarto' ? 15 : (int.tryParse(mm) ?? 0));
          if (isMenos) {
            hour = hour - 1;
            v = 60 - v;
          }
          minute = v;
        }
        s = s.replaceRange(tm.start, tm.end, ' ');
      }
    }
    if (hour != null) {
      if (pm && hour < 12) hour += 12;
      if (am && hour == 12) hour = 0;
      if (hour < 0) hour += 24;
    }
  }

  DateTime? when;
  if (relative != null) {
    when = DateTime(relative.year, relative.month, relative.day, relative.hour, relative.minute);
  } else if (hour != null || date != null) {
    final base = date ?? DateTime(now.year, now.month, now.day);
    var d = DateTime(base.year, base.month, base.day, hour ?? 9, minute);
    if (date == null && !d.isAfter(now)) d = DateTime(d.year, d.month, d.day + 1, d.hour, d.minute);
    when = d;
  }

  var text = s
      .replaceAll(RegExp(r'\b(recu[eé]rdame|recordatorio|av[ií]same|pon(me)? un|ponme|crea un|crear un)\b'), ' ')
      .replaceAll(RegExp(r'^\s*(de|que|para|a)\s+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  text = text.replaceAll(RegExp(r'^(de|que|para|a|el|la)\s+'), '').trim();
  if (text.isEmpty) text = input.trim();
  if (text.isNotEmpty) text = text[0].toUpperCase() + text.substring(1);
  return ParsedReminder(text: text, when: when, repeat: repeat, days: days, priority: prio);
}

// ───────────────────────── Pantallas ─────────────────────────

typedef AudioTranscriber = Future<String> Function(String path);

class RemindersScreen extends StatefulWidget {
  const RemindersScreen({super.key, this.transcribe});
  final AudioTranscriber? transcribe;
  @override
  State<RemindersScreen> createState() => _RemindersScreenState();
}

class _RemindersScreenState extends State<RemindersScreen> with WidgetsBindingObserver {
  String? _filterTag; // null = todas
  bool _waitingDnd = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    Reminders.hasDnd();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _waitingDnd) {
      _waitingDnd = false;
      unawaited(() async {
        if (await Reminders.hasDnd()) {
          await Reminders.afterDndGranted();
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('Listo: los recordatorios importantes y urgentes sonarán con No molestar.')));
          }
        }
      }());
    }
  }

  String _fmt(DateTime d) =>
      '${_dayNames[d.weekday - 1]} ${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year} '
      '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

  Future<void> askDndIfNeeded() async {
    if (await Reminders.hasDnd()) return;
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_dndDeclinedKey) == true) return;
    if (!mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        icon: const Icon(Icons.do_not_disturb_on_outlined, size: 36),
        title: const Text('No molestar'),
        content: const Text(
          'Los recordatorios importantes y urgentes sonarán aunque tengas No molestar. ¿Permitir?',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 16),
        ),
        actionsAlignment: MainAxisAlignment.spaceEvenly,
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Ahora no')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Permitir')),
        ],
      ),
    );
    if (ok == true) {
      _waitingDnd = true;
      await Reminders.openDndSettings();
    } else {
      await prefs.setBool(_dndDeclinedKey, true);
    }
  }

  Future<void> _edit({Reminder? r, ParsedReminder? draft}) async {
    final saved = await Navigator.push<Reminder?>(
      context,
      MaterialPageRoute(builder: (_) => ReminderEditPage(reminder: r, draft: draft)),
    );
    if (saved == null) return;
    if (saved.priority >= 1) await askDndIfNeeded();
  }

  Future<void> _voice() async {
    final t = widget.transcribe;
    if (t == null) return;
    final text = await showDialog<String?>(
      context: context,
      barrierDismissible: false,
      builder: (c) => _VoiceDialog(transcribe: t),
    );
    if (text == null || text.trim().isEmpty || !mounted) return;
    final parsed = parseReminderSpeech(text, DateTime.now());
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Entendí: "$text"')));
    await _edit(draft: parsed);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Recordatorios'),
        actions: [
          PopupMenuButton<String>(
            tooltip: 'Más',
            onSelected: (v) async {
              if (v == 'dnd') {
                _waitingDnd = true;
                if (await Reminders.hasDnd()) {
                  _waitingDnd = false;
                  await Reminders.afterDndGranted();
                  if (mounted) {
                    ScaffoldMessenger.of(context)
                        .showSnackBar(const SnackBar(content: Text('El permiso de No molestar ya está concedido.')));
                  }
                } else {
                  final prefs = await SharedPreferences.getInstance();
                  await prefs.remove(_dndDeclinedKey);
                  await askDndIfNeeded();
                }
              } else if (v.startsWith('t')) {
                final p = int.parse(v[1]);
                final tier = int.parse(v[2]);
                await Reminders.testTier(p, tier);
              }
            },
            itemBuilder: (_) => [
              const PopupMenuItem(value: 'dnd', child: Text('Permitir con No molestar')),
              const PopupMenuDivider(),
              for (var p = 0; p < 3; p++)
                for (var tier = 0; tier < 4; tier++)
                  PopupMenuItem(value: 't$p$tier', child: Text('Probar: ${_prioName[p]} · ${_tierName[tier]}')),
            ],
          ),
        ],
      ),
      floatingActionButton: Column(mainAxisSize: MainAxisSize.min, children: [
        if (widget.transcribe != null)
          FloatingActionButton.small(
            heroTag: 'rem_voice',
            tooltip: 'Crear por voz',
            onPressed: _voice,
            child: const Icon(Icons.mic),
          ),
        const SizedBox(height: 10),
        FloatingActionButton.extended(
          heroTag: 'rem_add',
          onPressed: () => _edit(),
          icon: const Icon(Icons.add_alarm),
          label: const Text('Añadir'),
        ),
      ]),
      body: ValueListenableBuilder<List<ReminderTag>>(
        valueListenable: Reminders.tags,
        builder: (context, tags, _) => ValueListenableBuilder<List<Reminder>>(
          valueListenable: Reminders.list,
          builder: (context, all, _) {
            final items = _filterTag == null ? all : all.where((r) => r.tagId == _filterTag).toList();
            final now = DateTime.now();
            return Column(children: [
              if (tags.isNotEmpty)
                SizedBox(
                  height: 52,
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: ChoiceChip(
                            label: const Text('Todas'), selected: _filterTag == null, onSelected: (_) => setState(() => _filterTag = null)),
                      ),
                      for (final t in tags)
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: GestureDetector(
                            onLongPress: () async {
                              final del = await showDialog<bool>(
                                context: context,
                                builder: (c) => AlertDialog(
                                  title: Text('Borrar la etiqueta "${t.name}"'),
                                  content: const Text('Los recordatorios no se borran, solo pierden la etiqueta.'),
                                  actions: [
                                    TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancelar')),
                                    FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Borrar')),
                                  ],
                                ),
                              );
                              if (del == true) {
                                if (_filterTag == t.id) setState(() => _filterTag = null);
                                await Reminders.removeTag(t);
                              }
                            },
                            child: ChoiceChip(
                                label: Text(t.name),
                                selected: _filterTag == t.id,
                                onSelected: (_) => setState(() => _filterTag = t.id)),
                          ),
                        ),
                    ],
                  ),
                ),
              Expanded(
                child: items.isEmpty
                    ? const Center(
                        child: Padding(
                          padding: EdgeInsets.all(32),
                          child: Text(
                            'Sin recordatorios.\nSon solo de este móvil: el otro usuario no los ve.',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: Colors.white60, fontSize: 16),
                          ),
                        ),
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.only(bottom: 150),
                        itemCount: items.length,
                        itemBuilder: (context, i) {
                          final r = items[i];
                          final next = nextInstance(r, now.subtract(const Duration(minutes: 1)));
                          final past = next == null;
                          final shown = next ?? r.when;
                          final tag = Reminders.tagName(r.tagId);
                          final rep = repeatSummary(r);
                          return Dismissible(
                            key: ValueKey('rem${r.id}'),
                            direction: DismissDirection.endToStart,
                            background: Container(
                              color: Colors.red.shade800,
                              alignment: Alignment.centerRight,
                              padding: const EdgeInsets.only(right: 20),
                              child: const Icon(Icons.delete, color: Colors.white),
                            ),
                            onDismissed: (_) => Reminders.remove(r),
                            child: ListTile(
                              leading: Icon(
                                past
                                    ? Icons.alarm_off
                                    : (r.priority == 2
                                        ? Icons.crisis_alert
                                        : (r.priority == 1 ? Icons.priority_high : Icons.alarm)),
                                color: past ? Colors.white38 : (r.priority == 2 ? Colors.redAccent : (r.priority == 1 ? Colors.orangeAccent : null)),
                              ),
                              title: Text(r.text, style: TextStyle(color: past ? Colors.white38 : null)),
                              subtitle: Text([
                                _fmt(shown),
                                if (rep.isNotEmpty) rep,
                                if (tag != null) '#$tag',
                                r.offsets.map(_offShort).join(', '),
                                if (r.insist) 'insiste',
                              ].join(' · ')),
                              onTap: () => _edit(r: r),
                              trailing: IconButton(icon: const Icon(Icons.delete_outline), onPressed: () => Reminders.remove(r)),
                            ),
                          );
                        },
                      ),
              ),
            ]);
          },
        ),
      ),
    );
  }
}

class _VoiceDialog extends StatefulWidget {
  const _VoiceDialog({required this.transcribe});
  final AudioTranscriber transcribe;
  @override
  State<_VoiceDialog> createState() => _VoiceDialogState();
}

class _VoiceDialogState extends State<_VoiceDialog> {
  final AudioRecorder _rec = AudioRecorder();
  String _state = 'start'; // start, rec, work
  String? _error;
  int _secs = 0;
  Timer? _timer;
  String? _path;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  Future<void> _start() async {
    try {
      if (!await _rec.hasPermission()) {
        setState(() => _error = 'Falta el permiso del micrófono.');
        return;
      }
      final dir = await getTemporaryDirectory();
      _path = '${dir.path}/rem_${DateTime.now().millisecondsSinceEpoch}.m4a';
      await _rec.start(
        const RecordConfig(encoder: AudioEncoder.aacLc, bitRate: 64000, sampleRate: 16000, numChannels: 1),
        path: _path!,
      );
      setState(() => _state = 'rec');
      _timer = Timer.periodic(const Duration(seconds: 1), (_) {
        _secs++;
        if (_secs >= 25) {
          _stop();
        } else if (mounted) {
          setState(() {});
        }
      });
    } catch (e) {
      if (mounted) setState(() => _error = 'No se pudo grabar: $e');
    }
  }

  Future<void> _stop() async {
    if (_state != 'rec') return;
    _timer?.cancel();
    setState(() => _state = 'work');
    try {
      final p = await _rec.stop();
      final text = await widget.transcribe(p ?? _path!);
      try {
        await File(p ?? _path!).delete();
      } catch (_) {}
      if (mounted) Navigator.pop(context, text);
    } catch (e) {
      if (mounted) setState(() {
        _error = 'No se pudo entender el audio: $e';
        _state = 'start';
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    unawaited(_rec.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Recordatorio por voz'),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        if (_error != null)
          Text(_error!, style: const TextStyle(color: Colors.redAccent))
        else if (_state == 'rec') ...[
          const Icon(Icons.mic, size: 48, color: Colors.redAccent),
          const SizedBox(height: 8),
          Text('Escuchando… ${_secs}s'),
          const SizedBox(height: 8),
          const Text('Ejemplo: "mañana a las cinco de la tarde entrar en TikTok"', textAlign: TextAlign.center, style: TextStyle(fontSize: 13, color: Colors.white60)),
        ] else if (_state == 'work') ...[
          const CircularProgressIndicator(),
          const SizedBox(height: 12),
          const Text('Entendiendo lo que dijiste…'),
        ] else
          const CircularProgressIndicator(),
      ]),
      actions: [
        TextButton(
          onPressed: () async {
            _timer?.cancel();
            try {
              await _rec.cancel();
            } catch (_) {}
            if (mounted) Navigator.pop(context, null);
          },
          child: const Text('Cancelar'),
        ),
        if (_state == 'rec') FilledButton(onPressed: _stop, child: const Text('Listo')),
      ],
    );
  }
}

class ReminderEditPage extends StatefulWidget {
  const ReminderEditPage({super.key, this.reminder, this.draft});
  final Reminder? reminder;
  final ParsedReminder? draft;
  @override
  State<ReminderEditPage> createState() => _ReminderEditPageState();
}

class _ReminderEditPageState extends State<ReminderEditPage> {
  late final TextEditingController _text;
  late DateTime _when;
  late Set<int> _offsets;
  String _repeat = 'none';
  Set<int> _days = {};
  int _priority = 0;
  bool _insist = false;
  String? _tag;

  @override
  void initState() {
    super.initState();
    final r = widget.reminder;
    final d = widget.draft;
    _text = TextEditingController(text: r?.text ?? d?.text ?? '');
    final soon = DateTime.now().add(const Duration(hours: 2));
    _when = r?.when ?? d?.when ?? DateTime(soon.year, soon.month, soon.day, soon.hour, 0);
    _offsets = {...(r?.offsets ?? kDefaultOffsets)};
    _repeat = r?.repeat ?? d?.repeat ?? 'none';
    _days = {...(r?.days ?? d?.days ?? const <int>[])};
    _priority = r?.priority ?? d?.priority ?? 0;
    _insist = r?.insist ?? (_priority == 2);
    _tag = r?.tagId;
    if (_repeat == 'days' && _days.isEmpty) _days = {_when.weekday};
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _newTag() async {
    final c = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Nueva etiqueta'),
        content: TextField(controller: c, autofocus: true, decoration: const InputDecoration(hintText: 'Hijo, trabajo, casa…')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancelar')),
          FilledButton(onPressed: () => Navigator.pop(ctx, c.text.trim()), child: const Text('Crear')),
        ],
      ),
    );
    if (name == null || name.isEmpty) return;
    final t = await Reminders.addTag(name);
    if (mounted) setState(() => _tag = t.id);
  }

  Future<void> _save() async {
    final text = _text.text.trim();
    if (text.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Escribe qué quieres recordar.')));
      return;
    }
    if (_offsets.isEmpty) _offsets.add(0);
    if (_repeat == 'days' && _days.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Elige al menos un día.')));
      return;
    }
    final offsets = _offsets.toList()..sort((a, b) => b.compareTo(a));
    final r = widget.reminder;
    Reminder out;
    if (r == null) {
      out = await Reminders.add(
        text: text,
        when: _when,
        offsets: offsets,
        repeat: _repeat,
        days: _days.toList()..sort(),
        priority: _priority,
        insist: _insist,
        tagId: _tag,
      );
    } else {
      r
        ..text = text
        ..whenMs = _when.millisecondsSinceEpoch
        ..offsets = offsets
        ..repeat = _repeat
        ..days = (_days.toList()..sort())
        ..priority = _priority
        ..insist = _insist
        ..tagId = _tag;
      await Reminders.update(r);
      out = r;
    }
    if (!mounted) return;
    if (_repeat == 'none' && !_when.isAfter(DateTime.now())) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Esa hora ya pasó: no sonará ningún aviso.')));
    }
    Navigator.pop(context, out);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.reminder == null ? 'Nuevo recordatorio' : 'Editar recordatorio')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        TextField(
          controller: _text,
          autofocus: widget.reminder == null && widget.draft == null,
          textCapitalization: TextCapitalization.sentences,
          decoration: const InputDecoration(labelText: 'Qué quieres recordar', border: OutlineInputBorder()),
        ),
        const SizedBox(height: 14),
        Row(children: [
          Expanded(
            child: OutlinedButton.icon(
              icon: const Icon(Icons.calendar_today),
              label: Text('${_when.day.toString().padLeft(2, '0')}/${_when.month.toString().padLeft(2, '0')}/${_when.year}'),
              onPressed: () async {
                final d = await showDatePicker(
                  context: context,
                  initialDate: _when,
                  firstDate: DateTime.now().subtract(const Duration(days: 1)),
                  lastDate: DateTime.now().add(const Duration(days: 3650)),
                );
                if (d != null) setState(() => _when = DateTime(d.year, d.month, d.day, _when.hour, _when.minute));
              },
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: OutlinedButton.icon(
              icon: const Icon(Icons.access_time),
              label: Text('${_when.hour.toString().padLeft(2, '0')}:${_when.minute.toString().padLeft(2, '0')}'),
              onPressed: () async {
                final t = await showTimePicker(
                  context: context,
                  initialTime: TimeOfDay(hour: _when.hour, minute: _when.minute),
                  builder: (cc, child) =>
                      MediaQuery(data: MediaQuery.of(cc).copyWith(alwaysUse24HourFormat: true), child: child!),
                );
                if (t != null) setState(() => _when = DateTime(_when.year, _when.month, _when.day, t.hour, t.minute));
              },
            ),
          ),
        ]),
        const SizedBox(height: 18),
        const Text('Repetir', style: TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 6),
        Wrap(spacing: 8, runSpacing: 4, children: [
          for (final k in kRepeats)
            ChoiceChip(
              label: Text(repeatLabel(k)),
              selected: _repeat == k,
              onSelected: (_) => setState(() {
                _repeat = k;
                if (k == 'days' && _days.isEmpty) _days = {_when.weekday};
              }),
            ),
        ]),
        if (_repeat == 'days')
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Wrap(spacing: 6, children: [
              for (var d = 1; d <= 7; d++)
                FilterChip(
                  label: Text(_dayNames[d - 1]),
                  selected: _days.contains(d),
                  onSelected: (v) => setState(() => v ? _days.add(d) : _days.remove(d)),
                ),
            ]),
          ),
        const SizedBox(height: 18),
        const Text('Importancia (cambia el sonido)', style: TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 6),
        SegmentedButton<int>(
          segments: const [
            ButtonSegment(value: 0, label: Text('Normal')),
            ButtonSegment(value: 1, label: Text('Importante')),
            ButtonSegment(value: 2, label: Text('Urgente')),
          ],
          selected: {_priority},
          onSelectionChanged: (s) => setState(() {
            _priority = s.first;
            if (_priority == 2) _insist = true;
          }),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Insistir hasta apagarlo'),
          subtitle: const Text('El aviso a la hora sigue sonando hasta que lo apagues'),
          value: _insist,
          onChanged: (v) => setState(() => _insist = v),
        ),
        const SizedBox(height: 8),
        const Text('Avisos (toca para quitar o poner)', style: TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 6),
        Wrap(spacing: 8, runSpacing: 4, children: [
          for (final o in kAllOffsets)
            FilterChip(
              label: Text(offsetLabel(o)),
              selected: _offsets.contains(o),
              onSelected: (v) => setState(() => v ? _offsets.add(o) : _offsets.remove(o)),
            ),
        ]),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            onPressed: () => setState(() {
              _offsets
                ..clear()
                ..addAll(kDefaultOffsets);
            }),
            child: const Text('Usar los avisos por defecto (1 h, 30, 10 min y a la hora)'),
          ),
        ),
        const SizedBox(height: 8),
        const Text('Etiqueta', style: TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 6),
        ValueListenableBuilder<List<ReminderTag>>(
          valueListenable: Reminders.tags,
          builder: (context, tags, _) => Wrap(spacing: 8, runSpacing: 4, children: [
            ChoiceChip(label: const Text('Ninguna'), selected: _tag == null, onSelected: (_) => setState(() => _tag = null)),
            for (final t in tags)
              ChoiceChip(label: Text(t.name), selected: _tag == t.id, onSelected: (_) => setState(() => _tag = t.id)),
            ActionChip(avatar: const Icon(Icons.add, size: 18), label: const Text('Nueva'), onPressed: _newTag),
          ]),
        ),
        const SizedBox(height: 24),
        FilledButton.icon(onPressed: _save, icon: const Icon(Icons.check), label: const Text('Guardar')),
      ]),
    );
  }
}
