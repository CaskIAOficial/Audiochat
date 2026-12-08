import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

/// Recordatorios locales de este móvil (no se envían a ningún servidor ni se
/// mezclan con los del otro usuario). Se programan como alarmas exactas de
/// Android, así que suenan con la app abierta o cerrada.
const _prefsKey = 'reminders_v1';

/// Avisos por defecto: minutos antes de la hora. 0 = a la hora exacta.
const List<int> kDefaultOffsets = [60, 30, 10, 0];

/// Todos los avisos que se pueden elegir.
const List<int> kAllOffsets = [1440, 180, 120, 60, 30, 15, 10, 5, 1, 0];

class _Tier {
  const _Tier(this.channelId, this.name, this.pattern, this.sound, this.importance);
  final String channelId;
  final String name;
  final List<int> pattern;
  final String sound;
  final Importance importance;
}

// Cada nivel tiene su propio canal: en Android el sonido y la vibración
// pertenecen al canal.
final List<_Tier> _tiers = [
  _Tier('audiochat_rem_soft_v1', 'Recordatorio: aviso suave', [0, 150], 'reminder_soft', Importance.high),
  _Tier('audiochat_rem_mid_v1', 'Recordatorio: aviso medio', [0, 250, 150, 250], 'reminder_mid', Importance.high),
  _Tier('audiochat_rem_near_v1', 'Recordatorio: aviso cercano', [0, 600, 200, 600], 'reminder_near', Importance.max),
  _Tier('audiochat_rem_now_v1', 'Recordatorio: a la hora', [0, 900, 250, 900, 250, 1400], 'reminder_now', Importance.max),
];

_Tier _tierFor(int offset) {
  if (offset >= 60) return _tiers[0];
  if (offset >= 30) return _tiers[1];
  if (offset > 0) return _tiers[2];
  return _tiers[3];
}

String offsetLabel(int m) {
  if (m == 0) return 'A la hora';
  if (m == 1440) return '1 día antes';
  if (m % 60 == 0) return m == 60 ? '1 hora antes' : '${m ~/ 60} horas antes';
  return '$m min antes';
}

class Reminder {
  Reminder({required this.id, required this.text, required this.whenMs, required this.offsets});
  final int id; // número pequeño y único
  String text;
  int whenMs;
  List<int> offsets;

  DateTime get when => DateTime.fromMillisecondsSinceEpoch(whenMs);

  Map<String, dynamic> toJson() => {'id': id, 'text': text, 'when': whenMs, 'offsets': offsets};

  static Reminder fromJson(Map<String, dynamic> j) => Reminder(
        id: (j['id'] as num).toInt(),
        text: '${j['text'] ?? ''}',
        whenMs: (j['when'] as num).toInt(),
        offsets: ((j['offsets'] as List?) ?? kDefaultOffsets).map((e) => (e as num).toInt()).toList(),
      );
}

class Reminders {
  Reminders._();
  static final FlutterLocalNotificationsPlugin _plugin = FlutterLocalNotificationsPlugin();
  static final ValueNotifier<List<Reminder>> list = ValueNotifier<List<Reminder>>([]);
  static bool _tzReady = false;

  static void _tz() {
    if (_tzReady) return;
    tzdata.initializeTimeZones();
    _tzReady = true;
  }

  static int _slotId(Reminder r, int offset) => r.id * 16 + kAllOffsets.indexOf(offset).clamp(0, 15);

  /// Crea los canales, lee los recordatorios guardados y reprograma las alarmas
  /// (también sirve tras actualizar la app).
  static Future<void> init() async {
    _tz();
    final android = _plugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    for (final t in _tiers) {
      await android?.createNotificationChannel(AndroidNotificationChannel(
        t.channelId,
        t.name,
        description: 'Avisos de tus recordatorios',
        importance: t.importance,
        playSound: true,
        sound: RawResourceAndroidNotificationSound(t.sound),
        enableVibration: true,
        vibrationPattern: Int64List.fromList(t.pattern),
        audioAttributesUsage: AudioAttributesUsage.alarm,
      ));
    }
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
    // Los de hace más de 7 días se quitan solos.
    final limit = DateTime.now().subtract(const Duration(days: 7)).millisecondsSinceEpoch;
    out.removeWhere((r) => r.whenMs < limit);
    out.sort((a, b) => a.whenMs.compareTo(b.whenMs));
    list.value = out;
  }

  static Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsKey, jsonEncode(list.value.map((r) => r.toJson()).toList()));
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
      try {
        await _plugin.cancel(_slotId(r, o));
      } catch (_) {}
    }
  }

  static Future<void> _schedule(Reminder r) async {
    _tz();
    final android = _plugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    bool exact = true;
    try {
      exact = await android?.canScheduleExactNotifications() ?? true;
    } catch (_) {}
    final now = DateTime.now();
    for (final o in r.offsets.toSet()) {
      if (!kAllOffsets.contains(o)) continue;
      final at = r.when.subtract(Duration(minutes: o));
      if (!at.isAfter(now.add(const Duration(seconds: 2)))) continue;
      final tier = _tierFor(o);
      final title = o == 0 ? '⏰ Ahora' : '⏰ ${offsetLabel(o).replaceFirst(' antes', '')}';
      final body = r.text;
      final details = AndroidNotificationDetails(
        tier.channelId,
        tier.name,
        channelDescription: 'Avisos de tus recordatorios',
        importance: tier.importance,
        priority: o == 0 ? Priority.max : Priority.high,
        category: AndroidNotificationCategory.reminder,
        playSound: true,
        sound: RawResourceAndroidNotificationSound(tier.sound),
        enableVibration: true,
        vibrationPattern: Int64List.fromList(tier.pattern),
        audioAttributesUsage: AudioAttributesUsage.alarm,
        autoCancel: o != 0,
        timeoutAfter: o == 0 ? 10 * 60 * 1000 : null,
        styleInformation: BigTextStyleInformation(
          o == 0 ? '$body\n\n(${_hm(r.when)})' : '$body\n(a las ${_hm(r.when)})',
          contentTitle: title,
        ),
      );
      try {
        await _plugin.zonedSchedule(
          _slotId(r, o),
          title,
          body,
          tz.TZDateTime.from(at, tz.UTC),
          NotificationDetails(android: details),
          androidScheduleMode:
              exact ? AndroidScheduleMode.exactAllowWhileIdle : AndroidScheduleMode.inexactAllowWhileIdle,
          uiLocalNotificationDateInterpretation: UILocalNotificationDateInterpretation.absoluteTime,
          payload: '',
        );
      } catch (e) {
        debugPrint('Audiochat recordatorio: no se pudo programar: $e');
      }
    }
  }

  static String _hm(DateTime d) =>
      '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

  static Future<void> rescheduleAll() async {
    for (final r in list.value) {
      await _cancel(r);
      await _schedule(r);
    }
  }

  static int _newId() => (DateTime.now().millisecondsSinceEpoch ~/ 1000) % 100000000;

  static Future<void> add(String text, DateTime when, List<int> offsets) async {
    var id = _newId();
    while (list.value.any((r) => r.id == id)) {
      id++;
    }
    final r = Reminder(id: id, text: text, whenMs: when.millisecondsSinceEpoch, offsets: List.of(offsets));
    list.value = [...list.value, r]..sort((a, b) => a.whenMs.compareTo(b.whenMs));
    await _save();
    await ensureExactPermission();
    await _schedule(r);
  }

  static Future<void> update(Reminder r, String text, DateTime when, List<int> offsets) async {
    await _cancel(r);
    r.text = text;
    r.whenMs = when.millisecondsSinceEpoch;
    r.offsets = List.of(offsets);
    list.value = [...list.value]..sort((a, b) => a.whenMs.compareTo(b.whenMs));
    await _save();
    await _schedule(r);
  }

  static Future<void> remove(Reminder r) async {
    await _cancel(r);
    list.value = list.value.where((x) => x.id != r.id).toList();
    await _save();
  }

  /// Aviso de prueba inmediato por cada nivel (para oír y sentir cada uno).
  static Future<void> testTier(int offset) async {
    final tier = _tierFor(offset);
    await _plugin.show(
      990000000 + _tiers.indexOf(tier),
      '⏰ Prueba: ${offsetLabel(offset)}',
      'Así suena este aviso',
      NotificationDetails(
        android: AndroidNotificationDetails(
          tier.channelId,
          tier.name,
          importance: tier.importance,
          priority: Priority.high,
          playSound: true,
          sound: RawResourceAndroidNotificationSound(tier.sound),
          enableVibration: true,
          vibrationPattern: Int64List.fromList(tier.pattern),
          audioAttributesUsage: AudioAttributesUsage.alarm,
        ),
      ),
    );
  }
}

class RemindersScreen extends StatefulWidget {
  const RemindersScreen({super.key});
  @override
  State<RemindersScreen> createState() => _RemindersScreenState();
}

class _RemindersScreenState extends State<RemindersScreen> {
  static const _days = ['lun', 'mar', 'mié', 'jue', 'vie', 'sáb', 'dom'];

  String _fmt(DateTime d) =>
      '${_days[d.weekday - 1]} ${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')} '
      '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

  Future<void> _edit([Reminder? r]) async {
    final textC = TextEditingController(text: r?.text ?? '');
    var when = r?.when ?? DateTime.now().add(const Duration(hours: 2));
    final offsets = <int>{...(r?.offsets ?? kDefaultOffsets)};
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (c) => StatefulBuilder(
        builder: (c, setS) => Padding(
          padding: EdgeInsets.fromLTRB(16, 16, 16, 16 + MediaQuery.of(c).viewInsets.bottom),
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(r == null ? 'Nuevo recordatorio' : 'Editar recordatorio',
                  style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
              const SizedBox(height: 12),
              TextField(
                controller: textC,
                autofocus: r == null,
                textCapitalization: TextCapitalization.sentences,
                decoration: const InputDecoration(labelText: 'Qué quieres recordar', border: OutlineInputBorder()),
              ),
              const SizedBox(height: 12),
              Row(children: [
                Expanded(
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.calendar_today),
                    label: Text('${when.day.toString().padLeft(2, '0')}/${when.month.toString().padLeft(2, '0')}/${when.year}'),
                    onPressed: () async {
                      final d = await showDatePicker(
                        context: c,
                        initialDate: when,
                        firstDate: DateTime.now().subtract(const Duration(days: 1)),
                        lastDate: DateTime.now().add(const Duration(days: 3650)),
                      );
                      if (d != null) setS(() => when = DateTime(d.year, d.month, d.day, when.hour, when.minute));
                    },
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.access_time),
                    label: Text('${when.hour.toString().padLeft(2, '0')}:${when.minute.toString().padLeft(2, '0')}'),
                    onPressed: () async {
                      final t = await showTimePicker(
                        context: c,
                        initialTime: TimeOfDay(hour: when.hour, minute: when.minute),
                        builder: (cc, child) => MediaQuery(
                            data: MediaQuery.of(cc).copyWith(alwaysUse24HourFormat: true), child: child!),
                      );
                      if (t != null) setS(() => when = DateTime(when.year, when.month, when.day, t.hour, t.minute));
                    },
                  ),
                ),
              ]),
              const SizedBox(height: 14),
              const Text('Avisos (toca para quitar o poner)', style: TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 6),
              Wrap(spacing: 8, runSpacing: 4, children: [
                for (final o in kAllOffsets)
                  FilterChip(
                    label: Text(offsetLabel(o)),
                    selected: offsets.contains(o),
                    onSelected: (v) => setS(() => v ? offsets.add(o) : offsets.remove(o)),
                  ),
              ]),
              const SizedBox(height: 6),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: () => setS(() {
                    offsets
                      ..clear()
                      ..addAll(kDefaultOffsets);
                  }),
                  child: const Text('Usar los avisos por defecto (1 h, 30, 10 min y a la hora)'),
                ),
              ),
              const SizedBox(height: 6),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: () {
                    if (textC.text.trim().isEmpty) return;
                    if (offsets.isEmpty) offsets.add(0);
                    Navigator.pop(c, true);
                  },
                  child: const Text('Guardar'),
                ),
              ),
            ]),
          ),
        ),
      ),
    );
    if (saved != true) return;
    final list = offsets.toList()..sort((a, b) => b.compareTo(a));
    if (r == null) {
      await Reminders.add(textC.text.trim(), when, list);
    } else {
      await Reminders.update(r, textC.text.trim(), when, list);
    }
    if (mounted && !when.isAfter(DateTime.now())) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Esa hora ya pasó: no sonará ningún aviso.')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Recordatorios'),
        actions: [
          PopupMenuButton<int>(
            tooltip: 'Probar avisos',
            icon: const Icon(Icons.notifications_active_outlined),
            onSelected: (o) => Reminders.testTier(o),
            itemBuilder: (_) => [
              for (final o in [60, 30, 10, 0]) PopupMenuItem(value: o, child: Text('Probar: ${offsetLabel(o)}')),
            ],
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _edit(),
        icon: const Icon(Icons.add_alarm),
        label: const Text('Añadir'),
      ),
      body: ValueListenableBuilder<List<Reminder>>(
        valueListenable: Reminders.list,
        builder: (context, items, _) {
          if (items.isEmpty) {
            return const Center(
              child: Padding(
                padding: EdgeInsets.all(32),
                child: Text(
                  'Sin recordatorios.\nSon solo de este móvil: el otro usuario no los ve.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white60, fontSize: 16),
                ),
              ),
            );
          }
          final now = DateTime.now();
          return ListView.builder(
            padding: const EdgeInsets.only(bottom: 90),
            itemCount: items.length,
            itemBuilder: (context, i) {
              final r = items[i];
              final past = !r.when.isAfter(now);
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
                  leading: Icon(past ? Icons.alarm_off : Icons.alarm, color: past ? Colors.white38 : null),
                  title: Text(r.text,
                      style: TextStyle(color: past ? Colors.white38 : null)),
                  subtitle: Text(
                      '${_fmt(r.when)} · ${r.offsets.map((o) => o == 0 ? 'a la hora' : '${o >= 60 && o % 60 == 0 ? '${o ~/ 60} h' : '$o min'}').join(', ')}'),
                  onTap: () => _edit(r),
                  trailing: IconButton(
                    icon: const Icon(Icons.delete_outline),
                    onPressed: () => Reminders.remove(r),
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }
}
