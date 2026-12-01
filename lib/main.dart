import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:archive/archive_io.dart' show ZipFileEncoder, extractFileToDisk;
import 'package:audioplayers/audioplayers.dart';
import 'package:cross_file/cross_file.dart';
import 'package:file_selector/file_selector.dart' show openFile, XTypeGroup;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:image_picker/image_picker.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:share_plus/share_plus.dart' show SharePlus, ShareParams;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:video_player/video_player.dart';
import 'package:whisper_ggml/whisper_ggml.dart';
import 'media_service.dart';

const _supabaseUrl = String.fromEnvironment('SUPABASE_URL');
const _supabaseKey = String.fromEnvironment('SUPABASE_ANON_KEY');
const _buildNumber = int.fromEnvironment('BUILD_NUMBER', defaultValue: 0);
const _releasesApi =
    'https://api.github.com/repos/CaskIAOficial/Audiochat/releases/latest';
// Versión disponible en GitHub; null cuando el móvil ya está actualizado.
final ValueNotifier<int?> _availableUpdateVersion = ValueNotifier<int?>(null);
const _storageLimit = 1024 * 1024 * 1024; // 1 GB del plan gratuito de Supabase
const _defaultRetention = 20; // días que un audio está en el servidor
// Sala privada existente de los dos participantes; no se crea una sala nueva.
const _fixedRoomCode = 'pinga';
const _reuploadDays = 7; // días en el servidor de un audio vuelto a subir
final mediaService = MediaService.instance;
// Motor Whisper local: Tiny va incluido en el APK y se copia al almacenamiento privado al iniciar.
final WhisperController _whisperController = WhisperController();
Future<void>? _whisperTinyPreparation;

Future<void> _ensureWhisperTinyModel() {
  final pending = _whisperTinyPreparation;
  if (pending != null) return pending;
  final preparation = () async {
    final model = WhisperModel.tiny;
    final modelPath = await _whisperController.getPath(model);
    final modelFile = File(modelPath);
    final asset = await rootBundle.load('assets/whisper/ggml-tiny.bin');
    if (await modelFile.exists() && await modelFile.length() == asset.lengthInBytes) return;
    await modelFile.parent.create(recursive: true);
    await modelFile.writeAsBytes(
      asset.buffer.asUint8List(asset.offsetInBytes, asset.lengthInBytes),
      flush: true,
    );
  }();
  _whisperTinyPreparation = preparation;
  return preparation.catchError((Object error) {
    _whisperTinyPreparation = null;
    throw error;
  });
}
// Un único reproductor compartido: al cerrar una pantalla de tema no se destruye.
final AudioPlayer _sharedChatAudioPlayer = AudioPlayer();
final ValueNotifier<int> _sharedPlayerTick = ValueNotifier<int>(0);
int _lastPlaybackNotificationUpdateMs = 0;
const int _playerNotificationId = 990021;
String? _sharedPlayingMessageId;
String? _sharedPlayingTopicId;
StreamSubscription<Duration>? _sharedPositionSubscription;
StreamSubscription<void>? _sharedCompletionSubscription;
bool _restoringSavedPlayback = false;
String? _restoreAttemptedId;
int _lastPlaybackWriteMs = 0;
const _savedPlaybackIdKey = 'saved_playback_message_id';
const _savedPlaybackTopicKey = 'saved_playback_topic_id';
const _savedPlaybackPositionKey = 'saved_playback_position_ms';
final ValueNotifier<int> mediaUsedBytes = ValueNotifier<int>(0);
final ValueNotifier<int> mediaQuotaBytes = ValueNotifier<int>(1024 * 1024 * 1024);

// Colores de la app (morado oscuro)
const kSeed = Color(0xFF7B3FE4);
const kAccent = Color(0xFF9B6DFF);
const kBgDark = Color(0xFF130B1F); // fondo general
const kBarDark = Color(0xFF1F1233); // barras superiores
const kChatBg = Color(0xFF160D26); // fondo del chat por defecto
const kMine = Color(0xFF5A2D9C); // burbuja mía
const kOther = Color(0xFF2C2142); // burbuja del otro

// Fondos de chat disponibles (solo se guardan en este móvil)
const _bgPresets = <(String, List<Color>)>[
  ('Morado oscuro', [Color(0xFF160D26)]),
  ('Negro', [Color(0xFF000000)]),
  ('Noche', [Color(0xFF0B0F1A)]),
  ('Violeta', [Color(0xFF1B0F2E), Color(0xFF3A1D63)]),
  ('Ciruela', [Color(0xFF2A0F2E), Color(0xFF551C4F)]),
  ('Medianoche', [Color(0xFF0F172A), Color(0xFF312E81)]),
  ('Océano', [Color(0xFF061B2B), Color(0xFF0F4C5C)]),
  ('Bosque', [Color(0xFF0B1F14), Color(0xFF14532D)]),
  ('Atardecer', [Color(0xFF1E1B4B), Color(0xFF7A2E5A), Color(0xFF2B0F1E)]),
];

BoxDecoration presetDecoration(int i) {
  final cs = _bgPresets[i].$2;
  if (cs.length == 1) return BoxDecoration(color: cs.first);
  return BoxDecoration(
    gradient: LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: cs,
    ),
  );
}

/// Fondo del chat de un tema (cada tema y cada persona tiene el suyo).
BoxDecoration chatBgDecoration(String topicId) {
  final v = prefs.getString('bg_$topicId');
  if (v != null) {
    if (v.startsWith('preset:')) {
      final i = int.tryParse(v.substring(7));
      if (i != null && i >= 0 && i < _bgPresets.length) return presetDecoration(i);
    } else if (v.startsWith('img:')) {
      final f = File(v.substring(4));
      if (f.existsSync()) {
        final dim = prefs.getDouble('bgdim_$topicId') ?? 0.35;
        return BoxDecoration(
          color: kChatBg,
          image: DecorationImage(
            image: ResizeImage(FileImage(f), width: 1080),
            fit: BoxFit.cover,
            colorFilter:
                ColorFilter.mode(Colors.black.withValues(alpha: dim), BlendMode.darken),
          ),
        );
      }
    }
  }
  return const BoxDecoration(color: kChatBg);
}

late final SharedPreferences prefs;
final notifier = FlutterLocalNotificationsPlugin();
const _notificationSettingsChannel = MethodChannel('audiochat/notification_settings');
const _deviceIdentityChannel = MethodChannel('audiochat/device_identity');
const _notificationToneChannels = <String, (String, String)>{
  'normal': ('mensajes', 'Mensajes normales'), 'buzz': ('audiochat_buzzer_v4', 'Zumbador'),
  'topic_important': ('audiochat_topic_important_v4', 'Importante'), 'important': ('audiochat_important_v4', 'MUY IMPORTANTE'),
};
Future<void> _openSystemNotificationChannel(String channelId) async =>
    _notificationSettingsChannel.invokeMethod<void>('openChannelSettings', {'channelId': channelId});

String? openTopicId; // tema abierto ahora mismo (para no notificar de ese)
String? _pendingNotificationTopicId;
Set<String> _heard = {}; // ids de mensajes ya escuchados / vistos
Set<String> _unheardOverrides = {}; // volver a marcar como no escuchado, solo en este móvil
bool storageDeleteBlocked = false; // falta el permiso de borrado en Supabase
bool _firebaseReady = false;
bool _appInForeground = true;
StreamSubscription<String>? _fcmTokenSubscription;

// IDs de mensajes ya presentados por el handler FCM en segundo plano.
const _pushNotifiedIdsKey = 'push_notified_message_ids';
bool _wasNotifiedByPush(String id) =>
    (prefs.getStringList(_pushNotifiedIdsKey) ?? const <String>[]).contains(id);

SupabaseClient get sb => Supabase.instance.client;
String get room => prefs.getString('room') ?? '';
String get myName => prefs.getString('name') ?? '';

bool isMineMessage(Map<String, dynamic> message) {
  final userId = sb.auth.currentUser?.id;
  final senderUserId = message['sender_user_id']?.toString();
  return (userId != null && senderUserId == userId) ||
      message['sender_id'] == deviceId;
}

bool isMineRequest(Map<String, dynamic> request) {
  final userId = sb.auth.currentUser?.id;
  final requesterUserId = request['requester_user_id']?.toString();
  return (userId != null && requesterUserId == userId) ||
      request['requester_id'] == deviceId;
}

@pragma('vm:entry-point')
Future<void> audiochatFirebaseMessagingBackgroundHandler(RemoteMessage message) async {
  WidgetsFlutterBinding.ensureInitialized();
  await Firebase.initializeApp();
  // Android muestra por sí mismo los mensajes FCM con notification.
  // Evita duplicarlos creando otra notificación desde el isolate background.
  if (message.notification != null) return;
  final data = message.data;
  final topicId = data['topic_id'] ?? '';
  final title = data['notification_title'] ?? 'Chat';
  if (topicId.isEmpty) return;

  final backgroundNotifier = FlutterLocalNotificationsPlugin();
  await backgroundNotifier.initialize(const InitializationSettings(
    android: AndroidInitializationSettings('@mipmap/ic_launcher'),
  ));
  final alertType = data['alert_type'] ?? 'message';
  final backgroundPrefs = await SharedPreferences.getInstance();
  if (alertType == 'message_moved') {
    await _applyMovedMessageNotification(backgroundNotifier, backgroundPrefs, data);
    return;
  }
  // Registrar el ID antes de mostrarlo para que el stream no repita el aviso al abrir.
  final messageId = data['message_id'] ?? data['alert_id'] ?? '';
  if (messageId.isNotEmpty) {
    final ids = backgroundPrefs.getStringList(_pushNotifiedIdsKey) ?? <String>[];
    if (!ids.contains(messageId)) ids.add(messageId);
    if (ids.length > 1000) ids.removeRange(0, ids.length - 1000);
    await backgroundPrefs.setStringList(_pushNotifiedIdsKey, ids);
  }
  if (alertType == 'important' || alertType == 'topic_important' || alertType == 'buzz') {
    final isBuzz = alertType == 'buzz';
    final isTopicImportant = alertType == 'topic_important';
    final channelId = isBuzz
        ? 'audiochat_buzzer_v4'
        : isTopicImportant
            ? 'audiochat_topic_important_v4'
            : 'audiochat_important_v4';
    final channelName = isBuzz
        ? 'Zumbador'
        : isTopicImportant
            ? 'Tema Importante'
            : 'Mensajes MUY IMPORTANTES';
    await backgroundNotifier.show(
      _stableNotificationId(data['alert_id'] ?? '${topicId}_$alertType'),
      title,
      data['notification_body'] ?? (isBuzz ? 'Te están llamando a este tema' : 'Mensaje muy importante'),
      NotificationDetails(
        android: AndroidNotificationDetails(
          channelId,
          channelName,
          channelDescription: isBuzz
              ? 'Avisos urgentes para entrar en un tema'
              : isTopicImportant
                  ? 'Avisos del tema Importante'
                  : 'Mensajes marcados como muy importantes',
          importance: Importance.max,
          priority: Priority.max,
          category: AndroidNotificationCategory.alarm,
          playSound: true,
          ticker: title,
        ),
      ),
      payload: topicId,
    );
    return;
  }

  final countKey = 'notification_count_$topicId';
  final count = (backgroundPrefs.getInt(countKey) ?? 0) + 1;
  await backgroundPrefs.setInt(countKey, count);
  final topicName = data['topic_name'] ?? title;
  await backgroundNotifier.show(
    _stableNotificationId(topicId),
    title,
    '$count ${count == 1 ? 'mensaje nuevo' : 'mensajes nuevos'} en $topicName',
    NotificationDetails(
      android: AndroidNotificationDetails(
        'mensajes',
        'Mensajes',
        channelDescription: 'Avisos de mensajes y audios nuevos',
        importance: Importance.high,
        priority: Priority.high,
        groupKey: _notificationGroupKey(topicId),
        setAsGroupSummary: true,
      ),
    ),
    payload: topicId,
  );
}

Future<void> _applyMovedMessageNotification(FlutterLocalNotificationsPlugin plugin, SharedPreferences storage, Map<String, dynamic> data) async {
  final oldId = (data['old_topic_id'] ?? '').toString();
  final newId = (data['topic_id'] ?? '').toString();
  final newName = (data['topic_name'] ?? 'Chat').toString();
  final messageId = (data['message_id'] ?? '').toString();
  final locallyMarkedUnheard = (storage.getStringList('unheard_overrides') ?? const <String>[]).contains(messageId);
  final heard = data['was_heard']?.toString() == 'true' && !locallyMarkedUnheard;
  final suppressNew = data['suppress_new_notification']?.toString() == 'true';
  if (oldId.isNotEmpty) {
    final key = 'notification_count_$oldId';
    final count = storage.getInt(key) ?? 0;
    if (count <= 1) {
      await storage.remove(key);
      await plugin.cancel(_stableNotificationId(oldId));
    } else {
      final next = count - 1;
      await storage.setInt(key, next);
      await plugin.show(_stableNotificationId(oldId), 'Chat',
        '$next ${next == 1 ? 'mensaje nuevo' : 'mensajes nuevos'}',
        NotificationDetails(android: AndroidNotificationDetails('mensajes', 'Mensajes',
          channelDescription: 'Avisos de mensajes y audios nuevos', importance: Importance.high,
          priority: Priority.high, groupKey: _notificationGroupKey(oldId), setAsGroupSummary: true)), payload: oldId);
    }
  }
  if (newId.isNotEmpty && !suppressNew) {
    if (heard) {
      await plugin.show(_stableNotificationId('moved-$messageId'), newName,
        'Se ha movido un audio aquí · ya escuchado',
        NotificationDetails(android: AndroidNotificationDetails('mensajes', 'Mensajes',
          channelDescription: 'Avisos de mensajes y audios nuevos', importance: Importance.high,
          priority: Priority.high, groupKey: _notificationGroupKey(newId))), payload: newId);
    } else {
      final key = 'notification_count_$newId';
      final next = (storage.getInt(key) ?? 0) + 1;
      await storage.setInt(key, next);
      await plugin.show(_stableNotificationId(newId), newName,
        '$next ${next == 1 ? 'mensaje nuevo' : 'mensajes nuevos'} · audio pendiente de escuchar',
        NotificationDetails(android: AndroidNotificationDetails('mensajes', 'Mensajes',
          channelDescription: 'Avisos de mensajes y audios nuevos', importance: Importance.high,
          priority: Priority.high, groupKey: _notificationGroupKey(newId), setAsGroupSummary: true)), payload: newId);
    }
  }
}

Future<void> _registerDeviceToken(String token) async {
  if (!_firebaseReady || room.isEmpty || token.isEmpty) return;
  try {
    final result = await sb.functions.invoke(
      'register-device',
      body: {
        'room': room,
        'device_id': deviceId,
        'participant_name': myName,
        'token': token,
        'platform': 'android',
      },
    );
    if (result.status < 200 || result.status >= 300) {
      debugPrint('Audiochat: registro push rechazado (${result.status})');
    }
  } catch (e) {
    // El chat debe seguir funcionando aunque el servicio push no esté configurado.
    debugPrint('Audiochat: no se pudo registrar el token push: $e');
  }
}

Future<void> registerCurrentDeviceForPush() async {
  if (!_firebaseReady || room.isEmpty) return;
  try {
    final token = await FirebaseMessaging.instance.getToken();
    if (token != null) await _registerDeviceToken(token);
  } catch (e) {
    debugPrint('Audiochat: no se pudo obtener el token FCM: $e');
  }
}

String get deviceId {
  var id = prefs.getString('device');
  if (id == null) {
    id = '${DateTime.now().microsecondsSinceEpoch}-${Random().nextInt(1 << 31)}';
    prefs.setString('device', id);
  }
  return id;
}

String p2(int n) => n.toString().padLeft(2, '0');
String fmt(int s) => '${s ~/ 60}:${p2(s % 60)}';
String fmtBytes(num b) {
  if (b < 1024) return '${b.round()} B';
  if (b >= 1073741824) return '${(b / 1073741824).toStringAsFixed(2)} GB';
  if (b >= 1048576) return '${(b / 1048576).toStringAsFixed(0)} MB';
  return '${(b / 1024).toStringAsFixed(0)} KB';
}

int createdMs(Map<String, dynamic> m) =>
    DateTime.parse(m['created_at'] as String).millisecondsSinceEpoch;

/// Tamaño aproximado de un audio en el servidor (si no se guardó, se estima).
int audioBytes(Map<String, dynamic> m) =>
    (m['size_bytes'] as num?)?.toInt() ??
    (((m['duration_ms'] as num?) ?? 0) * 6).toInt();

// ───────────────────────── Personalización (solo en este móvil) ─────────────────────────

/// Avisa a la app de que cambió el aspecto (colores / letra).
final uiTick = ValueNotifier<int>(0);

const _fonts = <(String, String?)>[
  ('Normal', null),
  ('Serif', 'serif'),
  ('Máquina', 'monospace'),
  ('Cursiva', 'cursive'),
  ('Casual', 'casual'),
  ('Condensada', 'sans-serif-condensed'),
];

const List<Color> _darkSwatches = [
  Color(0xFF130B1F),
  Color(0xFF000000),
  Color(0xFF0B0F1A),
  Color(0xFF1A1033),
  Color(0xFF2A0F2E),
  Color(0xFF0F172A),
  Color(0xFF061B2B),
  Color(0xFF0B1F14),
  Color(0xFF1F1233),
  Color(0xFF2B1B3D),
  Color(0xFF3A1D63),
  Color(0xFF4A1942),
  Color(0xFF1E293B),
  Color(0xFF14532D),
];

const List<Color> _bubbleSwatches = [
  Color(0xFF5A2D9C),
  Color(0xFF7B3FE4),
  Color(0xFF2C2142),
  Color(0xFF1F6FEB),
  Color(0xFF0E7C86),
  Color(0xFF1F7A4D),
  Color(0xFFC2410C),
  Color(0xFFB91C5B),
  Color(0xFF374151),
  Color(0xFF111827),
  Color(0xFF7C2D12),
  Color(0xFFB45309),
  Color(0xFF4C1D95),
  Color(0xFF831843),
];

Color uiColor(String key, Color def) {
  final v = prefs.getInt(key);
  return v == null ? def : Color(v);
}

/// Color de burbuja: el de este chat, si no el general, si no el de fábrica.
Color bubbleColor(String topicId, bool mine) => uiColor(
      mine ? 'mine_$topicId' : 'other_$topicId',
      uiColor(mine ? 'bub_mine' : 'bub_other', mine ? kMine : kOther),
    );

void setUi(String key, Color? c) {
  if (c == null) {
    prefs.remove(key);
  } else {
    prefs.setInt(key, c.toARGB32());
  }
  uiTick.value++;
}

Widget sectionLabel(String t) => Padding(
      padding: const EdgeInsets.only(top: 18, bottom: 8),
      child: Text(t, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
    );

Widget swatchRow(
  List<Color> colors,
  int? current,
  ValueChanged<Color> onPick,
  VoidCallback onReset,
) {
  return Wrap(
    spacing: 10,
    runSpacing: 10,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      for (final c in colors)
        GestureDetector(
          onTap: () => onPick(c),
          child: Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: c,
              shape: BoxShape.circle,
              border: Border.all(
                color: current == c.toARGB32() ? Colors.white : Colors.white24,
                width: current == c.toARGB32() ? 3 : 1,
              ),
            ),
          ),
        ),
      TextButton(onPressed: onReset, child: const Text('Por defecto')),
    ],
  );
}

// ───────────────────────── Lo importante ─────────────────────────

const _impStaleHours = 12; // horas sin escuchar el tema Importante
const _impManyUnheard = 3; // audios sin escuchar a partir de los que se avisa fuerte

/// El tema "Importante" tiene siempre el mismo id en los dos móviles,
/// así no se crean dos aunque lo abran a la vez.
String importantTopicId(String room) {
  int fnv(String s, int seed) {
    var h = seed;
    for (final u in s.codeUnits) {
      h ^= u;
      h = (h * 0x100000001b3) & 0x7fffffffffffffff;
    }
    return h;
  }

  final hex = fnv('importante:$room', 0x1234567890abcdef).toRadixString(16).padLeft(16, '0') +
      fnv('importante#$room', 0x0fedcba098765432).toRadixString(16).padLeft(16, '0');
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-4${hex.substring(13, 16)}-'
      '8${hex.substring(17, 20)}-${hex.substring(20, 32)}';
}

bool isImportantTopic(Map<String, dynamic> t) =>
    t['id'] == importantTopicId(room) ||
    '${t['name']}'.trim().toLowerCase() == 'importante';

/// Nivel de aviso de un tema: 0 nada, 1 con "!", 2 con "!" parpadeando en rojo.
(int, String) topicAlert(Map<String, dynamic> topic, List<Map<String, dynamic>> msgs) {
  final unheard =
      msgs.where((m) => !isMineMessage(m) && !isHeard(m['id'] as String)).toList();
  if (unheard.any((m) => m['important'] == true)) {
    return (2, '❗ Mensaje MUY IMPORTANTE sin escuchar');
  }
  if (!isImportantTopic(topic) || unheard.isEmpty) return (0, '');
  final oldest = unheard.map(createdMs).reduce(min);
  final hours = (DateTime.now().millisecondsSinceEpoch - oldest) / 3600000;
  final h = hours.floor();
  final since = h >= 24 ? '${h ~/ 24} d' : '$h h';
  final text = '${unheard.length} sin escuchar · desde hace $since';
  final strong = unheard.length >= _impManyUnheard || hours >= _impStaleHours;
  return (strong ? 2 : 1, text);
}

/// Hace parpadear lo que dibuje [builder] (t va de 0 a 1 y vuelve).
class Blink extends StatefulWidget {
  final bool active;
  final Widget Function(BuildContext, double) builder;
  const Blink({super.key, required this.active, required this.builder});
  @override
  State<Blink> createState() => _BlinkState();
}

class _BlinkState extends State<Blink> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 700),
  );

  void _sync() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (widget.active) {
        if (!_c.isAnimating) _c.repeat(reverse: true);
      } else {
        _c.stop();
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(Blink old) {
    super.didUpdateWidget(old);
    _sync();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: _c,
        builder: (c, _) => widget.builder(c, widget.active ? _c.value : 0.0),
      );
}

/// Pantalla de carga mientras llegan los temas.
class _Splash extends StatefulWidget {
  const _Splash();
  @override
  State<_Splash> createState() => _SplashState();
}

class _SplashState extends State<_Splash> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [kBgDark, Color(0xFF2A1450)],
          ),
        ),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ScaleTransition(
                scale: Tween(begin: 0.9, end: 1.08)
                    .animate(CurvedAnimation(parent: _c, curve: Curves.easeInOut)),
                child: Container(
                  width: 96,
                  height: 96,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: kAccent.withValues(alpha: 0.18),
                    border: Border.all(color: kAccent, width: 2),
                  ),
                  child: const Icon(Icons.graphic_eq, size: 52, color: Colors.white),
                ),
              ),
              const SizedBox(height: 22),
              const Text('Cargando tus temas…',
                  style: TextStyle(fontSize: 16, color: Colors.white70)),
              const SizedBox(height: 16),
              const SizedBox(
                width: 120,
                child: LinearProgressIndicator(minHeight: 3),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Cuándo se quita el audio del servidor: [days] días después de enviarse,
/// o 7 días después de volver a subirse si se pidió de nuevo.
int expireMs(Map<String, dynamic> m, int days) {
  final re = m['reuploaded_at'];
  if (re != null) {
    return DateTime.parse(re as String).millisecondsSinceEpoch +
        _reuploadDays * 86400000;
  }
  return createdMs(m) + days * 86400000;
}

// ───────────────────────── Peticiones de audios ─────────────────────────

/// Peticiones de la sala ("reenvíame estos audios"), siempre actualizadas.
final requestsNotifier = ValueNotifier<List<Map<String, dynamic>>>([]);

List<String> _idList(dynamic v) => ((v as List?) ?? const []).cast<String>();

/// Audios que yo he pedido y aún no han sido subidos.
Set<String> waitingIds() => {
      for (final r in requestsNotifier.value)
        if (isMineRequest(r) &&
            (r['status'] == 'pending' || r['status'] == 'accepted'))
          ..._idList(r['message_ids']),
    };

/// Audios que pedí y el otro ya no tenía.
Set<String> unavailableIds() => {
      for (final r in requestsNotifier.value)
        if (isMineRequest(r) && r['status'] == 'done')
          ..._idList(r['unavailable_ids']),
    };

/// Ordena del más antiguo al más nuevo.
List<Map<String, dynamic>> sorted(List<Map<String, dynamic>> d) =>
    [...d]..sort((a, b) => createdMs(a).compareTo(createdMs(b)));

bool isHeard(String id) => _heard.contains(id) && !_unheardOverrides.contains(id);

void markHeard(Iterable<String> ids) {
  final values = ids.toSet();
  final before = _heard.length;
  final hadOverrides = values.any(_unheardOverrides.contains);
  _heard.addAll(values);
  _unheardOverrides.removeAll(values);
  if (_heard.length != before || hadOverrides) {
    var list = _heard.toList();
    if (list.length > 3000) list = list.sublist(list.length - 3000);
    prefs.setStringList('heard', list);
    prefs.setStringList('unheard_overrides', _unheardOverrides.toList());
  }
}

/// Revierte el indicador de escucha únicamente en este dispositivo.
/// No escribe ni modifica el recibo remoto del otro participante.
void markUnheard(Iterable<String> ids) {
  final values = ids.toSet();
  if (values.isEmpty) return;
  _heard.removeAll(values);
  _unheardOverrides.addAll(values);
  for (final id in values) {
    _receipts[id]?.remove('heard_at');
    if (_receipts[id]?.isEmpty == true) _receipts.remove(id);
  }
  prefs.setStringList('heard', _heard.toList());
  prefs.setStringList('unheard_overrides', _unheardOverrides.toList());
  prefs.setString('receipts', jsonEncode(_receipts.map((k, v) => MapEntry(k, v.toList()))));
}

Future<void> _updatePlaybackNotification() async {
  if (_sharedPlayingMessageId == null) {
    await notifier.cancel(_playerNotificationId);
    _sharedPlayerTick.value++;
    return;
  }
  final playing = _sharedChatAudioPlayer.state == PlayerState.playing;
  final position = await _sharedChatAudioPlayer.getCurrentPosition() ?? Duration.zero;
  final duration = await _sharedChatAudioPlayer.getDuration() ?? Duration.zero;
  final counter = '${fmt(position.inSeconds)} / ${fmt(duration.inSeconds)}';
  await notifier.show(_playerNotificationId, 'Audiochat · Reproductor',
    playing ? 'Reproduciendo · $counter' : 'En pausa · $counter',
    NotificationDetails(android: AndroidNotificationDetails(
      'audiochat_player', 'Reproductor de audio',
      channelDescription: 'Controles del audio en reproducción',
      importance: Importance.low, priority: Priority.low,
      category: AndroidNotificationCategory.transport,
      ongoing: true, autoCancel: false, onlyAlertOnce: true, showWhen: false,
      actions: [
        AndroidNotificationAction(
          'player_toggle',
          playing ? 'Pausar' : 'Reproducir',
          showsUserInterface: true,
        ),
      ],
    )),
  );
  _sharedPlayerTick.value++;
}

Future<void> _handlePlayerNotificationAction(String actionId) async {
  final player = _sharedChatAudioPlayer;
  if (actionId == 'player_toggle') {
    if (player.state == PlayerState.playing) { await player.pause(); }
    else if (_sharedPlayingMessageId != null) { await player.resume(); }
    await _saveSharedPlaybackPosition(force: true);
  } else if (actionId == 'player_back' || actionId == 'player_forward') {
    final current = await player.getCurrentPosition() ?? Duration.zero;
    final next = actionId == 'player_back' ? current - const Duration(seconds: 10) : current + const Duration(seconds: 10);
    await player.seek(next < Duration.zero ? Duration.zero : next);
  }
  await _updatePlaybackNotification();
}

Future<void> _saveSharedPlaybackPosition({
  Duration? position,
  bool force = false,
}) async {
  if (_restoringSavedPlayback) return;
  final id = _sharedPlayingMessageId;
  if (id == null) return;
  final now = DateTime.now().millisecondsSinceEpoch;
  if (!force && now - _lastPlaybackWriteMs < 1000) return;
  _lastPlaybackWriteMs = now;
  try {
    final current = position ?? await _sharedChatAudioPlayer.getCurrentPosition() ?? Duration.zero;
    await prefs.setString(_savedPlaybackIdKey, id);
    await prefs.setString(_savedPlaybackTopicKey, _sharedPlayingTopicId ?? prefs.getString(_savedPlaybackTopicKey) ?? '');
    await prefs.setInt(_savedPlaybackPositionKey, current.inMilliseconds);
  } catch (e) {
    debugPrint('Audiochat: no se pudo guardar la posición del audio: $e');
  }
}

Future<void> _clearSavedPlayback() async {
  await prefs.remove(_savedPlaybackIdKey);
  await prefs.remove(_savedPlaybackTopicKey);
  await prefs.remove(_savedPlaybackPositionKey);
}

void snack(BuildContext c, String s) =>
    ScaffoldMessenger.of(c).showSnackBar(SnackBar(
      content: Text(s),
      behavior: SnackBarBehavior.floating,
      // Deja libre el compositor del chat y sitúa los avisos por encima.
      margin: EdgeInsets.fromLTRB(12, 0, 12, 84 + MediaQuery.of(c).padding.bottom),
      duration: const Duration(seconds: 3),
    ));

// ───────────────────────── Audios guardados en el móvil ─────────────────────────

Set<String> localIds = {}; // ids de mensajes con el audio ya en este móvil
final localTick = ValueNotifier<int>(0); // avisa cuando cambia lo descargado
Directory? _audioDirCache;

Future<Directory> audioDir() async {
  if (_audioDirCache != null) return _audioDirCache!;
  final base = await getApplicationDocumentsDirectory();
  final d = Directory('${base.path}/audios');
  if (!await d.exists()) await d.create(recursive: true);
  return _audioDirCache = d;
}

Future<File> localFile(String id) async =>
    File('${(await audioDir()).path}/$id.m4a');

Future<void> loadLocalIds() async {
  final d = await audioDir();
  localIds = d
      .listSync()
      .whereType<File>()
      .map((f) => f.uri.pathSegments.last)
      .where((n) => n.endsWith('.m4a'))
      .map((n) => n.substring(0, n.length - 4))
      .toSet();
  localTick.value++;
}

/// Copia local del historial para que la limpieza remota no haga desaparecer
/// mensajes de este móvil. La desinstalación elimina esta copia privada; al
/// reinstalar se reconstruye todo lo que aún siga en la nube.
final Map<String, Map<String, dynamic>> _cachedRoomMessages = {};
String? _cachedRoomCode;
bool _freshInstallForRestore = false;
bool _restoreMessagesCapped = false;
bool _initialMessageCacheSaved = false;
bool _restoreMediaCapped = false;
DateTime? _messageRestoreCutoff;
DateTime? _mediaRestoreCutoff;
Set<String> _restoredMediaIds = <String>{};
final ValueNotifier<Map<String, int>> _messageRestoreProgress =
    ValueNotifier<Map<String, int>>({'done': 0, 'total': 0, 'failed': 0});
final Set<String> _initialRestoreAudioPending = <String>{};

Future<void> _completeInitialMessageRestoreIfReady() async {
  if (!_restoreMessagesCapped || !_initialMessageCacheSaved ||
      _initialRestoreAudioPending.isNotEmpty) return;
  if ((_messageRestoreProgress.value['failed'] ?? 0) > 0) return;
  _restoreMessagesCapped = false;
  await prefs.setBool('cloud_messages_restore_done_$room', true);
}

void _markInitialRestoreAudio(String id, bool success) {
  if (!_initialRestoreAudioPending.remove(id)) return;
  final current = _messageRestoreProgress.value;
  _messageRestoreProgress.value = {
    'done': (current['done'] ?? 0) + 1,
    'total': current['total'] ?? 0,
    'failed': (current['failed'] ?? 0) + (success ? 0 : 1),
  };
  if (success) unawaited(_completeInitialMessageRestoreIfReady());
}

List<Map<String, dynamic>> _latestRestoreMessagesPerKind(
  List<Map<String, dynamic>> rows,
) {
  final groups = <String, List<Map<String, dynamic>>>{};
  for (final row in rows) {
    final kind = '${row['kind'] ?? 'unknown'}';
    final id = row['id']?.toString() ?? '';
    if (kind == 'text' &&
        row['body'] == null &&
        _cachedRoomMessages[id]?['body'] == null) {
      continue;
    }
    if (kind == 'audio' &&
        row['audio_url'] == null &&
        !localIds.contains(id)) {
      continue;
    }
    groups.putIfAbsent(kind, () => <Map<String, dynamic>>[]).add(row);
  }
  final selected = <Map<String, dynamic>>[];
  for (final entry in groups.entries) {
    final group = entry.value;
    group.sort((a, b) => DateTime.parse('${b['created_at']}')
        .compareTo(DateTime.parse('${a['created_at']}')));
    if (entry.key == 'text') {
      selected.addAll(group.take((group.length * 0.40).ceil()));
      continue;
    }
    final fraction = entry.key == 'audio' ? 0.40 : 0.20;
    int bytesOf(Map<String, dynamic> row) {
      final raw = row['size_bytes'];
      final parsed = raw is num ? raw.toInt() : int.tryParse('${raw ?? ''}') ?? 0;
      return parsed > 0 ? parsed : (entry.key == 'audio' ? audioBytes(row) : 0);
    }
    final totalBytes = group.fold<int>(0, (sum, row) => sum + bytesOf(row));
    final targetBytes = (totalBytes * fraction).ceil();
    var accumulated = 0;
    final chosen = <Map<String, dynamic>>[];
    for (final row in group) {
      if (accumulated >= targetBytes && chosen.isNotEmpty) break;
      chosen.add(row);
      accumulated += bytesOf(row);
    }
    selected.addAll(chosen);
  }
  return selected;
}

List<Map<String, dynamic>> _latestTwentyPercentPerKind(
  List<Map<String, dynamic>> rows,
) {
  final groups = <String, List<Map<String, dynamic>>>{};
  for (final row in rows) {
    final kind = '${row['kind'] ?? 'unknown'}';
    groups.putIfAbsent(kind, () => <Map<String, dynamic>>[]).add(row);
  }
  final selected = <Map<String, dynamic>>[];
  for (final group in groups.values) {
    group.sort((a, b) => DateTime.parse('${b['created_at']}')
        .compareTo(DateTime.parse('${a['created_at']}')));
    int bytesOf(Map<String, dynamic> row) {
      final raw = row['size_bytes'];
      return raw is num ? raw.toInt() : int.tryParse('${raw ?? ''}') ?? 0;
    }
    final totalBytes = group.fold<int>(0, (sum, row) => sum + bytesOf(row));
    final targetBytes = (totalBytes * 0.20).ceil();
    var accumulated = 0;
    final chosen = <Map<String, dynamic>>[];
    for (final row in group) {
      if (accumulated >= targetBytes && chosen.isNotEmpty) break;
      chosen.add(row);
      accumulated += bytesOf(row);
    }
    selected.addAll(chosen);
  }
  return selected;
}

Future<File> _messageCacheFile(String roomCode) async {
  final base = await getApplicationDocumentsDirectory();
  final key = base64Url.encode(utf8.encode(roomCode));
  return File('${base.path}/audiochat_messages_$key.json');
}

Future<void> loadMessageCache(String roomCode) async {
  _cachedRoomCode = roomCode;
  _cachedRoomMessages.clear();
  _restoreMessagesCapped = _freshInstallForRestore && prefs.getBool('cloud_messages_restore_done_$roomCode') != true;
  _restoreMediaCapped = _freshInstallForRestore && prefs.getBool('cloud_media_restore_done_$roomCode') != true;
  final messageCutoff = prefs.getString('cloud_messages_restore_cutoff_$roomCode');
  final mediaCutoff = prefs.getString('cloud_media_restore_cutoff_$roomCode');
  _messageRestoreCutoff = messageCutoff == null ? null : DateTime.tryParse(messageCutoff);
  _mediaRestoreCutoff = mediaCutoff == null ? null : DateTime.tryParse(mediaCutoff);
  _restoredMediaIds = (prefs.getStringList('cloud_media_restore_ids_$roomCode') ?? <String>[]).toSet();
  if (_restoreMessagesCapped && _messageRestoreCutoff == null) {
    _messageRestoreCutoff = DateTime.now().toUtc();
    await prefs.setString('cloud_messages_restore_cutoff_$roomCode',
        _messageRestoreCutoff!.toIso8601String());
  }
  if (_restoreMediaCapped && _mediaRestoreCutoff == null) {
    _mediaRestoreCutoff = DateTime.now().toUtc();
    await prefs.setString('cloud_media_restore_cutoff_$roomCode',
        _mediaRestoreCutoff!.toIso8601String());
  }
  if (roomCode.isEmpty) return;
  try {
    final file = await _messageCacheFile(roomCode);
    if (!await file.exists()) return;
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is List) {
      for (final item in decoded) {
        if (item is Map && item['id'] != null) {
          _cachedRoomMessages['${item['id']}'] = Map<String, dynamic>.from(item);
        }
      }
    }
  } catch (e) {
    debugPrint('Audiochat: no se pudo leer la copia local del historial: $e');
  }
}

List<Map<String, dynamic>> mergeMessageCache(List<Map<String, dynamic>> remote) {
  final merged = <String, Map<String, dynamic>>{};
  final restoreRows = _restoreMessagesCapped
      ? _latestRestoreMessagesPerKind(remote)
      : (_messageRestoreCutoff == null
          ? remote
          : remote.where((row) {
              final id = '${row['id']}';
              final created = DateTime.tryParse('${row['created_at']}');
              return _cachedRoomMessages.containsKey(id) ||
                  (created != null && !created.isBefore(_messageRestoreCutoff!));
            }).toList());
  for (final row in restoreRows) {
    final id = '${row['id']}';
    final cached = _cachedRoomMessages[id];
    final source = row['remote_deleted_at'] != null && cached != null
        ? <String, dynamic>{
            ...row,
            'body': cached['body'],
            'heard_at': row['heard_at'] ?? cached['heard_at'],
          }
        : row;
    final copy = Map<String, dynamic>.from(source)..remove('_local_cache_only');
    merged[id] = copy;
    _cachedRoomMessages[id] = copy;
  }
  for (final entry in _cachedRoomMessages.entries) {
    merged.putIfAbsent(entry.key, () =>
        Map<String, dynamic>.from(entry.value)..['_local_cache_only'] = true);
  }
  return sorted(merged.values.toList());
}

Future<bool> persistMessageCache(List<Map<String, dynamic>> rows) async {
  if (room.isEmpty || _cachedRoomCode != room) return false;
  try {
    for (final row in rows) {
      if (row['_local_cache_only'] == true) continue;
      final copy = Map<String, dynamic>.from(row)..remove('_local_cache_only');
      _cachedRoomMessages['${row['id']}'] = copy;
    }
    final file = await _messageCacheFile(room);
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(jsonEncode(_cachedRoomMessages.values.toList()), flush: true);
    if (await file.exists()) await file.delete();
    await temp.rename(file.path);
    return true;
  } catch (e) {
    debugPrint('Audiochat: no se pudo guardar la copia local del historial: $e');
    return false;
  }
}

Future<void> removeCachedMessages(Iterable<String> ids) async {
  for (final id in ids) {
    _cachedRoomMessages.remove(id);
  }
  if (_cachedRoomCode == room) {
    try {
      final file = await _messageCacheFile(room);
      final temp = File('${file.path}.tmp');
      await temp.writeAsString(jsonEncode(_cachedRoomMessages.values.toList()), flush: true);
      if (await file.exists()) await file.delete();
      await temp.rename(file.path);
    } catch (_) {}
  }
}

/// Confirma al servidor que este dispositivo ya conserva el mensaje. La
/// limpieza remota exige confirmación de los dos móviles antes de borrar.
Future<void> ackDownloadedMessages(Iterable<Map<String, dynamic>> rows) async {
  final ready = <Map<String, dynamic>>[];
  for (final row in rows) {
    final id = row['id']?.toString() ?? '';
    if (id.isEmpty) continue;
    if (row['kind'] == 'text') {
      final cached = _cachedRoomMessages[id];
      if (cached != null && cached['body'] != null) {
        ready.add({'message_id': id, 'room': room, 'device_id': deviceId});
      }
    } else if (row['kind'] == 'audio' && localIds.contains(id)) {
      try {
        final file = await localFile(id);
        if (await file.exists()) {
          final length = await file.length();
          final expected = (row['size_bytes'] as num?)?.toInt() ?? 0;
          if (length > 0 && (expected <= 0 || length == expected)) {
            ready.add({'message_id': id, 'room': room, 'device_id': deviceId});
          }
        }
      } catch (_) {}
    }
  }
  if (ready.isEmpty) return;
  try {
    await sb.from('message_download_acks').upsert(
      ready, onConflict: 'message_id,device_id',
    );
  } catch (e) {
    debugPrint('Audiochat: confirmación de descarga pendiente: $e');
  }
}

Future<void> saveLocalCopy(String id, File src) async {
  final dst = await localFile(id);
  await src.copy(dst.path);
  localIds.add(id);
  localTick.value++;
}

Future<void> _removeLocal(List<Map<String, dynamic>> list) async {
  for (final m in list) {
    final id = m['id'] as String;
    try {
      final f = await localFile(id);
      if (await f.exists()) await f.delete();
    } catch (_) {}
    localIds.remove(id);
  }
  localTick.value++;
}

String _audioStoragePath(String value) {
  final uri = Uri.tryParse(value);
  if (uri != null) {
    final marker = '/audios/';
    final index = uri.path.indexOf(marker);
    if (index >= 0) return Uri.decodeComponent(uri.path.substring(index + marker.length));
  }
  return value;
}

Future<String> _signedAudioUrl(String value) async {
  final path = _audioStoragePath(value);
  final signed = await sb.storage.from('audios').createSignedUrl(path, 3600);
  return signed;
}

final _dlQueue = <Map<String, dynamic>>[];
final _dlQueued = <String>{};
bool _dlRunning = false;

/// Descarga el audio al móvil (como WhatsApp), de uno en uno.
void enqueueDownload(Map<String, dynamic> m) {
  final id = m['id'] as String;
  if (m['kind'] != 'audio' || m['audio_url'] == null) return;
  if (localIds.contains(id) || _dlQueued.contains(id)) return;
  _dlQueued.add(id);
  _dlQueue.add(m);
  _pumpDownloads();
}

Future<void> _pumpDownloads() async {
  if (_dlRunning) return;
  _dlRunning = true;
  while (_dlQueue.isNotEmpty) {
    final m = _dlQueue.removeAt(0);
    final id = m['id'] as String;
    try {
      await _download(
        id, m['audio_url'] as String,
        expectedBytes: (m['size_bytes'] as num?)?.toInt(),
      );
    } catch (_) {}
    _dlQueued.remove(id);
  }
  _dlRunning = false;
}

Future<void> _download(String id, String url, {int? expectedBytes}) async {
  final dst = await localFile(id);
  final part = File('${dst.path}.part');
  final client = HttpClient();
  var success = false;
  try {
    final signedUrl = await _signedAudioUrl(url);
    final req = await client.getUrl(Uri.parse(signedUrl));
    final res = await req.close();
    if (res.statusCode != 200) {
      await res.drain();
      throw HttpException('HTTP ${res.statusCode}');
    }
    await res.pipe(part.openWrite());
    final downloadedLength = await part.length();
    if (downloadedLength <= 0) throw const HttpException('El audio descargado está vacío');
    if (expectedBytes != null && expectedBytes > 0 && downloadedLength != expectedBytes) {
      throw HttpException('El audio descargado está incompleto; no se confirma la copia.');
    }
    await part.rename(dst.path);
    localIds.add(id);
    localTick.value++;
    await ackDownloadedMessages([{'id': id, 'kind': 'audio'}]);
    success = true;
  } finally {
    client.close();
    _markInitialRestoreAudio(id, success);
  }
}

Future<bool> _urlAlive(String url) async {
  final client = HttpClient();
  try {
    final signedUrl = await _signedAudioUrl(url);
    final req = await client.headUrl(Uri.parse(signedUrl));
    final res = await req.close();
    await res.drain();
    return res.statusCode == 200;
  } catch (_) {
    return false;
  } finally {
    client.close();
  }
}

/// Quita del servidor los audios con más de [days] días, pero solo los que
/// este móvil ya tiene guardados. El mensaje se queda; solo caduca el audio.
Future<int> cleanupExpired(List<Map<String, dynamic>> data, int days) async {
  final now = DateTime.now().millisecondsSinceEpoch;
  final old = data
      .where((m) =>
          m['kind'] == 'audio' &&
          m['audio_url'] != null &&
          expireMs(m, days) < now &&
          localIds.contains(m['id']))
      .toList();
  if (old.isEmpty) return 0;
  final paths = old.map((m) => (m['audio_url'] as String).split('/audios/').last).toList();
  final removed = await sb.storage.from('audios').remove(paths);
  if (removed.isEmpty) {
    // O ya los borró el otro móvil, o falta el permiso de borrado en Supabase
    if (await _urlAlive(old.first['audio_url'] as String)) {
      storageDeleteBlocked = true;
      return 0;
    }
  }
  storageDeleteBlocked = false;
  final ids = old.map((m) => m['id'] as String).toList();
  for (var i = 0; i < ids.length; i += 50) {
    await sb
        .from('messages')
        .update({'audio_url': null}).inFilter('id', ids.sublist(i, min(i + 50, ids.length)));
  }
  return old.length;
}

// ───────────────────────── Borrar ─────────────────────────

Future<bool> confirm(
  BuildContext c,
  String title,
  String text, {
  String yes = 'Borrar',
  String no = 'Cancelar',
}) async {
  final r = await showDialog<bool>(
    context: c,
    builder: (d) => AlertDialog(
      title: Text(title),
      content: Text(text),
      actions: [
        TextButton(onPressed: () => Navigator.pop(d, false), child: Text(no)),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
          onPressed: () => Navigator.pop(d, true),
          child: Text(yes),
        ),
      ],
    ),
  );
  return r == true;
}

List<String> _audioPaths(List<Map<String, dynamic>> list) => list
    .where((m) => m['kind'] == 'audio' && m['audio_url'] != null)
    .map((m) => (m['audio_url'] as String).split('/audios/').last)
    .toList();

Future<void> _removeFiles(List<String> paths) async {
  if (paths.isEmpty) return;
  try {
    await sb.storage.from('audios').remove(paths);
  } catch (_) {}
}

/// Borra mensajes (para los dos) y sus archivos de audio.
Future<void> deleteMessages(List<Map<String, dynamic>> list) async {
  final ids = list.map((m) => m['id'] as String).toList();
  for (var i = 0; i < ids.length; i += 50) {
    await sb
        .from('messages')
        .delete()
        .inFilter('id', ids.sublist(i, min(i + 50, ids.length)));
  }
  await _removeFiles(_audioPaths(list));
  await _removeLocal(list);
}

/// Borra un tema entero con todos sus mensajes.
Future<void> deleteTopic(String topicId, List<Map<String, dynamic>> topicMsgs) async {
  await sb.from('topics').delete().eq('id', topicId);
  await _removeFiles(_audioPaths(topicMsgs));
  await _removeLocal(topicMsgs);
}

int _stableNotificationId(String value) {
  var hash = 0x811c9dc5;
  for (final byte in utf8.encode(value)) {
    hash = ((hash ^ byte) * 0x01000193) & 0x7fffffff;
  }
  return hash == 0 ? 1 : hash;
}

String _notificationGroupKey(String topicId) => 'audiochat-topic-$topicId';

Future<void> showSpecialAlert({
  required String alertType,
  required String alertId,
  required String topicId,
  required String title,
  required String body,
}) async {
  final isBuzz = alertType == 'buzz';
  final isTopicImportant = alertType == 'topic_important';
  final channelId = isBuzz
      ? 'audiochat_buzzer_v4'
      : isTopicImportant
          ? 'audiochat_topic_important_v4'
          : 'audiochat_important_v4';
  final channelName = isBuzz
      ? 'Zumbador'
      : isTopicImportant
          ? 'Tema Importante'
          : 'Mensajes MUY IMPORTANTES';
  await notifier.show(
    _stableNotificationId(alertId),
    title,
    body,
    NotificationDetails(
      android: AndroidNotificationDetails(
        channelId,
        channelName,
        channelDescription: isBuzz
            ? 'Avisos urgentes para entrar en un tema'
            : isTopicImportant
                ? 'Avisos del tema Importante'
                : 'Mensajes marcados como muy importantes',
        importance: Importance.max,
        priority: Priority.max,
        category: AndroidNotificationCategory.alarm,
        playSound: true,
        ticker: title,
      ),
    ),
    payload: topicId,
  );
}

Future<void> notifyTopicSummary(
  String title, {
  required String topicId,
  required String topicName,
  int addedMessages = 1,
}) async {
  final countKey = 'notification_count_$topicId';
  final count = (prefs.getInt(countKey) ?? 0) + addedMessages;
  await prefs.setInt(countKey, count);
  await notifier.show(
    _stableNotificationId(topicId),
    title,
    '$count ${count == 1 ? 'mensaje nuevo' : 'mensajes nuevos'} en $topicName',
    NotificationDetails(
      android: AndroidNotificationDetails(
        'mensajes',
        'Mensajes',
        channelDescription: 'Avisos de mensajes y audios nuevos',
        importance: Importance.high,
        priority: Priority.high,
        groupKey: _notificationGroupKey(topicId),
        setAsGroupSummary: true,
      ),
    ),
  );
}

// ───────────────────────── Bandeja de salida (enviar sin internet) ─────────────────────────

/// Mensajes guardados en el móvil que aún no se han enviado. Se guardan en
/// SharedPreferences ('outbox') y se envían solos en cuanto hay internet.
List<Map<String, dynamic>> _outbox = [];
final outboxTick = ValueNotifier<int>(0); // avisa cuando cambia la bandeja
final _recentSent = <Map<String, dynamic>>[]; // recién enviados (evita parpadeos)
bool _flushing = false;
Timer? _outboxTimer;
final _offlineToasted = <String>{};
final messengerKey = GlobalKey<ScaffoldMessengerState>();

void toast(String s) => messengerKey.currentState
  ?..hideCurrentSnackBar()
  ..showSnackBar(SnackBar(content: Text(s)));

/// UUID v4 aleatorio generado en el móvil.
String newUuid() {
  final r = Random.secure();
  final b = List<int>.generate(16, (_) => r.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final s = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return '${s.substring(0, 8)}-${s.substring(8, 12)}-${s.substring(12, 16)}-'
      '${s.substring(16, 20)}-${s.substring(20)}';
}

Future<void> loadOutbox() async {
  try {
    final raw = prefs.getString('outbox');
    if (raw != null) {
      _outbox = (jsonDecode(raw) as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
    }
  } catch (_) {
    _outbox = [];
  }
  outboxTick.value++;
  _ensureOutboxTimer();
}

Future<void> _saveOutbox() async {
  await prefs.setString('outbox', jsonEncode(_outbox));
  outboxTick.value++;
}

void _ensureOutboxTimer() {
  if (_outbox.isEmpty) {
    _outboxTimer?.cancel();
    _outboxTimer = null;
    return;
  }
  _outboxTimer ??= Timer.periodic(const Duration(seconds: 15), (_) => flushOutbox());
}


List<Map<String, dynamic>> outboxItems(String topicId) =>
    _outbox.where((o) => o['topicId'] == topicId).toList();

/// Un elemento de la bandeja con forma de mensaje, para dibujarlo en el chat.
Map<String, dynamic> _outboxAsMessage(Map<String, dynamic> o, {required bool pending}) => {
      'id': o['clientId'],
      'room': o['room'],
      'topic_id': o['topicId'],
      'sender_id': deviceId,
      'sender_name': o['senderName'],
      'kind': o['kind'],
      'body': o['body'],
      'audio_url': o['audioUrl'],
      'duration_ms': o['durationMs'],
      'size_bytes': o['sizeBytes'],
      'reply_to': o['replyTo'],
      'created_at': DateTime.fromMillisecondsSinceEpoch(o['createdAtMs'] as int, isUtc: true)
          .toIso8601String(),
      '_pending': pending,
    };

/// Mensajes de este tema que todavía no han llegado por el stream:
/// los recién enviados y los pendientes (estos con reloj).
List<Map<String, dynamic>> outboxMessages(String topicId, Set<String> inStream) {
  final now = DateTime.now().millisecondsSinceEpoch;
  _recentSent.removeWhere((o) => now - (o['sentAtMs'] as int) > 15000);
  return [
    for (final o in _recentSent)
      if (o['topicId'] == topicId && !inStream.contains(o['clientId']))
        _outboxAsMessage(o, pending: false),
    for (final o in _outbox)
      if (o['topicId'] == topicId && !inStream.contains(o['clientId']))
        _outboxAsMessage(o, pending: true),
  ];
}

Map<String, dynamic> _newOutboxItem(String topicId, String kind, String? replyTo) => {
      'clientId': newUuid(),
      'room': room,
      'senderName': myName,
      'topicId': topicId,
      'kind': kind,
      'body': null,
      'durationMs': null,
      'sizeBytes': 0,
      'replyTo': replyTo,
      'localPath': null,
      'audioUrl': null,
      'createdAtMs': DateTime.now().millisecondsSinceEpoch,
      'attempts': 0,
    };

Future<void> enqueueText(String topicId, String text, {String? replyTo}) async {
  final it = _newOutboxItem(topicId, 'text', replyTo)
    ..['body'] = text
    ..['sizeBytes'] = utf8.encode(text).length;
  _outbox.add(it);
  await _saveOutbox();
  _ensureOutboxTimer();
  unawaited(flushOutbox());
}

/// Guarda el audio grabado en una carpeta permanente del móvil (la misma donde
/// viven los audios descargados) y lo pone en la cola de envío.
Future<void> enqueueAudio(String topicId, File recorded, int durationMs,
    {String? replyTo}) async {
  final it = _newOutboxItem(topicId, 'audio', replyTo);
  final id = it['clientId'] as String;
  final dst = await localFile(id);
  await recorded.copy(dst.path);
  try {
    await recorded.delete();
  } catch (_) {}
  localIds.add(id);
  localTick.value++;
  it['localPath'] = dst.path;
  it['durationMs'] = durationMs;
  it['sizeBytes'] = await dst.length();
  _outbox.add(it);
  await _saveOutbox();
  _ensureOutboxTimer();
  unawaited(flushOutbox());
}

/// Descarta un pendiente (y su audio, también el de Storage si ya se había subido).
Future<void> discardOutbox(String clientId) async {
  final i = _outbox.indexWhere((o) => o['clientId'] == clientId);
  if (i < 0) return;
  final it = _outbox.removeAt(i);
  await _dropFiles(it);
  await _saveOutbox();
  _ensureOutboxTimer();
}

Future<void> _dropFiles(Map<String, dynamic> it) async {
  if (it['kind'] != 'audio') return;
  try {
    final f = File(it['localPath'] as String);
    if (await f.exists()) await f.delete();
  } catch (_) {}
  localIds.remove(it['clientId']);
  localTick.value++;
  final url = it['audioUrl'] as String?;
  if (url != null) {
    try {
      await sb.storage.from('audios').remove([url.split('/audios/').last]);
    } catch (_) {}
  }
}

/// Envía la bandeja, de uno en uno y en orden. Si falla por la red, para y
/// lo vuelve a intentar más tarde (sin tirar el mensaje).
Future<void> flushOutbox() async {
  if (_flushing || _outbox.isEmpty) return;
  _flushing = true;
  try {
    while (_outbox.isNotEmpty) {
      final it = _outbox.first;
      final r = await _sendItem(it);
      if (r == 0) {
        // Enviado
        _outbox.remove(it);
        _recentSent.add({...it, 'sentAtMs': DateTime.now().millisecondsSinceEpoch});
        _offlineToasted.remove(it['clientId']);
        await _saveOutbox();
      } else if (r == 2) {
        // Imposible de enviar: se descarta para no atascar la cola
        _outbox.remove(it);
        await _dropFiles(it);
        await _saveOutbox();
      } else {
        // Sin conexión o error temporal: se reintenta más tarde
        it['attempts'] = ((it['attempts'] as num?)?.toInt() ?? 0) + 1;
        await _saveOutbox();
        if (_offlineToasted.add(it['clientId'] as String)) {
          toast('Sin conexión: se enviará cuando haya internet');
        }
        break;
      }
    }
  } finally {
    _flushing = false;
    _ensureOutboxTimer();
  }
}

/// 0 = enviado, 1 = reintentar más tarde, 2 = imposible (descartar).
Future<int> _sendItem(Map<String, dynamic> it) async {
  try {
    if (it['kind'] == 'audio' && it['audioUrl'] == null) {
      final f = File(it['localPath'] as String);
      if (!await f.exists()) {
        toast('Se descartó un audio pendiente porque su archivo ya no existe');
        return 2;
      }
      final name = '${it['topicId']}/${it['clientId']}_$deviceId.m4a';
      try {
        await sb.storage
            .from('audios')
            .upload(name, f, fileOptions: const FileOptions(contentType: 'audio/mp4'))
            .timeout(const Duration(seconds: 60));
      } on StorageException catch (e) {
        // 409 = ya se subió en un intento anterior (mismo nombre): vale
        final dup = e.statusCode == '409' || e.message.toLowerCase().contains('already exists');
        if (!dup) rethrow;
      }
      it['audioUrl'] = sb.storage.from('audios').getPublicUrl(name);
      await _saveOutbox(); // así, si falla el insert, solo se repite el insert
    }
    await _insertOutbox(it).timeout(const Duration(seconds: 15));
    return 0;
  } on PostgrestException catch (e) {
    if (e.code == '23505') return 0; // clave duplicada: ya estaba enviado
    if (e.code == '23503') {
      toast('Se descartó un mensaje pendiente: ese tema ya no existe');
      return 2;
    }
    return 1;
  } catch (_) {
    return 1;
  }
}

/// Inserta con el id generado en el móvil: reintentar nunca duplica.
/// No se envía created_at: lo pone el servidor.
Future<void> _insertOutbox(Map<String, dynamic> it) async {
  final row = {
    'id': it['clientId'],
    'room': it['room'],
    'topic_id': it['topicId'],
    'sender_id': deviceId,
    'sender_name': it['senderName'],
    'kind': it['kind'],
    'body': it['body'],
    'audio_url': it['audioUrl'],
    'duration_ms': it['durationMs'],
    'size_bytes': it['sizeBytes'],
    if (it['replyTo'] != null) 'reply_to': it['replyTo'],
  };
  try {
    await sb.from('messages').insert(row);
  } on PostgrestException catch (e) {
    // Si aún no existe una columna nueva en Supabase, se envía sin ella
    final r = Map.of(row);
    if (e.message.contains('size_bytes')) r.remove('size_bytes');
    if (e.message.contains('reply_to')) r.remove('reply_to');
    if (r.length == row.length) rethrow;
    await sb.from('messages').insert(r);
  }
}

// ───────────────────────── Tics: visto y escuchado ─────────────────────────

/// Avisos pendientes de enviar: id del mensaje -> campos ('seen_at', 'heard_at').
/// Se guardan en el móvil para no perderlos si no hay internet.
Map<String, Set<String>> _receipts = {};
bool _receiptsBusy = false;

void loadReceipts() {
  try {
    final raw = prefs.getString('receipts');
    if (raw != null) {
      _receipts = (jsonDecode(raw) as Map)
          .map((k, v) => MapEntry(k as String, (v as List).cast<String>().toSet()));
    }
  } catch (_) {
    _receipts = {};
  }
}

void addReceipts(Iterable<String> ids, String field) {
  if (ids.isEmpty) return;
  for (final id in ids) {
    (_receipts[id] ??= {}).add(field);
  }
  prefs.setString('receipts', jsonEncode(_receipts.map((k, v) => MapEntry(k, v.toList()))));
  unawaited(flushReceipts());
}

Future<void> flushReceipts() async {
  if (_receiptsBusy || _receipts.isEmpty) return;
  _receiptsBusy = true;
  try {
    final now = DateTime.now().toUtc().toIso8601String();
    for (final id in _receipts.keys.toList()) {
      final fields = _receipts[id]!;
      try {
        await sb
            .from('messages')
            .update({for (final f in fields) f: now})
            .eq('id', id)
            .timeout(const Duration(seconds: 15));
      } on PostgrestException catch (e) {
        // Columna sin crear (falta el SQL) o mensaje borrado: se olvida, no se reintenta
        if (!(e.code == '42703' || e.message.contains('seen_at') || e.message.contains('heard_at'))) {
          rethrow;
        }
      }
      _receipts.remove(id);
    }
  } catch (_) {
    // sin internet: se reintenta más tarde
  } finally {
    _receiptsBusy = false;
    prefs.setString('receipts', jsonEncode(_receipts.map((k, v) => MapEntry(k, v.toList()))));
  }
}

// ───────────────────────── Actualizar la app ─────────────────────────

/// Busca una versión nueva en GitHub Releases y ofrece descargarla.
Future<void> checkUpdate(BuildContext context, {bool silent = false}) async {
  if (!silent) snack(context, 'Buscando actualización…');
  try {
    final client = HttpClient();
    final req = await client.getUrl(Uri.parse(_releasesApi));
    req.headers.set('Accept', 'application/vnd.github+json');
    final res = await req.close();
    final body = await res.transform(utf8.decoder).join();
    client.close();
    if (!context.mounted) return;
    if (res.statusCode != 200) {
      snack(context,
          'No pude consultar actualizaciones (código ${res.statusCode}). ¿El repositorio es público?');
      return;
    }
    final j = jsonDecode(body) as Map<String, dynamic>;
    final latest =
        int.tryParse((j['tag_name'] as String).replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;
    if (latest <= _buildNumber) {
      _availableUpdateVersion.value = null;
      await prefs.remove('available_update_version');
      if (!silent) snack(context, 'No hay actualizaciones disponibles. Tu versión instalada es la v$_buildNumber.');
      return;
    }
    final assets = (j['assets'] as List).cast<Map<String, dynamic>>();
    final apk = assets.where((a) => (a['name'] as String).endsWith('.apk'));
    if (apk.isEmpty) {
      if (!silent) snack(context, 'Hay versión nueva pero aún no tiene APK');
      return;
    }
    // Solo avisar cuando la release ya incluye el APK descargable.
    _availableUpdateVersion.value = latest;
    await prefs.setInt('available_update_version', latest);
    final url = apk.first['browser_download_url'] as String;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('Nueva versión v$latest'),
        content: Text('Tienes la v$_buildNumber. Audiochat descargará la '
            'actualización y abrirá el instalador de Android. No necesitas '
            'desinstalar la versión actual.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Ahora no')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Descargar e instalar')),
        ],
      ),
    );
    if (ok == true) {
      if (!context.mounted) return;
      final downloaded = ValueNotifier<int>(0);
      final total = ValueNotifier<int>(-1);
      final stage = ValueNotifier<String>('Conectando con GitHub…');
      final dialogFuture = showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => AlertDialog(
          title: Text('Actualizando Audiochat v$latest'),
          content: ValueListenableBuilder<int>(
            valueListenable: downloaded,
            builder: (context, bytes, _) => ValueListenableBuilder<int>(
              valueListenable: total,
              builder: (context, expected, _) => ValueListenableBuilder<String>(
                valueListenable: stage,
                builder: (context, label, _) {
                  final known = expected > 0;
                  final percent = known ? (bytes / expected).clamp(0.0, 1.0).toDouble() : null;
                  final mb = (bytes / (1024 * 1024)).toStringAsFixed(1);
                  final totalMb = known
                      ? ' de ${(expected / (1024 * 1024)).toStringAsFixed(1)} MB'
                      : '';
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(label),
                      const SizedBox(height: 16),
                      LinearProgressIndicator(value: percent),
                      const SizedBox(height: 10),
                      Text(known
                          ? '${(percent! * 100).toStringAsFixed(0)} % · $mb$totalMb'
                          : '$mb MB descargados'),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      );
      final downloadClient = HttpClient()
        ..connectionTimeout = const Duration(seconds: 30)
        ..idleTimeout = const Duration(seconds: 60);
      var dialogClosed = false;
      void closeProgressDialog() {
        if (dialogClosed) return;
        dialogClosed = true;
        if (context.mounted) Navigator.of(context, rootNavigator: true).pop();
      }
      try {
        stage.value = 'Descargando el APK desde GitHub…';
        final request = await downloadClient.getUrl(Uri.parse(url));
        request.followRedirects = true;
        request.maxRedirects = 10;
        request.headers.set(HttpHeaders.acceptHeader, '*/*');
        final response = await request.close();
        if (response.statusCode != HttpStatus.ok) {
          await response.drain();
          throw HttpException('GitHub respondió HTTP ${response.statusCode}');
        }
        total.value = response.contentLength;
        final temp = await getTemporaryDirectory();
        final apkFile = File('${temp.path}/audiochat-update-v$latest.apk');
        if (await apkFile.exists()) await apkFile.delete();
        final sink = apkFile.openWrite();
        var received = 0;
        try {
          await for (final chunk in response) {
            received += chunk.length;
            downloaded.value = received;
            sink.add(chunk);
          }
          await sink.flush();
        } finally {
          await sink.close();
        }
        final actualLength = await apkFile.length();
        if (received < 10 * 1024 * 1024 ||
            actualLength != received ||
            (total.value > 0 && received != total.value)) {
          await apkFile.delete();
          throw FormatException(
            'El APK llegó incompleto (${(received / (1024 * 1024)).toStringAsFixed(1)} MB).',
          );
        }
        final header = await apkFile.openRead(0, 4).fold<List<int>>(
          <int>[],
          (all, part) => all..addAll(part),
        );
        if (header.length < 4 || header[0] != 0x50 || header[1] != 0x4b) {
          await apkFile.delete();
          throw const FormatException(
            'GitHub no ha entregado un APK válido. No se instalará un archivo incorrecto.',
          );
        }
        stage.value = 'Descarga completa. Abriendo el instalador de Android…';
        final result = await OpenFilex.open(
          apkFile.path,
          type: 'application/vnd.android.package-archive',
        );
        if (result.type != ResultType.done) {
          throw Exception(
            'Android no pudo abrir el instalador: ${result.message}. '
            'Comprueba que Audiochat tenga permiso para instalar aplicaciones desconocidas.',
          );
        }
        closeProgressDialog();
        snack(context,
            'APK descargado. Si Android lo solicita, confirma la instalación de Audiochat v$latest.');
      } catch (e) {
        closeProgressDialog();
        if (context.mounted) snack(context, 'No se pudo actualizar Audiochat: $e');
      } finally {
        downloadClient.close(force: true);
        downloaded.dispose();
        total.dispose();
        stage.dispose();
      }
      await dialogFuture;
    }
  } catch (e) {
    if (context.mounted && !silent) snack(context, 'Error al buscar actualización: $e');
  }
}

// ───────────────────────── Importar copia de seguridad ─────────────────────────

/// Elige un .zip y restaura los archivos y estados locales.
/// La identidad del dispositivo nunca se importa: la cuenta Auth recupera su puesto.
Future<bool> importBackup() async {
  final picked = await openFile();
  if (picked == null) return false;
  final tmp = await getTemporaryDirectory();
  final zipTmp = File('${tmp.path}/import.zip');
  await picked.openRead().cast<List<int>>().pipe(zipTmp.openWrite());
  final outDir = Directory('${tmp.path}/import_out');
  if (await outDir.exists()) await outDir.delete(recursive: true);
  await outDir.create(recursive: true);
  try {
    await extractFileToDisk(zipTmp.path, outDir.path);
    final meta = File('${outDir.path}/data.json');
    if (!await meta.exists()) {
      throw Exception('Ese archivo no es una copia de seguridad de AudioChat');
    }
    final j = jsonDecode(await meta.readAsString()) as Map<String, dynamic>;
    final r = j['room'] as String?;
    final n = j['name'] as String?;
    if (r != _fixedRoomCode || n == null) {
      throw Exception('La copia no pertenece a esta sala o está incompleta');
    }
    await prefs.setString('room', _fixedRoomCode);
    await prefs.setString('name', n);
    markHeard(((j['heard'] as List?) ?? []).cast<String>());
    final dst = await audioDir();
    final audios = Directory('${outDir.path}/audios');
    if (await audios.exists()) {
      for (final f in audios.listSync().whereType<File>()) {
        final name = f.uri.pathSegments.last;
        if (!name.endsWith('.m4a')) continue;
        final target = File('${dst.path}/$name');
        if (!await target.exists()) await f.copy(target.path);
      }
    }
    await loadLocalIds();
    return true;
  } finally {
    try {
      await outDir.delete(recursive: true);
      await zipTmp.delete();
    } catch (_) {}
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Whisper Tiny se prepara bajo demanda al pulsar «Transcribir».
  // No se carga el modelo de 75 MB durante el arranque de la aplicación.
  prefs = await SharedPreferences.getInstance();
  _freshInstallForRestore = !prefs.containsKey('device');
  // ANDROID_ID permanece estable tras desinstalar y reinstalar la app. En
  // instalaciones ya existentes se conserva el identificador actual.
  if (!prefs.containsKey('device')) {
    try {
      final stableId = await _deviceIdentityChannel.invokeMethod<String>('getStableDeviceId');
      if (stableId != null && stableId.isNotEmpty) await prefs.setString('device', stableId);
    } catch (e) {
      debugPrint('Audiochat: identidad estable Android no disponible: $e');
    }
  }
  await loadMessageCache(room);
  final savedUpdateVersion = prefs.getInt('available_update_version');
  if (savedUpdateVersion != null && savedUpdateVersion > _buildNumber) {
    _availableUpdateVersion.value = savedUpdateVersion;
  } else {
    _availableUpdateVersion.value = null;
    await prefs.remove('available_update_version');
  }
  // Un proceso nuevo significa que la app se cerró por completo: no restaurar
  // el último tema ni reanudar automáticamente el audio de la sesión anterior.
  await _clearSavedPlayback();
  // Persistencia global: sigue registrando la posición mientras la app permanece viva.
  _sharedPositionSubscription ??= _sharedChatAudioPlayer.onPositionChanged.listen((position) {
    unawaited(_saveSharedPlaybackPosition(position: position));
    _sharedPlayerTick.value++;
    // Refresca el contador de la notificación como máximo una vez por segundo.
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastPlaybackNotificationUpdateMs >= 1000) {
      _lastPlaybackNotificationUpdateMs = now;
      unawaited(_updatePlaybackNotification());
    }
  });
  _sharedChatAudioPlayer.onPlayerStateChanged.listen((_) {
    unawaited(_updatePlaybackNotification());
  });
  _sharedCompletionSubscription ??= _sharedChatAudioPlayer.onPlayerComplete.listen((_) {
    _sharedPlayingMessageId = null;
    _sharedPlayingTopicId = null;
    unawaited(_clearSavedPlayback());
    unawaited(_updatePlaybackNotification());
  });
  _heard = (prefs.getStringList('heard') ?? []).toSet();
  _unheardOverrides = (prefs.getStringList('unheard_overrides') ?? []).toSet();
  await loadLocalIds();
  // Limpia la URL por si se copió con algo extra (/rest/v1/, barra final, espacios)
  final u = Uri.parse(_supabaseUrl.trim());
  final cleanUrl = u.host.isEmpty ? _supabaseUrl.trim() : '${u.scheme}://${u.host}';
  await Supabase.initialize(url: cleanUrl, anonKey: _supabaseKey.trim());
  try {
    await Firebase.initializeApp();
    FirebaseMessaging.onBackgroundMessage(audiochatFirebaseMessagingBackgroundHandler);
    _firebaseReady = true;
    _fcmTokenSubscription ??= FirebaseMessaging.instance.onTokenRefresh.listen(
      (token) => unawaited(_registerDeviceToken(token)),
      onError: (Object e) => debugPrint('Audiochat: error renovando token FCM: $e'),
    );
  } catch (e) {
    // Firebase es complementario: no debe impedir abrir el chat si falta configuración.
    debugPrint('Audiochat: Firebase no está disponible: $e');
  }
  await loadOutbox(); // mensajes que quedaron sin enviar
  unawaited(flushOutbox());
  loadReceipts(); // avisos de visto/escuchado pendientes
  unawaited(flushReceipts());
  await notifier.initialize(
    const InitializationSettings(
      android: AndroidInitializationSettings('@mipmap/ic_launcher'),
    ),
    onDidReceiveNotificationResponse: (response) {
      if (response.actionId?.startsWith('player_') == true) {
        unawaited(_handlePlayerNotificationAction(response.actionId!));
        return;
      }
      final topicId = response.payload?.trim();
      if (topicId != null && topicId.isNotEmpty) {
        _pendingNotificationTopicId = topicId;
      }
    },
  );
  // Cancelar el aviso anterior solo después de inicializar el plugin.
  // Un fallo de notificaciones no debe impedir que Audiochat llegue a su pantalla.
  try {
    await notifier.cancel(_playerNotificationId);
  } catch (e) {
    debugPrint('Audiochat: no se pudo limpiar la notificación anterior: $e');
  }
  // Recupera también el toque de una notificación local que abrió la app en frío.
  final localLaunch = await notifier.getNotificationAppLaunchDetails();
  final localPayload = localLaunch?.notificationResponse?.payload?.trim();
  if (localLaunch?.didNotificationLaunchApp == true &&
      localPayload != null && localPayload.isNotEmpty) {
    _pendingNotificationTopicId = localPayload;
  }
  final androidNotifications = notifier.resolvePlatformSpecificImplementation<
      AndroidFlutterLocalNotificationsPlugin>();
  await androidNotifications?.requestNotificationsPermission();
  await androidNotifications?.createNotificationChannel(
    const AndroidNotificationChannel(
      'mensajes',
      'Mensajes',
      description: 'Avisos de mensajes y audios nuevos',
      importance: Importance.high,
    ),
  );
  // Canales nuevos sin tono fijado: Android permite seleccionar sonidos del sistema.
  await androidNotifications?.createNotificationChannel(const AndroidNotificationChannel(
    'audiochat_important_v4', 'MUY IMPORTANTE', description: 'Mensajes marcados expresamente como muy importantes', importance: Importance.max));
  await androidNotifications?.createNotificationChannel(const AndroidNotificationChannel(
    'audiochat_topic_important_v4', 'Importante', description: 'Avisos del tema Importante', importance: Importance.max));
  await androidNotifications?.createNotificationChannel(const AndroidNotificationChannel(
    'audiochat_buzzer_v4', 'Zumbador', description: 'Avisos urgentes para entrar en un tema', importance: Importance.max));
  await androidNotifications?.createNotificationChannel(const AndroidNotificationChannel(
    'audiochat_player', 'Reproductor de audio', description: 'Controles del audio en reproducción', importance: Importance.low));
  if (_firebaseReady) {
    FirebaseMessaging.onMessageOpenedApp.listen((message) {
      final topicId = message.data['topic_id']?.toString().trim();
      if (topicId != null && topicId.isNotEmpty) {
        _pendingNotificationTopicId = topicId;
      }
    });
    // Recupera el toque FCM si Android inició la aplicación desde cero.
    final initialMessage = await FirebaseMessaging.instance.getInitialMessage();
    final initialTopicId = initialMessage?.data['topic_id']?.toString().trim();
    if (initialTopicId != null && initialTopicId.isNotEmpty) {
      _pendingNotificationTopicId = initialTopicId;
    }
    FirebaseMessaging.onMessage.listen((message) {
      final data = message.data;
      final alertType = data['alert_type'];
      if (alertType == 'message_moved') {
        final moved = Map<String, dynamic>.from(data);
        if (moved['topic_id']?.toString() == openTopicId) moved['suppress_new_notification'] = 'true';
        unawaited(_applyMovedMessageNotification(notifier, prefs, moved));
        return;
      }
      final topicId = data['topic_id']?.toString() ?? '';
      // Con la app en primer plano, silencia únicamente el tema que el usuario
      // está leyendo. Los avisos de otros temas siguen llegando normalmente.
      if (topicId.isNotEmpty &&
          topicId != openTopicId &&
          (alertType == 'buzz' || alertType == 'important' || alertType == 'topic_important')) {
        unawaited(showSpecialAlert(
          alertType: alertType!,
          alertId: data['alert_id'] ?? '${topicId}_$alertType',
          topicId: topicId,
          title: data['notification_title'] ??
              (alertType == 'buzz' ? '‼️ ZUMBADOR' : '❗ MUY IMPORTANTE'),
          body: data['notification_body'] ??
              (alertType == 'buzz' ? 'Te están llamando a este tema' : 'Mensaje muy importante'),
        ));
      }
    });
    try {
      await FirebaseMessaging.instance.requestPermission(
        alert: true, badge: true, sound: true,
      );
    } catch (e) {
      debugPrint('Audiochat: no se pudo solicitar permiso FCM: $e');
    }
    unawaited(registerCurrentDeviceForPush());
  }
  runApp(const App());
}

class App extends StatefulWidget {
  const App({super.key});
  @override
  State<App> createState() => _AppState();
}

class _AppState extends State<App> with WidgetsBindingObserver {
  bool get logged => room.isNotEmpty && myName.isNotEmpty && sb.auth.currentSession != null;
  void refresh() => setState(() {});

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // Al volver a la app se intenta enviar lo que quedó pendiente
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appInForeground = state == AppLifecycleState.resumed;
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(_saveSharedPlaybackPosition(force: true));
    }
    if (state == AppLifecycleState.paused && _sharedPlayingMessageId != null) {
      unawaited(_updatePlaybackNotification());
    }
    if (state == AppLifecycleState.resumed) {
      flushOutbox();
      flushReceipts();
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: uiTick,
      builder: (context, _, __) => MaterialApp(
        title: 'Audios',
        scaffoldMessengerKey: messengerKey,
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          colorScheme: ColorScheme.fromSeed(
            seedColor: kSeed,
            brightness: Brightness.dark,
          ),
          fontFamily: prefs.getString('ui_font'),
          scaffoldBackgroundColor: uiColor('ui_bg', kBgDark),
          appBarTheme: AppBarTheme(
            backgroundColor: uiColor('ui_header', kBarDark),
            foregroundColor: Colors.white,
            scrolledUnderElevation: 0,
          ),
          useMaterial3: true,
        ),
        home: NotificationToneSetupGate(
          child: logged
              ? HomeScreen(key: ValueKey('$room|$deviceId'), onLogout: refresh)
              : SetupScreen(onDone: refresh),
        ),
      ),
    );
  }
}

// Desde Ajustes se puede cambiar cualquier tono sin repetir el asistente inicial.
Future<void> showNotificationToneSettings(BuildContext context) async {
  final entries = <(String, String, String)>[
    ('normal', 'Mensajes normales', 'Avisos de mensajes y audios.'),
    ('buzz', 'Zumbador', 'Llamadas desde un tema.'),
    ('topic_important', 'Importante', 'Avisos del tema Importante.'),
    ('important', 'MUY IMPORTANTE', 'Mensajes marcados como muy importantes.'),
  ];
  await showDialog<void>(context: context, builder: (dialogContext) => AlertDialog(
    title: const Text('Tonos de notificación'),
    content: Column(mainAxisSize: MainAxisSize.min, children: [
      for (final entry in entries) ListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(entry.$2), subtitle: Text(entry.$3),
        trailing: const Icon(Icons.chevron_right),
        onTap: () async {
          Navigator.pop(dialogContext);
          try { await _openSystemNotificationChannel(_notificationToneChannels[entry.$1]!.$1); }
          catch (e) { if (context.mounted) snack(context, 'No se pudieron abrir los tonos de Android: $e'); }
        },
      ),
    ]),
    actions: [TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('Cerrar'))],
  ));
}

// Configuración inicial obligatoria de tonos del sistema Android.
Future<void> showNotificationToneSetup(BuildContext context, {bool force = false}) async {
  if (!force && prefs.getBool('notification_tones_configured') == true) return;
  final opened = <String>{};
  final entries = <(String, String, String)>[
    ('normal', 'Mensajes normales', 'Avisos agrupados de mensajes y audios nuevos.'),
    ('buzz', 'Zumbador', 'Cuando tu amigo pulsa el zumbador para llamarte a un tema.'),
    ('topic_important', 'Importante', 'Avisos del tema especial llamado Importante.'),
    ('important', 'MUY IMPORTANTE', 'Mensajes marcados expresamente como MUY IMPORTANTES.'),
  ];
  await showDialog<void>(context: context, barrierDismissible: false,
    builder: (dialogContext) => StatefulBuilder(builder: (context, refresh) => AlertDialog(
      title: const Text('Configura tus tonos'),
      content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
        const Text('Elige un sonido del teléfono para cada tipo de aviso. Pulsa “Elegir tono”, cambia el sonido en los ajustes de Android y vuelve a Audiochat. La elección se guarda solo en este móvil.'),
        const SizedBox(height: 12),
        for (final entry in entries) ListTile(
          contentPadding: EdgeInsets.zero,
          leading: Icon(opened.contains(entry.$1) ? Icons.check_circle : Icons.notifications, color: opened.contains(entry.$1) ? Colors.green : null),
          title: Text(entry.$2), subtitle: Text(entry.$3),
          trailing: TextButton(onPressed: () async {
            try { await _openSystemNotificationChannel(_notificationToneChannels[entry.$1]!.$1); refresh(() => opened.add(entry.$1)); }
            catch (e) { if (context.mounted) snack(context, 'No se pudieron abrir los tonos de Android: $e'); }
          }, child: const Text('Elegir tono')),
        ),
      ])),
      actions: [FilledButton(onPressed: opened.length == entries.length ? () async {
        await prefs.setBool('notification_tones_configured', true);
        if (dialogContext.mounted) Navigator.pop(dialogContext);
      } : null, child: const Text('Guardar y continuar'))],
    )),
  );
}
class NotificationToneSetupGate extends StatefulWidget {
  final Widget child;
  const NotificationToneSetupGate({super.key, required this.child});
  @override State<NotificationToneSetupGate> createState() => _NotificationToneSetupGateState();
}
class _NotificationToneSetupGateState extends State<NotificationToneSetupGate> {
  bool _shown = false;
  @override void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_shown && prefs.getBool('notification_tones_configured') != true) {
      _shown = true;
      WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) showNotificationToneSetup(context); });
    }
  }
  @override Widget build(BuildContext context) => widget.child;
}

// ───────────────────────── Pantalla de entrada ─────────────────────────

class SetupScreen extends StatefulWidget {
  final VoidCallback onDone;
  const SetupScreen({super.key, required this.onDone});
  @override
  State<SetupScreen> createState() => _SetupScreenState();
}

class _SetupScreenState extends State<SetupScreen> {
  final emailC = TextEditingController();
  final passwordC = TextEditingController();
  final nameC = TextEditingController(text: myName);
  bool creating = true;
  bool busy = false;
  bool importing = false;
  bool obscurePassword = true;

  Future<void> _enter() async {
    final email = emailC.text.trim().toLowerCase();
    final password = passwordC.text;
    final name = nameC.text.trim();
    if (!RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(email)) {
      snack(context, 'Introduce un correo electrónico válido');
      return;
    }
    if (password.length < 8) {
      snack(context, 'La contraseña debe tener al menos 8 caracteres');
      return;
    }
    if (creating && name.isEmpty) {
      snack(context, 'Elige el nombre que aparecerá en el chat');
      return;
    }
    setState(() => busy = true);
    try {
      if (creating) {
        final created = await sb.functions.invoke('create-account', body: {
          'room': _fixedRoomCode,
          'device_id': deviceId,
          'email': email,
          'password': password,
          'participant_name': name,
        });
        if (created.status < 200 || created.status >= 300) {
          if (created.status == 409) {
            throw Exception('Ese correo ya tiene una cuenta. Cambia a «Iniciar sesión» para recuperar tu puesto.');
          }
          throw Exception('No se pudo crear la cuenta. Este móvil debe ser uno de los dos ya vinculados.');
        }
      }
      final auth = await sb.auth.signInWithPassword(email: email, password: password);
      if (auth.user == null || auth.session == null) {
        throw Exception('No se pudo iniciar sesión. Comprueba el correo y la contraseña.');
      }
      final displayName = creating
          ? name
          : (auth.user!.userMetadata?['display_name']?.toString() ??
              prefs.getString('name') ?? email.split('@').first);
      final claim = await sb.functions.invoke('register-device', body: {
        'room': _fixedRoomCode,
        'device_id': deviceId,
        'participant_name': displayName,
        'action': 'claim',
      });
      if (claim.status < 200 || claim.status >= 300) {
        await sb.auth.signOut();
        throw Exception('Esta cuenta no corresponde a uno de los dos participantes autorizados.');
      }
      await sb.auth.updateUser(UserAttributes(data: {'display_name': displayName}));
      await prefs.setString('room', _fixedRoomCode);
      await prefs.setString('name', displayName);
      await loadMessageCache(_fixedRoomCode);
      unawaited(registerCurrentDeviceForPush());
      widget.onDone();
    } catch (e) {
      if (mounted) snack(context, 'No se pudo acceder a Audiochat: ' + e.toString().replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _import() async {
    setState(() => importing = true);
    try {
      if (await importBackup()) {
        if (mounted) {
          setState(() => nameC.text = prefs.getString('name') ?? myName);
          snack(context, 'Copia importada. Ahora inicia sesión con el correo y la contraseña de tu cuenta para recuperar el acceso al chat.');
        }
      }
    } catch (e) {
      if (mounted) snack(context, 'No se pudo importar: $e');
    } finally {
      if (mounted) setState(() => importing = false);
    }
  }

  @override
  void dispose() {
    emailC.dispose();
    passwordC.dispose();
    nameC.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(Icons.graphic_eq, size: 72),
                  const SizedBox(height: 12),
                  Text('Audiochat privado',
                      style: Theme.of(context).textTheme.headlineSmall),
                  const SizedBox(height: 8),
                  Text(
                    'Solo pueden acceder las dos cuentas vinculadas a esta sala.',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 24),
                  if (creating) ...[
                    TextField(
                      controller: nameC,
                      textCapitalization: TextCapitalization.words,
                      decoration: const InputDecoration(
                        labelText: 'Tu nombre visible',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 14),
                  ],
                  TextField(
                    controller: emailC,
                    keyboardType: TextInputType.emailAddress,
                    autofillHints: const [AutofillHints.email],
                    autocorrect: false,
                    decoration: const InputDecoration(
                      labelText: 'Correo electrónico',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 14),
                  TextField(
                    controller: passwordC,
                    obscureText: obscurePassword,
                    autofillHints: [creating ? AutofillHints.newPassword : AutofillHints.password],
                    decoration: InputDecoration(
                      labelText: 'Contraseña',
                      helperText: 'Mínimo 8 caracteres',
                      border: const OutlineInputBorder(),
                      suffixIcon: IconButton(
                        onPressed: () => setState(() => obscurePassword = !obscurePassword),
                        icon: Icon(obscurePassword ? Icons.visibility : Icons.visibility_off),
                      ),
                    ),
                  ),
                  const SizedBox(height: 20),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      onPressed: busy ? null : _enter,
                      child: busy
                          ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2))
                          : Text(creating ? 'Crear mi cuenta' : 'Iniciar sesión'),
                    ),
                  ),
                  TextButton(
                    onPressed: busy ? null : () => setState(() => creating = !creating),
                    child: Text(creating
                        ? 'Ya tengo una cuenta · Iniciar sesión'
                        : 'Todavía no tengo cuenta · Crear cuenta'),
                  ),
                  const SizedBox(height: 8),
                  if (importing)
                    const Padding(
                      padding: EdgeInsets.all(8),
                      child: CircularProgressIndicator(),
                    )
                  else
                    TextButton.icon(
                      onPressed: _import,
                      icon: const Icon(Icons.upload_file),
                      label: const Text('Importar copia de seguridad'),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _MiniPlayerBar extends StatelessWidget {
  final List<Map<String, dynamic>> topics;
  const _MiniPlayerBar({required this.topics});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
    valueListenable: _sharedPlayerTick,
    builder: (context, _, __) {
      if (_sharedPlayingMessageId == null) return const SizedBox.shrink();
      final topic = topics.where((t) => '${t['id']}' == _sharedPlayingTopicId);
      final topicName = topic.isEmpty ? 'Audio' : '${topic.first['name']}';
      final player = _sharedChatAudioPlayer;
      return Material(
        color: kBarDark,
        child: SafeArea(top: false, child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 4, 4, 4),
          child: StreamBuilder<Duration>(
            stream: player.onPositionChanged,
            initialData: Duration.zero,
            builder: (context, snap) {
              final position = snap.data ?? Duration.zero;
              return StreamBuilder<Duration>(
                stream: player.onDurationChanged,
                initialData: Duration.zero,
                builder: (context, durationSnap) {
                  final duration = durationSnap.data ?? Duration.zero;
                  return Row(children: [
                const Icon(Icons.graphic_eq, color: kAccent),
                const SizedBox(width: 8),
                Expanded(child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('🎤 $topicName', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
                  Text('${fmt(position.inSeconds)} / ${fmt(duration.inSeconds)}', style: const TextStyle(fontSize: 11, color: Colors.white60)),
                ])),
                IconButton(tooltip: 'Retroceder 10 segundos', visualDensity: VisualDensity.compact, onPressed: () async { final p = await player.getCurrentPosition() ?? Duration.zero; final v = p - const Duration(seconds: 10); await player.seek(v < Duration.zero ? Duration.zero : v); }, icon: const Icon(Icons.replay_10)),
                IconButton(tooltip: player.state == PlayerState.playing ? 'Pausar' : 'Reproducir', visualDensity: VisualDensity.compact, onPressed: () async { if (player.state == PlayerState.playing) { await player.pause(); } else { await player.resume(); } await _updatePlaybackNotification(); }, icon: Icon(player.state == PlayerState.playing ? Icons.pause_circle_filled : Icons.play_circle_fill, color: kAccent, size: 30)),
                IconButton(tooltip: 'Avanzar 10 segundos', visualDensity: VisualDensity.compact, onPressed: () async { final p = await player.getCurrentPosition() ?? Duration.zero; await player.seek(p + const Duration(seconds: 10)); }, icon: const Icon(Icons.forward_10)),
                IconButton(tooltip: 'Cerrar reproductor', visualDensity: VisualDensity.compact, onPressed: () async { await player.stop(); _sharedPlayingMessageId = null; _sharedPlayingTopicId = null; await _clearSavedPlayback(); await _updatePlaybackNotification(); }, icon: const Icon(Icons.close)),
              ]);
                },
              );
            },
          ),
        )),
      );
    },
  );
}

// Indicador rojo parpadeante de actualización pendiente.
class _BlinkingUpdateAlert extends StatefulWidget {
  const _BlinkingUpdateAlert({super.key});
  @override
  State<_BlinkingUpdateAlert> createState() => _BlinkingUpdateAlertState();
}

class _BlinkingUpdateAlertState extends State<_BlinkingUpdateAlert>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 650),
    lowerBound: 0.25,
    upperBound: 1,
  )..repeat(reverse: true);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
    opacity: _controller,
    child: Container(
      width: 21,
      height: 21,
      alignment: Alignment.center,
      decoration: const BoxDecoration(color: Colors.red, shape: BoxShape.circle),
      child: const Text('!', style: TextStyle(
        color: Colors.white, fontWeight: FontWeight.w900, fontSize: 15, height: 1,
      )),
    ),
  );
}

Widget _updateAlertLeading(IconData icon) => ValueListenableBuilder<int?>(
  valueListenable: _availableUpdateVersion,
  builder: (context, version, _) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Icon(icon),
      if (version != null) ...[
        const SizedBox(width: 7),
        const _BlinkingUpdateAlert(),
      ],
    ],
  ),
);

// ───────────────────────── Lista de temas ─────────────────────────

const _suggestions = [
  ('🏛️', 'Política'),
  ('🎮', 'Gaming'),
  ('🎵', 'Música'),
  ('😂', 'Memes'),
  ('⚽', 'Deportes'),
  ('💬', 'Otros'),
];

class HomeScreen extends StatefulWidget {
  final VoidCallback onLogout;
  const HomeScreen({super.key, required this.onLogout});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  List<Map<String, dynamic>> topics = [];
  List<Map<String, dynamic>> messages = [];
  final seen = <String>{};
  bool firstLoad = true;
  bool topicsLoaded = false; // ya llegaron los temas
  bool timedOut = false; // sin conexión: no esperar más de unos segundos
  final int retention = _defaultRetention; // días fijos en el servidor
  bool cleaning = false;
  StreamSubscription? subT, subM, subR;
  Timer? cleanTimer;
  Timer? _mediaSyncTimer;
  bool _mediaSyncRunning = false;
  bool _initialMediaRestoreStarted = false;
  bool restoringCloud = false;
  int restoreTotal = 0;
  int restoreDone = 0;
  int restoreFailed = 0;
  final _promptedReq = <String>{}; // peticiones ya mostradas en esta sesión
  final _fulfilling = <String>{};
  bool _reqBusy = false;
  bool _reqDirty = false;
  bool _seededImportant = false;
  final _impSeen = <String>{}; // mensajes importantes ya avisados
  Timer? remindTimer;
  List<String> _localTopicOrder = [];
  Timer? _automaticUpdateTimer;
  bool _autoResumeNavigationAttempted = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _localTopicOrder = prefs.getStringList('topic_order_$room') ?? <String>[];
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _checkForUpdatesAutomatically();
    });
    _automaticUpdateTimer = Timer.periodic(const Duration(hours: 8), (_) {
      if (mounted) _checkForUpdatesAutomatically();
    });
    _mediaSyncTimer = Timer.periodic(const Duration(seconds: 30), (_) => _syncAllMedia());
    subT = sb
        .from('topics')
        .stream(primaryKey: ['id'])
        .eq('room', room)
        .order('created_at', ascending: true)
        .listen((d) {
      if (mounted) {
        setState(() {
          topics = sorted(d);
          topicsLoaded = true;
        });
        _openPendingNotificationTopic();
        _ensureImportant();
        unawaited(_syncAllMedia());
      }
    });
    // Si no hay conexión, no se queda cargando para siempre
    Timer(const Duration(seconds: 7), () {
      if (mounted && !_ready) setState(() => timedOut = true);
    });
    subM = sb
        .from('messages')
        .stream(primaryKey: ['id'])
        .eq('room', room)
        .order('created_at', ascending: true)
        .listen(_onMessages);
    subR = sb
        .from('audio_requests')
        .stream(primaryKey: ['id'])
        .eq('room', room)
        .listen((rows) {
      requestsNotifier.value = rows;
      _processRequests();
    }, onError: (_) {
      // La tabla de peticiones aún no existe: la app funciona igual sin ella
    });
    cleanTimer = Timer.periodic(const Duration(hours: 3), (_) => _maybeCleanup());
    remindTimer = Timer.periodic(const Duration(minutes: 30), (_) => _remindImportant());
  }

  // Abre el tema exacto al que pertenecía la notificación pulsada.
  void _openPendingNotificationTopic() {
    final notificationTarget = _pendingNotificationTopicId;
    final isPlaybackResume = notificationTarget == null || notificationTarget.isEmpty;
    if (!mounted || !topicsLoaded || (isPlaybackResume && _autoResumeNavigationAttempted)) return;
    final targetId = isPlaybackResume
        ? prefs.getString(_savedPlaybackTopicKey)
        : notificationTarget;
    if (targetId == null || targetId.isEmpty) return;
    final matches = topics.where((t) => '${t['id']}' == targetId);
    if (matches.isEmpty) {
      // El tema puede llegar en una actualización posterior; conserva el destino.
      return;
    }
    if (isPlaybackResume) {
      _autoResumeNavigationAttempted = true;
    } else {
      _pendingNotificationTopicId = null;
      _autoResumeNavigationAttempted = true;
    }
    final topic = Map<String, dynamic>.from(matches.first);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        _pendingNotificationTopicId ??= targetId;
        return;
      }
      Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => ChatScreen(topic: topic)),
      ).then((result) {
        if (!mounted) return;
        if (result is String) _forgetTopic(result);
        setState(() {});
      });
    });
  }

  // ── Tema Importante ──

  /// Crea el tema "Importante" si aún no existe (el mismo id en los dos móviles).
  Future<void> _ensureImportant() async {
    if (_seededImportant || !topicsLoaded) return;
    if (topics.any(isImportantTopic)) {
      _seededImportant = true;
      return;
    }
    _seededImportant = true;
    try {
      await sb.from('topics').upsert(
        {
          'id': importantTopicId(room),
          'room': room,
          'name': 'Importante',
          'emoji': '❗',
        },
        onConflict: 'id',
        ignoreDuplicates: true,
      );
    } catch (_) {
      _seededImportant = false;
    }
  }

  /// Aviso si llevas mucho sin escuchar el tema Importante (como máximo cada 6 h).
  void _remindImportant() {
    final imp = topics.where(isImportantTopic).toList();
    if (imp.isEmpty) return;
    final msgs = messages.where((m) => m['topic_id'] == imp.first['id']).toList();
    final (level, text) = topicAlert(imp.first, msgs);
    if (level < 2) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - (prefs.getInt('imp_remind') ?? 0) < 6 * 3600000) return;
    prefs.setInt('imp_remind', now);
    unawaited(showSpecialAlert(
      alertType: 'topic_important',
      alertId: 'important-reminder-$now',
      topicId: '${imp.first['id']}',
      title: '❗ MUY IMPORTANTE · Tema Importante',
      body: text,
    ));
  }

  // ── Peticiones de audios entre los dos móviles ──

  Future<void> _processRequests() async {
    if (!mounted) return;
    if (_reqBusy || firstLoad) {
      _reqDirty = true;
      return;
    }
    _reqBusy = true;
    try {
      do {
        _reqDirty = false;
        final rows = sorted(requestsNotifier.value);
        // 1) Peticiones que me hace mi amigo
        for (final r in rows) {
          if (!mounted) return;
          final rid = r['id'] as String;
          if (isMineRequest(r)) continue;
          if (r['status'] == 'pending' && !_promptedReq.contains(rid)) {
            _promptedReq.add(rid);
            if (await _askSend(r)) {
              await _fulfill(r);
            } else {
              await sb.from('audio_requests').update({
                'status': 'declined',
                'updated_at': DateTime.now().toUtc().toIso8601String(),
              }).eq('id', rid);
            }
          } else if (r['status'] == 'accepted' &&
              !_fulfilling.contains(rid) &&
              !_promptedReq.contains(rid)) {
            // Había aceptado y la app se cerró a medias: se reanuda sola
            _promptedReq.add(rid);
            await _fulfill(r);
          }
        }
        // 2) Respuestas a las peticiones que hice yo
        final seen = (prefs.getStringList('req_seen') ?? []).toSet();
        for (final r in rows) {
          if (!mounted) return;
          final rid = r['id'] as String;
          if (!isMineRequest(r) || seen.contains(rid)) continue;
          final st = r['status'];
          if (st != 'declined' && st != 'done') continue;
          seen.add(rid);
          await prefs.setStringList('req_seen', seen.toList());
          await _showAnswer(r);
        }
      } while (_reqDirty && mounted);
    } catch (_) {
    } finally {
      _reqBusy = false;
    }
  }

  Future<bool> _askSend(Map<String, dynamic> r) async {
    final n = _idList(r['message_ids']).length;
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        title: Text('${r['requester_name']} te pide audios'),
        content: Text(
          'Quiere que le vuelvas a enviar $n audio${n == 1 ? '' : 's'} que ya no '
          'están en el servidor. Se subirán en su mismo sitio del chat y estarán '
          '$_reuploadDays días para que los descargue.',
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Rechazar')),
          FilledButton(
              onPressed: () => Navigator.pop(c, true), child: const Text('Enviar')),
        ],
      ),
    );
    return ok == true;
  }

  Future<void> _fulfill(Map<String, dynamic> r) async {
    final rid = r['id'] as String;
    _fulfilling.add(rid);
    try {
      if (r['status'] == 'pending') {
        await sb.from('audio_requests').update({
          'status': 'accepted',
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        }).eq('id', rid);
      }
      if (mounted) snack(context, 'Subiendo audios para ${r['requester_name']}…');
      final unavailable = <String>[];
      var sent = 0;
      for (final mid in _idList(r['message_ids'])) {
        final found = messages.where((m) => m['id'] == mid);
        if (found.isEmpty) {
          unavailable.add(mid); // el mensaje ya no existe
          continue;
        }
        final m = found.first;
        if (m['audio_url'] != null) {
          sent++; // ya estaba en el servidor
          continue;
        }
        final f = await localFile(mid);
        if (!localIds.contains(mid) || !await f.exists()) {
          unavailable.add(mid); // yo tampoco lo tengo
          continue;
        }
        final path =
            '${m['topic_id']}/re_${DateTime.now().microsecondsSinceEpoch}_$mid.m4a';
        await sb.storage.from('audios').upload(
              path,
              f,
              fileOptions: const FileOptions(contentType: 'audio/mp4'),
            );
        final url = sb.storage.from('audios').getPublicUrl(path);
        final upd = {
          'audio_url': url,
          'reuploaded_at': DateTime.now().toUtc().toIso8601String(),
          'size_bytes': await f.length(),
        };
        try {
          await sb.from('messages').update(upd).eq('id', mid);
        } on PostgrestException catch (e) {
          if (!e.message.contains('size_bytes')) rethrow;
          await sb.from('messages').update(Map.of(upd)..remove('size_bytes')).eq('id', mid);
        }
        sent++;
      }
      await sb.from('audio_requests').update({
        'status': 'done',
        'unavailable_ids': unavailable,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', rid);
      if (mounted) {
        snack(context,
            'Enviados $sent audio${sent == 1 ? '' : 's'}${unavailable.isEmpty ? '' : ' · ${unavailable.length} no los tenías'}');
      }
    } catch (e) {
      if (mounted) {
        snack(context, 'No se pudieron subir los audios (¿ejecutaste el SQL nuevo?): $e');
      }
    } finally {
      _fulfilling.remove(rid);
    }
  }

  Future<void> _showAnswer(Map<String, dynamic> r) async {
    if (!mounted) return;
    if (r['status'] == 'declined') {
      await showDialog<void>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('Petición cancelada'),
          content: const Text(
              'Tu amigo ha cancelado la subida de los audios que le pediste.'),
          actions: [
            FilledButton(
                onPressed: () => Navigator.pop(c), child: const Text('Vale')),
          ],
        ),
      );
      return;
    }
    final total = _idList(r['message_ids']).length;
    final bad = _idList(r['unavailable_ids']).length;
    if (bad == 0) {
      snack(context,
          'Tu amigo te ha reenviado $total audio${total == 1 ? '' : 's'}. Se están descargando…');
    } else {
      await showDialog<void>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('Algunos audios no se pudieron recuperar'),
          content: Text(
            bad == total
                ? 'Tu amigo tampoco tiene guardados esos audios, así que no se pueden recuperar.'
                : 'Se reenviaron ${total - bad} de $total. Tu amigo no tenía los otros $bad guardados.',
          ),
          actions: [
            FilledButton(
                onPressed: () => Navigator.pop(c), child: const Text('Vale')),
          ],
        ),
      );
    }
  }

  void _onMessages(List<Map<String, dynamic>> raw) {
    if (!mounted) return;
    final initialRestore = firstLoad && _restoreMessagesCapped;
    final data = mergeMessageCache(raw);
    if (initialRestore) {
      final selected = data.where((m) =>
          m['_local_cache_only'] != true &&
          (m['kind'] == 'text' || m['kind'] == 'audio')).toList();
      final audioRows = selected.where((m) =>
          m['kind'] == 'audio' &&
          (localIds.contains(m['id']) || m['audio_url'] != null)).toList();
      final alreadyLocal = audioRows.where((m) => localIds.contains(m['id'])).length;
      final restorableTexts = selected.where((m) =>
          m['kind'] == 'text' && m['body'] != null).length;
      _initialRestoreAudioPending
        ..clear()
        ..addAll(audioRows
            .where((m) => !localIds.contains(m['id']))
            .map((m) => m['id'].toString()));
      _messageRestoreProgress.value = {
        'done': restorableTexts + alreadyLocal,
        'total': restorableTexts + audioRows.length,
        'failed': 0,
      };
    }
    unawaited(() async {
      final cached = await persistMessageCache(data);
      if (cached) {
        if (_restoreMessagesCapped) _initialMessageCacheSaved = true;
        await ackDownloadedMessages(_restoreMessagesCapped
            ? _latestRestoreMessagesPerKind(raw) : raw);
        if (_restoreMessagesCapped) {
          await _completeInitialMessageRestoreIfReady();
        }
      }
    }());
    if (!firstLoad) {
      final newByTopic = <String, int>{};
      for (final m in data.where((m) =>
          !seen.contains(m['id']) &&
          !_wasNotifiedByPush(m['id'].toString()))) {
        if ((!_firebaseReady || _appInForeground) &&
            !isMineMessage(m) &&
            m['topic_id'] != openTopicId &&
            m['important'] != true &&
            !topics.any((t) => t['id'] == m['topic_id'] && isImportantTopic(t))) {
          final id = '${m['topic_id']}';
          newByTopic[id] = (newByTopic[id] ?? 0) + 1;
        }
      }
      for (final entry in newByTopic.entries) {
        final t = topics.where((t) => t['id'] == entry.key);
        final chatName = t.isEmpty ? 'Chat' : '${t.first['name']}';
        unawaited(notifyTopicSummary(
          chatName,
          topicId: entry.key,
          topicName: chatName,
          addedMessages: entry.value,
        ));
      }
    } else if (!prefs.containsKey('heard')) {
      // Primera vez con esta versión: lo que ya había se da por visto
      markHeard(data.map((m) => m['id'] as String));
      prefs.setStringList('heard', _heard.toList());
    }
    // Avisos de mensajes marcados como MUY IMPORTANTES por tu amigo
    if (firstLoad) {
      _impSeen.addAll(data.where((m) =>
        m['important'] == true ||
        topics.any((t) => t['id'] == m['topic_id'] && isImportantTopic(t))
      ).map((m) => m['id'] as String));
    } else {
      for (final m in data) {
        final mid = m['id'] as String;
        final topicRows = topics.where((t) => t['id'] == m['topic_id']);
        final chatName = topicRows.isEmpty ? 'Chat' : '${topicRows.first['name']}';
        final isSpecial = m['important'] == true ||
            (topicRows.isNotEmpty && isImportantTopic(topicRows.first));
        if (isSpecial &&
            !isMineMessage(m) &&
            !_impSeen.contains(mid) &&
            !_wasNotifiedByPush(mid)) {
          _impSeen.add(mid);
          if ((!_firebaseReady || _appInForeground) && m['topic_id'] != openTopicId) {
            final preview = m['kind'] == 'audio'
                ? '🎤 Ha enviado un mensaje de voz'
                : '${m['sender_name']}: ${m['body'] ?? 'Mensaje muy importante'}';
            unawaited(showSpecialAlert(
              alertType: (topicRows.isNotEmpty && isImportantTopic(topicRows.first))
                  ? 'topic_important'
                  : 'important',
              alertId: mid,
              topicId: '${m['topic_id']}',
              title: '❗ MUY IMPORTANTE · $chatName',
              body: preview,
            ));
          }
        }
      }
    }
    seen.addAll(data.map((m) => m['id'] as String));
    final wasFirst = firstLoad;
    firstLoad = false;
    if (wasFirst) Future.microtask(_remindImportant);
    setState(() => messages = data);
    for (final m in data) {
      if (m['kind'] == 'audio' && m['audio_url'] != null) {
        enqueueDownload(m); // en una instalación nueva, solo el 40 % más reciente por volumen
      }
    }
    _maybeCleanup();
    _processRequests();
  }

  Future<void> _syncAllMedia() async {
    if (_mediaSyncRunning || room.isEmpty || topics.isEmpty) return;
    // Mostrar el progreso de restauración solo durante la restauración inicial
    // de una instalación nueva. Un reinicio normal del proceso no es una
    // reinstalación y no debe anunciar que reconstruye todos los archivos.
    final isInitialRestore = _restoreMediaCapped;
    _initialMediaRestoreStarted = true;
    _mediaSyncRunning = true;
    if (isInitialRestore && mounted) {
      setState(() {
        restoringCloud = true;
        restoreDone = 0;
        restoreTotal = 0;
        restoreFailed = 0;
      });
    }
    try {
      final allItems = <Map<String, dynamic>>[];
      final allEvents = <Map<String, dynamic>>[];
      var inventorySucceeded = true;
      final seenKey = 'media_events_seen_$room';
      final seen = (prefs.getStringList(seenKey) ?? <String>[]).toSet();

      // Primero se obtiene el inventario completo; después se descargan los
      // archivos, para que la barra de progreso tenga un total real.
      for (final topic in topics) {
        if (!mounted) break;
        try {
          final result = await mediaService.list(room, deviceId, '${topic['id']}');
          mediaUsedBytes.value = (result['used_bytes'] as num?)?.toInt() ?? mediaUsedBytes.value;
          mediaQuotaBytes.value = (result['quota_bytes'] as num?)?.toInt() ?? mediaQuotaBytes.value;
          allItems.addAll(((result['items'] as List?) ?? const [])
              .map((e) => Map<String, dynamic>.from(e as Map)));
          allEvents.addAll(((result['events'] as List?) ?? const [])
              .map((e) => Map<String, dynamic>.from(e as Map)));
        } catch (e) {
          inventorySucceeded = false;
          debugPrint('Audiochat multimedia: inventario pendiente: $e');
        }
      }
      final availableItems = allItems.where((item) =>
          item['remote_deleted_at'] == null).toList();
      final restoreItems = _restoreMediaCapped
          ? _latestTwentyPercentPerKind(availableItems)
          : (_mediaRestoreCutoff == null
              ? availableItems
              : availableItems.where((item) {
                  final created = DateTime.tryParse('${item['created_at']}');
                  return created != null && !created.isBefore(_mediaRestoreCutoff!);
                }).toList());
      if (isInitialRestore && mounted) {
        setState(() => restoreTotal = restoreItems.length);
      }
      var allRestoreDownloadsSucceeded = true;
      var failedRestoreDownloads = 0;
      for (final item in restoreItems) {
        try {
          await mediaService.downloadAndAcknowledge(
            item: item, room: room, deviceId: deviceId,
          );
          final local = await mediaService.localFile(
            '${item['id']}', '${item['mime_type']}',
          );
          if (!await local.exists() || await local.length() <= 0) {
            allRestoreDownloadsSucceeded = false;
            failedRestoreDownloads++;
          }
        } catch (e) {
          allRestoreDownloadsSucceeded = false;
          failedRestoreDownloads++;
          debugPrint('Audiochat multimedia: descarga automática pendiente: $e');
        } finally {
          if (isInitialRestore && mounted) {
            setState(() {
              restoreDone++;
              restoreFailed = failedRestoreDownloads;
            });
          }
        }
      }
      for (final event in allEvents) {
        final eventId = '${event['id']}';
        if (!seen.add(eventId)) continue;
        if (event['event_type'] == 'storage_warning') {
          toast('Aviso: el almacenamiento multimedia se acerca al 90 %.');
        } else if (event['event_type'] == 'cleanup_completed' ||
            event['event_type'] == 'manual_cleanup_completed') {
          toast('Limpieza multimedia realizada. Las copias locales se conservan.');
        } else if (event['event_type'] == 'uploads_paused') {
          toast('Almacenamiento multimedia lleno: las nuevas subidas están pausadas.');
        }
      }
      if (_restoreMediaCapped && inventorySucceeded && allRestoreDownloadsSucceeded) {
        _restoredMediaIds = restoreItems.map((item) => '${item['id']}').toSet();
        await prefs.setStringList('cloud_media_restore_ids_$room', _restoredMediaIds.toList());
        _restoreMediaCapped = false;
        await prefs.setBool('cloud_media_restore_done_$room', true);
      }
      final recent = seen.toList();
      await prefs.setStringList(seenKey,
          recent.length > 200 ? recent.sublist(recent.length - 200) : recent);
    } finally {
      _mediaSyncRunning = false;
      if (isInitialRestore && mounted) setState(() => restoringCloud = false);
    }
  }

  Future<void> _maybeCleanup() async {
    // La retención la ejecuta el servidor, que comprueba las descargas de
    // ambos móviles y protege el 40 % más reciente antes de borrar copias.
    return;
  }

  Future<void> _checkForUpdatesAutomatically() async {
    if (!mounted || room.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final last = prefs.getInt('last_auto_update_check') ?? 0;
    if (now - last < const Duration(hours: 6).inMilliseconds) return;
    await prefs.setInt('last_auto_update_check', now);
    await checkUpdate(context, silent: true);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _checkForUpdatesAutomatically();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _automaticUpdateTimer?.cancel();
    cleanTimer?.cancel();
    _mediaSyncTimer?.cancel();
    remindTimer?.cancel();
    subT?.cancel();
    subM?.cancel();
    subR?.cancel();
    super.dispose();
  }

  void _forgetTopic(String id) {
    topics.removeWhere((t) => t['id'] == id);
    messages.removeWhere((m) => m['topic_id'] == id);
  }

  Future<void> _deleteTopic(Map<String, dynamic> t, List<Map<String, dynamic>> msgs) async {
    if (isImportantTopic(t)) {
      snack(context, 'El tema Importante no se puede borrar');
      return;
    }
    final ok = await confirm(
      context,
      'Borrar tema',
      '¿Borrar "${t['name']}" con sus ${msgs.length} mensajes, para los dos? '
          'No se puede deshacer.',
    );
    if (!ok) return;
    try {
      await deleteTopic(t['id'] as String, msgs);
      if (mounted) setState(() => _forgetTopic(t['id'] as String));
    } catch (e) {
      if (mounted) snack(context, 'No se pudo borrar el tema: $e');
    }
  }

  Future<void> _newTopic() async {
    final nameC = TextEditingController();
    final emojiC = TextEditingController(text: '💬');
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Nuevo tema'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameC,
                autofocus: true,
                decoration: const InputDecoration(labelText: 'Nombre (ej. Gaming)'),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: emojiC,
                decoration: const InputDecoration(labelText: 'Emoji'),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                children: [
                  for (final s in _suggestions)
                    ActionChip(
                      label: Text('${s.$1} ${s.$2}'),
                      onPressed: () {
                        nameC.text = s.$2;
                        emojiC.text = s.$1;
                      },
                    ),
                ],
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Cancelar')),
          FilledButton(
              onPressed: () => Navigator.pop(c, true), child: const Text('Crear')),
        ],
      ),
    );
    if (ok != true || nameC.text.trim().isEmpty) return;
    try {
      await sb.from('topics').insert({
        'room': room,
        'name': nameC.text.trim(),
        'emoji': emojiC.text.trim().isEmpty ? '💬' : emojiC.text.trim(),
      });
    } catch (e) {
      if (mounted) snack(context, 'No se pudo crear el tema: $e');
    }
  }

  bool get _ready => (topicsLoaded && !firstLoad) || timedOut;

  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 350),
      child: _ready ? _home(context) : const _Splash(),
    );
  }

  Widget _home(BuildContext context) {
    // El tema Importante siempre va el primero
    final importantTopics = topics.where(isImportantTopic).toList();
    final normalTopics = topics.where((t) => !isImportantTopic(t)).toList()
      ..sort((a, b) {
        final ai = _localTopicOrder.indexOf('${a['id']}');
        final bi = _localTopicOrder.indexOf('${b['id']}');
        final av = ai < 0 ? 1 << 30 : ai;
        final bv = bi < 0 ? 1 << 30 : bi;
        return av.compareTo(bv);
      });
    final shown = [...importantTopics, ...normalTopics];
    void reorderTopics(int oldIndex, int newIndex) {
      final fixed = importantTopics.length;
      if (oldIndex < fixed || newIndex < fixed) return;
      if (newIndex > oldIndex) newIndex--;
      final reordered = List<Map<String, dynamic>>.of(normalTopics);
      final moved = reordered.removeAt(oldIndex - fixed);
      reordered.insert(newIndex - fixed, moved);
      _localTopicOrder = reordered.map((t) => '${t['id']}').toList();
      prefs.setStringList('topic_order_$room', _localTopicOrder);
      setState(() {});
    }
    return Scaffold(
      key: const ValueKey('home'),
      appBar: AppBar(
        title: const Text('Temas'),
        actions: [
          IconButton(
            tooltip: 'Ajustes',
            icon: ValueListenableBuilder<int?>(
              valueListenable: _availableUpdateVersion,
              builder: (context, version, _) => Stack(
                clipBehavior: Clip.none,
                children: [
                  const Icon(Icons.settings),
                  if (version != null)
                    const Positioned(right: -7, top: -7, child: _BlinkingUpdateAlert()),
                ],
              ),
            ),
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(
                  builder: (_) => SettingsScreen(
                    onRefresh: widget.onLogout,
                    messages: messages,
                    retention: retention,
                  )),
            ).then((_) {
              if (mounted) setState(() {});
            }),
          ),
        ],
      ),
      body: Column(
        children: [
          _MiniPlayerBar(topics: topics),
          ValueListenableBuilder<Map<String, int>>(
            valueListenable: _messageRestoreProgress,
            builder: (context, progress, _) {
              final total = progress['total'] ?? 0;
              final done = progress['done'] ?? 0;
              final failed = progress['failed'] ?? 0;
              if (total == 0 || (done >= total && failed == 0)) {
                return const SizedBox.shrink();
              }
              return Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    LinearProgressIndicator(
                      value: total == 0 ? null : (done / total).clamp(0.0, 1.0),
                      minHeight: 5,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    const SizedBox(height: 5),
                    Text(
                      failed > 0
                          ? 'Restaurando mensajes y audios: $done de $total · $failed pendientes'
                          : 'Restaurando mensajes y audios: $done de $total',
                      style: const TextStyle(fontSize: 11, color: Colors.white70),
                    ),
                  ],
                ),
              );
            },
          ),
          if (restoringCloud || restoreFailed > 0)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  LinearProgressIndicator(
                    value: restoreTotal == 0 ? null : (restoreDone / restoreTotal).clamp(0.0, 1.0),
                    minHeight: 5,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  const SizedBox(height: 5),
                  Text(
                    restoreTotal == 0
                        ? 'Reconstruyendo el historial multimedia desde la nube…'
                        : (restoreFailed > 0
                            ? 'Restaurando fotos, vídeos y documentos: $restoreDone de $restoreTotal · $restoreFailed pendientes'
                            : 'Restaurando fotos, vídeos y documentos: $restoreDone de $restoreTotal'),
                    style: const TextStyle(fontSize: 11, color: Colors.white70),
                  ),
                ],
              ),
            ),
          Expanded(child: topics.isEmpty
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(32),
                child: Text(
                  'Aún no hay temas.\nCrea el primero con el botón de abajo.',
                  textAlign: TextAlign.center,
                ),
              ),
            )
          : ReorderableListView.builder(
              buildDefaultDragHandles: false,
              itemCount: shown.length,
              onReorder: reorderTopics,
              itemBuilder: (c, i) {
                final t = shown[i];
                final id = t['id'] as String;
                final msgs = messages.where((m) => m['topic_id'] == id).toList();
                final unread = msgs
                    .where((m) => !isMineMessage(m) && !isHeard(m['id'] as String))
                    .length;
                final last = msgs.isEmpty ? null : msgs.last;
                final preview = last == null
                    ? 'Sin mensajes todavía'
                    : '${isMineMessage(last) ? 'Tú' : last['sender_name']}: '
                        '${last['kind'] == 'audio' ? '🎤 Audio' : last['body'] ?? ''}';
                final (level, alertText) = topicAlert(t, msgs);
                final avatar = CircleAvatar(
                  child: Text('${t['emoji']}', style: const TextStyle(fontSize: 20)),
                );
                return Blink(
                  key: ValueKey('topic_${id}'),
                  active: level >= 2,
                  builder: (context, bt) => Container(
                    color: Color.lerp(
                        Colors.transparent, Colors.redAccent.withValues(alpha: 0.38), bt),
                    child: ListTile(
                      leading: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (i >= importantTopics.length)
                            ReorderableDelayedDragStartListener(
                              index: i,
                              child: const Padding(
                                padding: EdgeInsets.only(right: 5),
                                child: Icon(Icons.drag_handle, color: Colors.white54),
                              ),
                            ),
                          level >= 1
                              ? Badge(
                                  label: const Text('!'),
                                  backgroundColor: Colors.redAccent,
                                  child: avatar,
                                )
                              : avatar,
                        ],
                      ),
                      title: Text(
                        '${t['name']}',
                        style: level >= 1
                            ? const TextStyle(fontWeight: FontWeight.bold)
                            : null,
                      ),
                      subtitle: level >= 1
                          ? Text(alertText,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(color: Colors.redAccent))
                          : Text(preview, maxLines: 1, overflow: TextOverflow.ellipsis),
                      trailing: unread > 0
                          ? Badge(
                              label: Text('$unread'),
                              backgroundColor: level >= 1 ? Colors.redAccent : kAccent)
                          : null,
                      onLongPress: () => _deleteTopic(t, msgs),
                      onTap: () => Navigator.push(
                        context,
                        MaterialPageRoute(builder: (_) => ChatScreen(topic: t)),
                      ).then((r) {
                        if (!mounted) return;
                        setState(() {
                          if (r is String) _forgetTopic(r); // se borró dentro del chat
                        });
                      }),
                    ),
                  ),
                );
              },
            )),
          ],
        ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _newTopic,
        icon: const Icon(Icons.add),
        label: const Text('Nuevo tema'),
      ),
    );
  }
}

// ───────────────────────── Ajustes ─────────────────────────

class SettingsScreen extends StatefulWidget {
  final VoidCallback onRefresh;
  final List<Map<String, dynamic>> messages;
  final int retention;
  const SettingsScreen({
    super.key,
    required this.onRefresh,
    required this.messages,
    required this.retention,
  });
  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  int localCount = 0;
  int localBytes = 0;
  int localMediaCount = 0;
  int localMediaBytes = 0;
  bool busy = false;
  String busyText = '';

  @override
  void initState() {
    super.initState();
    _loadLocal();
  }

  Future<void> _loadLocal() async {
    final d = await audioDir();
    var n = 0, b = 0;
    for (final f in d.listSync().whereType<File>()) {
      if (f.path.endsWith('.m4a')) {
        n++;
        b += f.lengthSync();
      }
    }
    final mediaStats = await mediaService.localStorageStats();
    if (mounted) {
      setState(() {
        localCount = n;
        localBytes = b;
        localMediaCount = mediaStats['count'] ?? 0;
        localMediaBytes = mediaStats['bytes'] ?? 0;
      });
    }
  }

  Widget _storageSection() {
    final remoteRows = widget.messages.where((m) =>
        m['remote_deleted_at'] == null &&
        ((m['kind'] == 'audio' && m['audio_url'] != null) ||
         (m['kind'] == 'text' && m['body'] != null))).toList();
    final used = remoteRows.fold<int>(0, (total, message) {
      if (message['kind'] == 'audio') return total + audioBytes(message);
      return total + utf8.encode(message['body']?.toString() ?? '').length;
    });
    final mainRatio = (used / _storageLimit).clamp(0.0, 1.0).toDouble();
    final left = max(0, _storageLimit - used);

    return Container(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: kBarDark.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.storage_outlined, color: kAccent),
              SizedBox(width: 9),
              Text('Almacenamiento', style: TextStyle(
                fontSize: 16, fontWeight: FontWeight.bold,
              )),
            ],
          ),
          const SizedBox(height: 16),
          const Text('Supabase principal',
              style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          Text(
            'Contenido remoto estimado (textos y audios): ${fmtBytes(used)} de 1 GB · quedan ${fmtBytes(left)}',
            style: const TextStyle(fontSize: 12, color: Colors.white70),
          ),
          const SizedBox(height: 7),
          LinearProgressIndicator(
            value: mainRatio,
            minHeight: 8,
            borderRadius: BorderRadius.circular(5),
            color: mainRatio > 0.85 ? Colors.redAccent : kAccent,
          ),
          const SizedBox(height: 5),
          Text(
            'Textos y audios: retención de 20 días y limpieza al alcanzar el 90 %, empezando por lo más antiguo y conservando al menos el 40 % de la cuota. Solo se elimina el contenido remoto cuando ambos móviles confirman que lo guardan; las copias locales nunca se borran. Al reinstalar: 40 % más reciente de textos por cantidad y de audios por volumen; 20 % de fotos, vídeos y documentos por volumen de cada tipo.',
            style: const TextStyle(fontSize: 11, color: Colors.white54),
          ),
          if (storageDeleteBlocked)
            const Padding(
              padding: EdgeInsets.only(top: 4),
              child: Text(
                'Falta el permiso de borrado en Supabase (ejecuta el SQL de actualización).',
                style: TextStyle(fontSize: 11, color: Colors.orangeAccent),
              ),
            ),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 14),
            child: Divider(height: 1, color: Colors.white12),
          ),
          const Text('Fotos, vídeos y documentos · proyecto multimedia',
              style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          ValueListenableBuilder<int>(
            valueListenable: mediaUsedBytes,
            builder: (context, mediaUsed, _) {
              final quota = mediaQuotaBytes.value;
              final ratio = (mediaUsed / max(1, quota))
                  .clamp(0.0, 1.0).toDouble();
              final free = max(0, quota - mediaUsed);
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${fmtBytes(mediaUsed)} de ${fmtBytes(quota)} · quedan ${fmtBytes(free)}',
                    style: const TextStyle(fontSize: 12, color: Colors.white70),
                  ),
                  const SizedBox(height: 7),
                  LinearProgressIndicator(
                    value: ratio,
                    minHeight: 8,
                    borderRadius: BorderRadius.circular(5),
                    color: ratio >= 0.9 ? Colors.redAccent : kAccent,
                  ),
                  const SizedBox(height: 5),
                  const Text(
                    'Al 90 % se limpia aproximadamente el 50 % más antiguo, protegiendo siempre el 30 % más reciente. Las copias locales nunca se borran. Tras reinstalar, se restaura como máximo el 20 % más reciente de cada tipo.',
                    style: TextStyle(fontSize: 11, color: Colors.white54),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }

  void _showChangelog() {
    const versions = <(String, List<String>)>[
      ('v81 · En preparación', [
        'Título de compilación: Audiochat v81: correcciones del reproductor, avisos de actualización y transcripción de audios.',
        'Corregir el botón Pausar/Reproducir de la notificación de Android y dejar únicamente ese control; eliminar avanzar y retroceder 10 segundos.',
        'Al cerrar completamente Audiochat y abrirlo de nuevo, entrar en la pantalla principal sin restaurar el chat ni reanudar el audio de la sesión anterior. Mantener el reproductor al pasar a segundo plano.',
        'Mostrar una exclamación roja parpadeante junto al engranaje de Ajustes y junto a Buscar actualización mientras haya una nueva versión con APK disponible; retirar los avisos cuando la versión instalada esté al día.',
        'Añadir transcripción de notas de voz con Whisper Tiny multilingüe incluido dentro del APK; extraerlo automáticamente al iniciar, sin descarga de modelo ni Internet. Mostrar el texto debajo del audio, permitir desplegarlo u ocultarlo y guardar la transcripción localmente para no repetir el reconocimiento.',
        'Guardar automáticamente las fotos y vídeos recibidos también en la galería del móvil, en los álbumes Pictures/Audiochat y Movies/Audiochat, además de conservar la copia privada que usa la aplicación. Al actualizar, publicar también los archivos que ya estaban descargados localmente.'
      ]),
      ('v80 · En preparación', [
        'Título de compilación: Audiochat v80: avisos al mover audios, emojis y reproductor.',
        'Mover audios entre temas y avisar al destinatario en el tema nuevo; retirar el aviso del tema anterior.',
        'Al mover un audio ya escuchado, informar del cambio sin volver a marcarlo como no escuchado. Si estaba pendiente, conservar ese estado.',
        'Panel de emojis estilo WhatsApp: insertar varios emojis seguidos y volver al teclado con la X.',
        'Mini reproductor en la lista de temas con pausa, avance y retroceso de 10 segundos y botón para cerrarlo.',
        'Controles de reproducción en la notificación de Android y contador de tiempo transcurrido/duración total en los tres reproductores.',
        'Historial acumulado de novedades en Ajustes. Esta versión aún debe compilarse, integrarse y publicarse para aparecer como actualización.',
      ]),
      ('v79', [
        'Título de compilación: Audiochat v79: mejoras de audio y organización de temas.',
        'Marcar audios recibidos como NO ESCUCHADO en este móvil, sin cambiar el recibo del otro participante.',
        'Etiqueta roja NO ESCUCHADO para localizar fácilmente los audios pendientes.',
        'Guardar audio, tema y posición para reanudar después de cerrar completamente la aplicación; abrir al reiniciar el tema que contiene el audio pendiente.',
        'Mover mensajes entre temas, incluidos fotos, vídeos y documentos, conservando sus archivos y copias locales.',
        'Responder a fotos, vídeos y documentos deslizando sobre ellos.',
        'Botón de emojis junto al botón de adjuntar archivos e inserción en la posición del cursor.',
      ]),
      ('v78', [
        'Título de compilación: Mejoras de uso en los chats: mensajes, audio, temas y multimedia.',
        'Copiar mensajes propios y recibidos y editar mensajes propios.',
        'Reordenar los temas localmente a gusto de cada dispositivo.',
        'Seguir escuchando un audio al salir de la pantalla del tema.',
        'Mejoras en la comprobación de actualizaciones.',
        'Avisos cuando un archivo supera el tamaño permitido.',
        'Capturar y enviar fotos con la cámara y enviar documentos.',
        'Ampliar el servicio multimedia y su estructura para admitir documentos.',
      ]),
      ('v77', [
        'Título de compilación: Añadir limpieza manual de archivos en la nube.',
        'Añadir en Ajustes una opción para borrar fotos y vídeos de la nube con dos confirmaciones.',
        'Conservar las copias descargadas en los dos móviles y la cola local de archivos pendientes.',
        'Mantener los mensajes en el chat aunque se eliminen las copias remotas.',
      ]),
      ('v76', [
        'Título de compilación: Silenciar avisos del tema abierto mientras Audiochat está en primer plano.',
        'No notificar los mensajes del mismo tema que el usuario tiene abierto.',
        'Mantener las notificaciones de los demás temas y seguir recibiendo avisos cuando la aplicación está en segundo plano.',
      ]),
      ('v75', [
        'Título de compilación: Añadir multimedia y corregir publicación de la v75.',
        'Añadir envío de fotos y vídeos mediante un servicio multimedia separado.',
        'Descargar automáticamente los archivos y conservar una copia local en cada móvil; abrir primero la copia local.',
        'Incorporar visor de fotos, reproductor de vídeo y medición separada del almacenamiento multimedia.',
        'Limpiar la nube al alcanzar el 90 % después del aviso; eliminar archivos antiguos hasta liberar aproximadamente la mitad del espacio utilizado.',
        'La limpieza automática solo borra archivos confirmados como descargados en ambos móviles; nunca borra las copias locales.',
      ]),
      ('v74', [
        'Título de compilación: Evitar notificaciones duplicadas al abrir Audiochat.',
        'Guardar los identificadores de mensajes ya notificados por FCM en segundo plano.',
        'Evitar que la sincronización de Supabase vuelva a notificar esos mismos mensajes al abrir o reanudar la aplicación.',
      ]),
      ('v72', [
        'Título de compilación: Agrupar notificaciones normales por tema.',
        'Agrupar mensajes normales en una notificación resumen por tema con contador acumulado.',
        'Mantener separados los avisos especiales Zumbador, Importante y MUY IMPORTANTE.',
      ]),
      ('v70', [
        'Título de compilación: Configurar tonos de notificación desde Android.',
        'Permitir elegir los tonos desde los ajustes de canales de notificación de Android.',
        'Mostrar un asistente inicial para configurar Mensajes normales, Zumbador, Importante y MUY IMPORTANTE.',
        'Añadir acceso desde Ajustes para cambiar los tonos posteriormente y respetar la selección guardada por Android.',
      ]),
      ('v67', [
        'Título de compilación: Fix sound playback for all special notifications.',
        'Corregir la reproducción de sonido de las notificaciones especiales usando mensajes FCM de datos y notificaciones locales.',
        'Mantener los avisos normales en su flujo habitual y evitar cambios en la navegación de las notificaciones.',
      ]),
      ('v65', [
        'Título de compilación: Give each urgent notification its own sound.',
        'Separar los sonidos de Zumbador, Tema Importante y mensajes MUY IMPORTANTES.',
        'Generar tonos distintos para cada tipo de aviso y distinguir los mensajes prioritarios del tema Importante.',
      ]),
      ('v63', [
        'Título de compilación: Fix sounds for urgent notifications.',
        'Corregir canales Android de alertas urgentes que podían quedarse silenciosos por la configuración inmutable de canales antiguos.',
        'Crear canales versionados nuevos para recuperar los tonos de Zumbador e Importante sin alterar el canal normal.',
      ]),
      ('v61', [
        'Título de compilación: Fix notification taps to open the matching chat.',
        'Corregir la navegación al pulsar una notificación para abrir el tema correspondiente, en lugar de quedarse en la pantalla principal.',
      ]),
      ('v60', [
        'Título de compilación: Restore reliable Android push delivery in background.',
        'Recuperar la entrega fiable de notificaciones cuando Android mantiene la aplicación en segundo plano o cerrada.',
        'Conservar los datos del tema, tipo e identificador para dirigir el aviso al chat correcto.',
        'Evitar que el handler de segundo plano cree una segunda notificación si Android ya ha mostrado la de FCM.',
      ]),
      ('v58', [
        'Título de compilación: Add buzzer and exclusive very-important notifications.',
        'Añadir el botón Zumbador en la barra superior del tema.',
        'Incorporar avisos independientes para Zumbador y MUY IMPORTANTE, con canales y tonos propios.',
        'Hacer que el tema Importante utilice siempre su aviso prioritario.',
        'Permitir marcar como muy importante un mensaje ya enviado y probar los avisos desde el probador web.',
      ]),
      ('v55', [
        'Título de compilación: Keep audio progress at 100% after playback.',
        'Corregir la barra de progreso del audio para que permanezca al 100 % cuando termina la reproducción.',
        'Al volver a reproducir, reiniciar el audio desde el principio.',
      ]),
      ('v53', [
        'Título de compilación: Fix audio playback and summarize notifications by topic.',
        'Corregir la reproducción de audios propios reiniciando el reproductor antes de cargar otra fuente y usando la URL remota como alternativa si falla la copia local.',
        'Mostrar en gris el progreso de audios no escuchados y usar el color del tema al escucharlos o reproducirlos.',
        'Agrupar las notificaciones por tema con un contador de mensajes nuevos y limpiar el contador al entrar en el tema.',
      ]),
      ('v50', [
        'Título de compilación: Fix tester audio recording with click toggle.',
        'Simplificar la grabación del probador web: un toque para iniciar y otro para detener y enviar.',
        'Evitar inicios duplicados y detener el micrófono correctamente al terminar o si ocurre un error.',
      ]),
      ('v48', [
        'Título de compilación: Add WhatsApp-style voice recording controls.',
        'Mejorar las notas de voz al estilo WhatsApp: pausar y reanudar la grabación.',
        'Mostrar una preescucha al detener, con opciones para escuchar, descartar o enviar.',
        'Enviar la grabación como un único mensaje de audio.',
      ]),
      ('v46', [
        'Título de compilación: Add protected reset and per-topic notification grouping.',
        'Añadir la opción protegida Borrar todos los datos en Ajustes, con dos confirmaciones.',
        'Restringir el borrado completo al dispositivo autorizado y limpiar también los datos locales del dispositivo que lo ejecuta.',
        'Agrupar las notificaciones por tema en Android y añadir la función segura de reinicio de datos en el servidor.',
      ]),
      ('v39', [
        'Título de compilación: Show chat name and message type in notifications.',
        'Mostrar el nombre del tema en el título de las notificaciones.',
        'Incluir remitente y vista previa en mensajes de texto e identificar claramente los mensajes de voz.',
        'Marcar visualmente los mensajes importantes y evitar avisos duplicados en primer plano.',
      ]),
      ('v37', [
        'Título de compilación: Integrar notificaciones push Firebase y corregir versión de APK de prueba.',
        'Incorporar Firebase Cloud Messaging para enviar notificaciones push a los móviles.',
        'Registrar y renovar los tokens de cada dispositivo y gestionar el registro al entrar o salir de una sala.',
        'Añadir el envío seguro de avisos desde Supabase mediante funciones de servidor.',
        'Corregir la versión de la APK de prueba para que el sistema de actualizaciones pueda identificarla.',
      ]),
      ('v22', [
        'Título de compilación: Responder deslizando un mensaje y tics de enviado/visto/escuchado.',
        'Permitir responder a un mensaje deslizando sobre él.',
        'Mostrar indicadores de estado del mensaje: enviado, visto y escuchado.',
      ]),
      ('v21', [
        'Título de compilación: Probador web: simula al amigo enviando textos y audios.',
        'Crear un probador web para simular al otro participante y enviar mensajes de texto y audios durante las pruebas.',
      ]),
      ('v20', [
        'Título de compilación: Bandeja de salida: los mensajes no se pierden al enviar sin internet.',
        'Añadir una bandeja de salida para conservar los mensajes cuando no hay conexión.',
        'Reintentar el envío al recuperar internet para evitar que los mensajes se pierdan.',
      ]),
      ('v19', [
        'Título de compilación: Update pubspec.yaml.',
        'Ajuste de pubspec.yaml para el paquete Flutter. El título de esa compilación no documenta una función nueva concreta.',
      ]),
      ('v15', [
        'Título de compilación: Tema Importante con avisos parpadeantes, mensajes muy importantes y botón al primer audio sin escuchar.',
        'Añadir el tema Importante con avisos visuales destacados.',
        'Permitir marcar mensajes como MUY IMPORTANTES y añadir acceso rápido al primer audio no escuchado.',
      ]),
      ('v14', [
        'Título de compilación: Apariencia personalizable (cabecera, fondo, letra, burbujas), confirmación al cambiar código y pantalla de carga.',
        'Personalizar cabecera, fondo, tamaño de letra y aspecto de las burbujas.',
        'Pedir confirmación al cambiar el código de sala y añadir una pantalla de carga.',
      ]),
      ('v13', [
        'Título de compilación: Tamaño en cada mensaje, audios del mismo ancho, 20 días fijos y keepalive diario.',
        'Mostrar el tamaño en cada mensaje y mantener los controles de audio con un ancho uniforme.',
        'Fijar la retención de audios en 20 días y añadir una comprobación diaria para mantener Supabase activo.',
      ]),
      ('v12', [
        'Título de compilación: Tema morado oscuro, fondo por chat (local) y recuperar audios caducados pidiéndolos al otro móvil.',
        'Añadir el tema morado oscuro y permitir un fondo local distinto por conversación.',
        'Permitir recuperar un audio caducado solicitando una copia al otro móvil.',
      ]),
      ('v11', [
        'Título de compilación: Arreglar build: desactivar lint vital (se rompe en file_selector_android).',
        'Corregir un fallo de compilación provocado por la comprobación lint de file_selector_android para volver a generar la APK.',
      ]),
      ('v8', [
        'Título de compilación: Grabar audios en calidad de voz (mono, 48 kbps) para que pesen menos.',
        'Reducir el tamaño de las notas de voz usando audio mono a 48 kbps, manteniendo calidad adecuada para voz.',
      ]),
      ('v7', [
        'Título de compilación: Borrar mensajes (selección múltiple, todos) y temas enteros.',
        'Permitir seleccionar y borrar varios mensajes, borrar todos los mensajes y eliminar temas completos.',
      ]),
      ('v6', [
        'Título de compilación: Chat tipo WhatsApp, orden correcto, no escuchados, botón de actualizar y firma fija.',
        'Mejorar la interfaz del chat al estilo WhatsApp y corregir el orden de los mensajes.',
        'Añadir indicadores de mensajes no escuchados y el botón para buscar actualizaciones.',
        'Estabilizar la firma de la APK para permitir instalar actualizaciones sin desinstalar la aplicación.',
      ]),
      ('v5', [
        'Título de compilación: Limpiar la URL de Supabase (quita rutas sobrantes).',
        'Corregir la dirección de conexión de Supabase para evitar rutas sobrantes y errores de conexión.',
      ]),
      ('v4', [
        'Primera versión publicada de Audiochat.',
        'Crear la aplicación Flutter de chat por temas con notas de voz y conexión a Supabase.',
        'Añadir el primer workflow de GitHub Actions para compilar la APK.',
        'Corregir el primer problema de compilación relacionado con la dependencia record_linux.',
      ]),
    ];
    showDialog<void>(context: context, builder: (c) => AlertDialog(
      title: const Text('Novedades de Audiochat'),
      content: SizedBox(width: double.maxFinite, child: ListView(shrinkWrap: true, children: [
        const Text('Historial de versiones publicadas, contrastado con los títulos de las compilaciones de GitHub Actions. Las pruebas repetidas y compilaciones fallidas que nunca se publicaron no aparecen como versiones instalables.', style: TextStyle(fontSize: 12, color: Colors.white70)),
        const SizedBox(height: 12),
        for (final version in versions) ...[
          Text(version.$1, style: const TextStyle(fontWeight: FontWeight.bold, color: kAccent)),
          const SizedBox(height: 6),
          for (final item in version.$2) Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [const Text('•  '), Expanded(child: Text(item))]),
          ),
          const Divider(),
        ],
      ])),
      actions: [TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cerrar'))],
    ));
  }

  Future<void> _export() async {
    setState(() {
      busy = true;
      busyText = 'Preparando la copia de seguridad… puede tardar un poco';
    });
    try {
      final tmp = await getTemporaryDirectory();
      final now = DateTime.now();
      final stamp = '${now.year}${p2(now.month)}${p2(now.day)}_${p2(now.hour)}${p2(now.minute)}';
      final zipPath = '${tmp.path}/audiochat_copia_$stamp.zip';
      final metaFile = File('${tmp.path}/data.json');
      await metaFile.writeAsString(jsonEncode({
        'version': 2,
        'room': room,
        'name': myName,
        'heard': _heard.toList(),
        'exported_at': now.toIso8601String(),
      }));
      final dir = await audioDir();
      final files = dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.m4a'))
          .toList();
      final enc = ZipFileEncoder();
      enc.create(zipPath);
      await enc.addFile(metaFile, 'data.json');
      for (final f in files) {
        await enc.addFile(f, 'audios/${f.uri.pathSegments.last}');
      }
      await enc.close();
      await SharePlus.instance.share(ShareParams(
        files: [XFile(zipPath)],
        text: 'Copia de seguridad de AudioChat',
      ));
    } catch (e) {
      if (mounted) snack(context, 'No se pudo exportar: $e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _import() async {
    setState(() {
      busy = true;
      busyText = 'Importando la copia de seguridad…';
    });
    try {
      final ok = await importBackup();
      if (ok) {
        widget.onRefresh();
        await _loadLocal();
        if (mounted) snack(context, 'Copia importada');
      }
    } catch (e) {
      if (mounted) snack(context, 'No se pudo importar: $e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _clearRemoteAudios() async {
    final online = widget.messages
        .where((m) => m['kind'] == 'audio' && m['audio_url'] != null)
        .toList();
    final first = await confirm(
      context,
      '¿Borrar audios de la nube?',
      'Se eliminarán únicamente las copias de los audios guardadas en Supabase. '
          'Los mensajes permanecerán en los chats para las dos personas. '
          'Cada móvil podrá seguir reproduciendo los audios que ya tenga descargados localmente. '
          'Si un audio no está guardado en un móvil, ese móvil ya no podrá descargarlo después. '
          '\n\nEsta operación no se puede deshacer.',
      yes: 'Continuar',
      no: 'Cancelar',
    );
    if (!first || !mounted) return;
    final controller = TextEditingController();
    final typed = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Confirmar borrado de audios'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Escribe exactamente: BORRAR AUDIOS DE LA NUBE'),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              autofocus: true,
              decoration: const InputDecoration(
                hintText: 'BORRAR AUDIOS DE LA NUBE',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(dialogContext, controller.text.trim()),
            child: const Text('Sí, borrar audios'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (typed == null || !mounted) return;
    if (typed != 'BORRAR AUDIOS DE LA NUBE') {
      snack(context, 'El texto no coincide. No se ha borrado nada.');
      return;
    }
    setState(() {
      busy = true;
      busyText = 'Borrando audios de la nube…';
    });
    try {
      final paths = online
          .map((m) => (m['audio_url'] as String).split('/audios/').last)
          .toSet()
          .toList();
      for (var i = 0; i < paths.length; i += 100) {
        final batch = paths.sublist(i, min(i + 100, paths.length));
        await sb.storage.from('audios').remove(batch);
      }
      final ids = online.map((m) => m['id'] as String).toList();
      for (var i = 0; i < ids.length; i += 50) {
        await sb.from('messages').update({'audio_url': null})
            .inFilter('id', ids.sublist(i, min(i + 50, ids.length)));
      }
      storageDeleteBlocked = false;
      widget.onRefresh();
      if (mounted) snack(
        context,
        'Borrado completado: ${paths.length} audios de la nube. '
        'Los mensajes y las copias locales se conservan.',
      );
    } catch (e) {
      storageDeleteBlocked = true;
      if (mounted) snack(context, 'No se pudieron borrar los audios: $e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _clearRemoteMedia() async {
    final first = await confirm(
      context,
      '¿Borrar fotos y vídeos?',
      'Se eliminarán de la nube todas las fotos y vídeos de esta sala. '
          'Las copias guardadas en ESTE móvil y en el otro móvil no se borrarán. '
          'Las fotos y vídeos pendientes de subir también se conservarán en la cola local. '
          'Los mensajes seguirán apareciendo en el chat, pero sus archivos remotos ya no estarán disponibles. '
          '\n\nEsta operación no se puede deshacer.',
      yes: 'Continuar',
      no: 'Cancelar',
    );
    if (!first || !mounted) return;

    final controller = TextEditingController();
    final typed = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Confirmar borrado de multimedia'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Para confirmar definitivamente, escribe exactamente: BORRAR FOTOS Y VÍDEOS'),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              autofocus: true,
              decoration: const InputDecoration(
                hintText: 'BORRAR FOTOS Y VÍDEOS',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(dialogContext, controller.text.trim()),
            child: const Text('Sí, borrar fotos y vídeos'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (typed == null || !mounted) return;
    if (typed != 'BORRAR FOTOS Y VÍDEOS') {
      snack(context, 'El texto no coincide. No se ha borrado nada.');
      return;
    }

    setState(() {
      busy = true;
      busyText = 'Borrando fotos y vídeos de la nube…';
    });
    try {
      final result = await mediaService.deleteAllRemote(room, deviceId);
      final used = (result['used_bytes'] as num?)?.toInt();
      if (used != null) mediaUsedBytes.value = used;
      widget.onRefresh();
      if (mounted) {
        snack(
          context,
          'Borrado completado: ${result['deleted_files'] ?? 0} archivos · '
          '${fmtBytes((result['freed_bytes'] as num?)?.toInt() ?? 0)} liberados. '
          'Las copias de los móviles se conservan.',
        );
      }
    } catch (e) {
      if (mounted) snack(context, 'No se pudieron borrar las fotos y vídeos: $e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _resetEverything() async {
    final first = await confirm(
      context,
      '¿Borrar todos los datos?',
      'Se eliminarán los mensajes, temas y archivos guardados en las dos nubes. Ningún archivo descargado ni ningún otro dato guardado en ESTE móvil se borrará. Los demás móviles también conservarán sus propias copias locales.\n\nEsta operación no se puede deshacer.',
      yes: 'Continuar',
      no: 'Cancelar',
    );
    if (!first || !mounted) return;

    final controller = TextEditingController();
    final typed = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('¿Estás seguro, seguro?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Para confirmar definitivamente, escribe exactamente: BORRAR TODO'),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              autofocus: true,
              textCapitalization: TextCapitalization.characters,
              decoration: const InputDecoration(
                hintText: 'BORRAR TODO',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(dialogContext, controller.text.trim()),
            child: const Text('Sí, borrar todo'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (typed == null || !mounted) return;
    if (typed != 'BORRAR TODO') {
      snack(context, 'El texto no coincide. No se ha borrado nada.');
      return;
    }

    setState(() {
      busy = true;
      busyText = 'Borrando chats, audios y multimedia de la nube…';
    });
    try {
      // Primero vaciamos la nube multimedia de esta sala. Si falla, no
      // continuamos con el borrado de chats para evitar un reset parcial.
      await mediaService.deleteAllRemote(room, deviceId);
      final response = await sb.functions.invoke(
        'reset-audiochat',
        body: {'device_id': deviceId, 'confirmation': 'BORRAR TODO'},
      );
      final result = response.data;
      if (response.status < 200 || response.status >= 300 ||
          result is! Map || result['success'] != true) {
        throw Exception('El servidor no ha confirmado el borrado completo.');
      }

      // Este botón solo borra datos remotos. No elimina archivos, colas,
      // preferencias ni descargas guardadas en el almacenamiento del móvil.
      // Las copias locales permanecen aunque los mensajes remotos desaparezcan.

      // El registro de notificaciones también se ha limpiado en el servidor.
      // Volvemos a registrar este móvil; los demás se registrarán al abrir la app.
      await registerCurrentDeviceForPush();
      if (mounted) {
        await _loadLocal();
        setState(() {
          busy = false;
          busyText = '';
        });
        snack(context, 'Audiochat está limpio. Ya puedes empezar desde cero.');
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          busy = false;
          busyText = '';
        });
        snack(context, 'No se pudo completar el borrado: $e');
      }
    }
  }

  Future<void> _logout() async {
    final ok = await confirm(
      context,
      '¿Cambiar el código del chat?',
      'Si lo cambias, se perderá el código que tienes ahora y dejarás de ver '
          'este chat hasta que lo vuelvas a escribir. Tus audios guardados en el '
          'móvil no se borran.\n\n¿De verdad quieres cambiarlo?',
      yes: 'Sí',
      no: 'No',
    );
    if (!ok) return;
    if (_firebaseReady && room.isNotEmpty) {
      try {
        await sb.functions.invoke('register-device', body: {
          'room': room,
          'device_id': deviceId,
          'action': 'unregister',
        });
      } catch (e) {
        debugPrint('Audiochat: no se pudo retirar el dispositivo de la sala: $e');
      }
    }
    await prefs.remove('room');
    await prefs.remove('name');
    if (!mounted) return;
    Navigator.popUntil(context, (r) => r.isFirst);
    widget.onRefresh();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Ajustes')),
      body: ListView(
        padding: const EdgeInsets.symmetric(vertical: 8),
        children: [
          if (busy) ...[
            const LinearProgressIndicator(),
            Padding(
              padding: const EdgeInsets.all(12),
              child: Text(busyText),
            ),
          ],
          _storageSection(),
          ListTile(
            leading: const Icon(Icons.phone_android),
            title: const Text('Guardado en este móvil'),
            subtitle: Text(
              '$localCount audios · ${fmtBytes(localBytes)}\n'
              '$localMediaCount fotos y vídeos · ${fmtBytes(localMediaBytes)}',
            ),
          ),
          ListTile(
            leading: const Icon(Icons.file_upload_outlined),
            title: const Text('Exportar copia de seguridad'),
            subtitle: const Text(
                'Crea un .zip con tus audios y lo no escuchado, para guardarlo o cambiar de móvil'),
            enabled: !busy,
            onTap: _export,
          ),
          ListTile(
            leading: const Icon(Icons.file_download_outlined),
            title: const Text('Importar copia de seguridad'),
            subtitle: const Text('Restaura los audios desde un .zip'),
            enabled: !busy,
            onTap: _import,
          ),
          const Divider(height: 32),
          ListTile(
            leading: const Icon(Icons.notifications_active_outlined),
            title: const Text('Tonos de notificación'),
            subtitle: const Text('Cambiar el sonido de cada tipo de aviso'),
            onTap: () => showNotificationToneSettings(context),
          ),
          ListTile(
            leading: const Icon(Icons.palette_outlined),
            title: const Text('Apariencia de la app'),
            subtitle: const Text('Cabecera, fondo, letra y burbujas'),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const AppearanceScreen()),
            ),
          ),
          ListTile(
            leading: _updateAlertLeading(Icons.system_update),
            title: const Text('Buscar actualización'),
            subtitle: Text('Versión $_buildNumber'),
            onTap: () => checkUpdate(context),
          ),
          ListTile(
            leading: const Icon(Icons.new_releases_outlined, color: kAccent),
            title: const Text('Nuevo'),
            subtitle: const Text('Todas las novedades acumuladas de Audiochat'),
            onTap: _showChangelog,
          ),
          ListTile(
            leading: const Icon(Icons.logout),
            title: const Text('Cambiar código / nombre'),
            subtitle: Text('Código actual: $room · Nombre: $myName'),
            onTap: _logout,
          ),
          const Divider(height: 32),
          Container(
            margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            decoration: BoxDecoration(
              color: Colors.red.withValues(alpha: 0.08),
              border: Border.all(color: Colors.redAccent.withValues(alpha: 0.55)),
              borderRadius: BorderRadius.circular(12),
            ),
            child: ListTile(
              leading: const Icon(Icons.delete_sweep, color: Colors.redAccent, size: 28),
              title: const Text(
                'Borrar audios de la nube',
                style: TextStyle(color: Colors.redAccent, fontWeight: FontWeight.bold),
              ),
              subtitle: const Text(
                'Elimina solo las copias remotas. Los mensajes y los audios descargados en cada móvil se conservan. Requiere dos confirmaciones.',
              ),
              enabled: !busy,
              onTap: _clearRemoteAudios,
            ),
          ),
          Container(
            margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            decoration: BoxDecoration(
              color: Colors.red.withValues(alpha: 0.08),
              border: Border.all(color: Colors.redAccent.withValues(alpha: 0.55)),
              borderRadius: BorderRadius.circular(12),
            ),
            child: ListTile(
              leading: const Icon(Icons.delete_sweep, color: Colors.redAccent, size: 28),
              title: const Text(
                'Borrar fotos y vídeos de la nube',
                style: TextStyle(color: Colors.redAccent, fontWeight: FontWeight.bold),
              ),
              subtitle: const Text(
                'Vacía el almacenamiento multimedia remoto. Conserva las copias de ambos móviles y las subidas pendientes. Requiere dos confirmaciones.',
              ),
              enabled: !busy,
              onTap: _clearRemoteMedia,
            ),
          ),
          Container(
            margin: const EdgeInsets.fromLTRB(12, 4, 12, 18),
            decoration: BoxDecoration(
              color: Colors.red.withValues(alpha: 0.10),
              border: Border.all(color: Colors.redAccent.withValues(alpha: 0.65)),
              borderRadius: BorderRadius.circular(12),
            ),
            child: ListTile(
              leading: const Icon(Icons.delete_forever, color: Colors.redAccent, size: 30),
              title: const Text(
                'Borrar todos los datos',
                style: TextStyle(color: Colors.redAccent, fontWeight: FontWeight.bold),
              ),
              subtitle: const Text(
                'Elimina todos los chats y archivos de las dos nubes. Conserva todos los archivos y datos guardados en este móvil y en los demás dispositivos. Requiere dos confirmaciones.',
              ),
              enabled: !busy,
              onTap: _resetEverything,
            ),
          ),
        ],
      ),
    );
  }
}

// ───────────────────────── Apariencia de la app ─────────────────────────

class AppearanceScreen extends StatefulWidget {
  const AppearanceScreen({super.key});
  @override
  State<AppearanceScreen> createState() => _AppearanceScreenState();
}

class _AppearanceScreenState extends State<AppearanceScreen> {
  void _set(String key, Color? c) {
    setUi(key, c);
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final font = prefs.getString('ui_font');
    return Scaffold(
      appBar: AppBar(title: const Text('Apariencia')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
        children: [
          const Padding(
            padding: EdgeInsets.only(top: 8),
            child: Text(
              'Solo cambia en tu móvil. Lo de tu amigo no se toca.',
              style: TextStyle(color: Colors.white70),
            ),
          ),
          sectionLabel('Cabecera (barra de arriba)'),
          swatchRow(_darkSwatches, prefs.getInt('ui_header'),
              (c) => _set('ui_header', c), () => _set('ui_header', null)),
          sectionLabel('Fondo de la pantalla principal'),
          swatchRow(_darkSwatches, prefs.getInt('ui_bg'), (c) => _set('ui_bg', c),
              () => _set('ui_bg', null)),
          sectionLabel('Tipo de letra'),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final f in _fonts)
                ChoiceChip(
                  selected: font == f.$2,
                  label: Text(f.$1, style: TextStyle(fontFamily: f.$2)),
                  onSelected: (_) {
                    if (f.$2 == null) {
                      prefs.remove('ui_font');
                    } else {
                      prefs.setString('ui_font', f.$2!);
                    }
                    uiTick.value++;
                    setState(() {});
                  },
                ),
            ],
          ),
          const Padding(
            padding: EdgeInsets.only(top: 6),
            child: Text(
              'Algunas letras pueden verse igual en ciertos móviles.',
              style: TextStyle(fontSize: 12, color: Colors.white54),
            ),
          ),
          sectionLabel('Mis burbujas (todos los chats)'),
          swatchRow(_bubbleSwatches, prefs.getInt('bub_mine'),
              (c) => _set('bub_mine', c), () => _set('bub_mine', null)),
          sectionLabel('Burbujas de tu amigo (todos los chats)'),
          swatchRow(_bubbleSwatches, prefs.getInt('bub_other'),
              (c) => _set('bub_other', c), () => _set('bub_other', null)),
          const Padding(
            padding: EdgeInsets.only(top: 16),
            child: Text(
              'Dentro de cada chat, en los tres puntos → Personalizar chat, '
              'puedes poner colores distintos solo para ese tema.',
              style: TextStyle(fontSize: 12, color: Colors.white54),
            ),
          ),
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: kChatBg,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Align(
                  alignment: Alignment.centerLeft,
                  child: Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: uiColor('bub_other', kOther),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: const Text('Mensaje de tu amigo'),
                  ),
                ),
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerRight,
                  child: Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: uiColor('bub_mine', kMine),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: const Text('Mi mensaje'),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ───────────────────────── Chat de un tema ─────────────────────────

class ChatScreen extends StatefulWidget {
  final Map<String, dynamic> topic;
  const ChatScreen({super.key, required this.topic});
  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  List<Map<String, dynamic>> msgs = []; // de más antiguo a más nuevo
  List<Map<String, dynamic>> mediaMsgs = [];
  Timer? _mediaTimer;
  bool _mediaLoading = false;
  bool _mediaBusy = false;
  final textC = TextEditingController();
  final _textFocus = FocusNode();
  final rec = AudioRecorder();
  final selected = <String>{}; // ids de mensajes seleccionados para borrar
  final _scroll = ScrollController();
  int? _startOverride; // desde qué mensaje se muestra la lista (null = los últimos 300)
  StreamSubscription? sub;
  Timer? timer;
  bool recording = false;
  bool recordingPaused = false;
  int secs = 0;
  String? previewPath;
  bool previewPlaying = false;
  AudioPlayer? previewPlayer;
  Map<String, dynamic>? replyTo; // mensaje al que se está respondiendo
  bool _buzzSending = false;
  final _keys = <String, GlobalKey>{}; // para saltar a un mensaje concreto
  final _mediaReplyCache = <String, Map<String, dynamic>>{};
  bool _emojiPanelOpen = false;
  String? _hlId; // mensaje resaltado un momento

  String get topicId => widget.topic['id'] as String;

  /// Resumen corto de un mensaje, para la cita de una respuesta.
  String? encodeReplyTarget(Map<String, dynamic>? message) =>
      message?['id'] as String?;

  Future<void> _loadMediaReplyDetails(List<Map<String, dynamic>> messages) async {
    final mediaIds = messages
        .map((m) => m['reply_to']?.toString())
        .whereType<String>()
        .where((id) => !_mediaReplyCache.containsKey(id) &&
            !msgs.any((m) => m['id'] == id) &&
            !mediaMsgs.any((m) => m['id'] == id))
        .toSet();
    for (final id in mediaIds) {
      try {
        final item = await mediaService.getItem(
          room: room, deviceId: deviceId, mediaId: id,
        );
        if (item != null) _mediaReplyCache[id] = item;
      } catch (_) {}
    }
    if (mounted && mediaIds.isNotEmpty) setState(() {});
  }

String quoteText(Map<String, dynamic> m) {
    if (m['_media'] == true) {
      if (m['kind'] == 'photo') return '📷 Foto';
      if (m['kind'] == 'video') return '🎬 Vídeo';
      return '📄 ${m['file_name'] ?? 'Documento'}';
    }
    return m['kind'] == 'audio'
        ? '🎙 Audio · ${fmt(((m['duration_ms'] as num?) ?? 0) ~/ 1000)}'
        : '${m['body'] ?? ''}';
  }

  /// Salta al mensaje original de una respuesta y lo resalta.
  Future<void> _goToMessage(String id) async {
    final idx = msgs.indexWhere((m) => m['id'] == id);
    if (idx < 0) {
      toast('Ese mensaje ya no existe');
      return;
    }
    if (!_keys.containsKey(id) || _keys[id]!.currentContext == null) {
      setState(() => _startOverride = max(0, idx - 2));
      for (var i = 0; i < 4; i++) {
        await Future.delayed(const Duration(milliseconds: 80));
        if (!mounted || !_scroll.hasClients) return;
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    }
    final ctx = _keys[id]?.currentContext;
    if (ctx != null && ctx.mounted) {
      await Scrollable.ensureVisible(ctx,
          alignment: 0.4, duration: const Duration(milliseconds: 250));
    }
    if (!mounted) return;
    setState(() => _hlId = id);
    Future.delayed(const Duration(milliseconds: 1500), () {
      if (mounted && _hlId == id) setState(() => _hlId = null);
    });
  }

  void _onOutbox() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    openTopicId = topicId;
    prefs.remove('notification_count_$topicId');
    unawaited(notifier.cancel(_stableNotificationId(topicId)));
    outboxTick.addListener(_onOutbox);
    unawaited(_refreshMedia());
    _mediaTimer = Timer.periodic(const Duration(seconds: 20), (_) => _refreshMedia());
    sub = sb
        .from('messages')
        .stream(primaryKey: ['id'])
        .eq('topic_id', topicId)
        .order('created_at', ascending: true)
        .listen((d) {
      if (!mounted) return;
      final s = mergeMessageCache(d);
      unawaited(() async {
        final cached = await persistMessageCache(s);
        if (cached) await ackDownloadedMessages(d);
      }());
      // Los textos se dan por vistos al abrir el chat; los audios, al escucharlos
      markHeard(s.where((m) => m['kind'] == 'text').map((m) => m['id'] as String));
      // Avisa al otro de que has visto sus mensajes (y leído sus textos)
      final theirs = s.where((m) => !isMineMessage(m));
      addReceipts(
          theirs.where((m) => m.containsKey('seen_at') && m['seen_at'] == null)
              .map((m) => m['id'] as String),
          'seen_at');
      addReceipts(
          theirs.where((m) => m['kind'] == 'text' && m.containsKey('heard_at') && m['heard_at'] == null)
              .map((m) => m['id'] as String),
          'heard_at');
      setState(() => msgs = s);
      unawaited(_loadMediaReplyDetails(s));
    });
  }

  @override
  void dispose() {
    openTopicId = null;
    _mediaTimer?.cancel();
    outboxTick.removeListener(_onOutbox);
    sub?.cancel();
    timer?.cancel();
    _scroll.dispose();
    previewPlayer?.dispose();
    rec.dispose();
    textC.dispose();
    _textFocus.dispose();
    super.dispose();
  }

  Future<void> _refreshMedia() async {
    if (_mediaLoading || room.isEmpty) return;
    _mediaLoading = true;
    try {
      // Dar prioridad a los archivos que el usuario dejó pendientes: se
      // reintentan antes de continuar con la sincronización de la galería.
      await mediaService.flushPendingUploads();
      final result = await mediaService.list(room, deviceId, topicId);
      mediaUsedBytes.value = (result['used_bytes'] as num?)?.toInt() ?? mediaUsedBytes.value;
      mediaQuotaBytes.value = (result['quota_bytes'] as num?)?.toInt() ?? mediaQuotaBytes.value;
      final allRows = ((result['items'] as List?) ?? const [])
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      final rows = _restoreMediaCapped
          ? <Map<String, dynamic>>[]
          : allRows.where((item) {
              final created = DateTime.tryParse('${item['created_at']}');
              return _restoredMediaIds.contains('${item['id']}') ||
                  (_mediaRestoreCutoff == null ||
                      (created != null && !created.isBefore(_mediaRestoreCutoff!)));
            }).toList();
      var downloaded = false;
      for (final item in rows) {
        try {
          if (await mediaService.downloadAndAcknowledge(
            item: item, room: room, deviceId: deviceId,
          )) downloaded = true;
        } catch (e) {
          debugPrint('Audiochat multimedia: descarga pendiente: $e');
        }
      }
      final events = ((result['events'] as List?) ?? const [])
          .map((e) => Map<String, dynamic>.from(e as Map));
      final seenKey = 'media_events_seen_$room';
      final seen = (prefs.getStringList(seenKey) ?? <String>[]).toSet();
      for (final event in events) {
        final id = '${event['id']}';
        if (seen.contains(id)) continue;
        seen.add(id);
        switch (event['event_type']) {
          case 'storage_warning':
            toast('Aviso: el almacenamiento multimedia se acerca al 90 %. Se limpiará automáticamente cuando corresponda.');
            break;
          case 'cleanup_completed':
            toast('Limpieza multimedia: se han eliminado copias antiguas de la nube. Las copias del móvil se conservan.');
            break;
          case 'uploads_paused':
            toast('Almacenamiento multimedia lleno: las nuevas subidas están pausadas.');
            break;
        }
      }
      if (seen.length > 200) {
        final recent = seen.toList().sublist(seen.length - 200);
        await prefs.setStringList(seenKey, recent);
      } else {
        await prefs.setStringList(seenKey, seen.toList());
      }
      if (mounted) setState(() => mediaMsgs = rows);
      if (downloaded && mounted) setState(() {});
    } catch (e) {
      debugPrint('Audiochat multimedia: no se pudo actualizar: $e');
    } finally {
      _mediaLoading = false;
    }
  }

  static const Map<String, String> _mediaMimeTypes = {
    'jpg': 'image/jpeg', 'jpeg': 'image/jpeg', 'png': 'image/png',
    'webp': 'image/webp', 'heic': 'image/heic', 'heif': 'image/heif',
    'mp4': 'video/mp4', 'mov': 'video/quicktime', 'webm': 'video/webm',
    'pdf': 'application/pdf', 'txt': 'text/plain', 'csv': 'text/csv',
    'rtf': 'application/rtf', 'doc': 'application/msword',
    'docx': 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    'xls': 'application/vnd.ms-excel',
    'xlsx': 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    'ppt': 'application/vnd.ms-powerpoint',
    'pptx': 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
    'zip': 'application/zip', '7z': 'application/x-7z-compressed',
  };

  Future<void> _uploadMediaFile(String kind, File file, String filename) async {
    if (_mediaBusy) return;
    final ext = filename.split('.').last.toLowerCase();
    final mime = _mediaMimeTypes[ext];
    if (mime == null ||
        (kind == 'photo' && !mime.startsWith('image/')) ||
        (kind == 'video' && !mime.startsWith('video/')) ||
        (kind == 'document' && (mime.startsWith('image/') || mime.startsWith('video/')))) {
      snack(context, 'Formato de archivo no compatible');
      return;
    }
    final length = await file.length();
    if (length <= 0 || length > MediaService.maxFileBytes) {
      snack(context, 'El archivo debe ocupar menos de 45 MB');
      return;
    }
    setState(() => _mediaBusy = true);
    try {
      final uploaded = await mediaService.upload(
        room: room, deviceId: deviceId, topicId: topicId,
        mediaId: newUuid(), sender: myName, kind: kind, mime: mime, file: file,
        fileName: filename,
      );
      await _refreshMedia();
      if (mounted) {
        final label = kind == 'photo' ? 'Foto' : kind == 'video' ? 'Vídeo' : 'Documento';
        snack(context, uploaded
            ? '$label enviado'
            : '$label guardado en el móvil. Esperando conexión o espacio para subirlo.');
      }
    } catch (e) {
      if (mounted) snack(context, 'No se pudo guardar el archivo para enviarlo: $e');
    } finally {
      if (mounted) setState(() => _mediaBusy = false);
    }
  }

  Future<void> _pickAndSendMedia(String kind) async {
    if (_mediaBusy) return;
    snack(context, 'Tamaño máximo: 45 MB por archivo');
    final selectedFile = kind == 'document'
        ? await openFile()
        : await openFile(acceptedTypeGroups: [
            XTypeGroup(
              label: kind == 'photo' ? 'Imágenes' : 'Vídeos',
              extensions: kind == 'photo'
                  ? ['jpg', 'jpeg', 'png', 'webp', 'heic', 'heif']
                  : ['mp4', 'mov', 'webm'],
              mimeTypes: [kind == 'photo' ? 'image/*' : 'video/*'],
            ),
          ]);
    if (selectedFile == null) return;
    await _uploadMediaFile(kind, File(selectedFile.path), selectedFile.name);
  }

  Future<void> _captureMedia(String kind) async {
    if (_mediaBusy) return;
    snack(context, 'Tamaño máximo: 45 MB por archivo');
    try {
      final picker = ImagePicker();
      final XFile? captured = kind == 'photo'
          ? await picker.pickImage(source: ImageSource.camera, imageQuality: 92)
          : await picker.pickVideo(source: ImageSource.camera, maxDuration: const Duration(minutes: 5));
      if (captured == null) return;
      await _uploadMediaFile(kind, File(captured.path), captured.name);
    } catch (e) {
      if (mounted) snack(context, 'No se pudo abrir la cámara: $e');
    }
  }

  void _startRecordingClock() {
    timer?.cancel();
    timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => secs++);
    });
  }

  Future<void> _startRec() async {
    if (!await rec.hasPermission()) {
      if (mounted) snack(context, 'Necesito permiso de micrófono');
      return;
    }
    final dir = await getTemporaryDirectory();
    final path = '${dir.path}/${DateTime.now().millisecondsSinceEpoch}.m4a';
    secs = 0;
    recordingPaused = false;
    // Voz mono AAC optimizada para mensajes ligeros.
    await rec.start(
      const RecordConfig(
        encoder: AudioEncoder.aacLc,
        bitRate: 48000,
        sampleRate: 22050,
        numChannels: 1,
      ),
      path: path,
    );
    if (!mounted) return;
    setState(() => recording = true);
    _startRecordingClock();
  }

  Future<void> _discardRecording() async {
    timer?.cancel();
    try { await rec.cancel(); } catch (_) { try { await rec.stop(); } catch (_) {} }
    if (mounted) {
      setState(() {
        recording = false;
        recordingPaused = false;
        secs = 0;
      });
    }
  }

  Future<void> _pauseRec() async {
    if (!recording || recordingPaused) return;
    await rec.pause();
    timer?.cancel();
    if (mounted) setState(() => recordingPaused = true);
  }

  Future<void> _resumeRec() async {
    if (!recording || !recordingPaused) return;
    await rec.resume();
    if (mounted) setState(() => recordingPaused = false);
    _startRecordingClock();
  }

  Future<void> _stopRec() async {
    timer?.cancel();
    final duration = secs;
    final path = await rec.stop();
    if (!mounted) return;
    setState(() {
      recording = false;
      recordingPaused = false;
    });
    if (path == null) return;
    if (duration < 1) {
      try { await File(path).delete(); } catch (_) {}
      return;
    }
    previewPlayer?.dispose();
    previewPlayer = null;
    setState(() {
      previewPath = path;
      previewPlaying = false;
    });
  }

  Future<void> _togglePreview() async {
    final path = previewPath;
    if (path == null) return;
    previewPlayer ??= AudioPlayer();
    final p = previewPlayer!;
    if (previewPlaying) {
      await p.pause();
      if (mounted) setState(() => previewPlaying = false);
      return;
    }
    if (p.state == PlayerState.paused) {
      await p.resume();
    } else {
      await p.play(DeviceFileSource(path));
    }
    if (mounted) setState(() => previewPlaying = true);
    p.onPlayerComplete.first.then((_) {
      if (mounted) setState(() => previewPlaying = false);
    });
  }

  Future<void> _discardPreview() async {
    timer?.cancel();
    await previewPlayer?.stop();
    await previewPlayer?.dispose();
    previewPlayer = null;
    final path = previewPath;
    if (path != null) {
      try { await File(path).delete(); } catch (_) {}
    }
    if (mounted) {
      setState(() {
        previewPath = null;
        previewPlaying = false;
        secs = 0;
      });
    }
  }

  Future<void> _sendPreview() async {
    final path = previewPath;
    if (path == null) return;
    await previewPlayer?.stop();
    await previewPlayer?.dispose();
    previewPlayer = null;
    final duration = secs;
    final file = File(path);
    try {
      // Un único archivo de audio por mensaje; se conserva el envío en segundo plano.
      final rid = encodeReplyTarget(replyTo);
      await enqueueAudio(topicId, file, duration * 1000, replyTo: rid);
      if (!mounted) return;
      setState(() {
        previewPath = null;
        previewPlaying = false;
        replyTo = null;
        secs = 0;
      });
    } catch (e) {
      if (mounted) snack(context, 'No se pudo guardar el audio: $e');
    }
  }

  Future<void> _sendBuzz() async {
    if (_buzzSending) return;
    setState(() => _buzzSending = true);
    try {
      final result = await sb.functions.invoke('send-alert', body: {
        'room': room,
        'topic_id': topicId,
        'sender_id': deviceId,
        'sender_name': myName,
        'alert_type': 'buzz',
      });
      if (result.status < 200 || result.status >= 300) {
        throw Exception('No se pudo enviar el zumbador');
      }
      if (mounted) snack(context, 'Zumbador enviado a los demás participantes');
    } catch (e) {
      if (mounted) snack(context, 'Error al enviar el zumbador: $e');
    } finally {
      if (mounted) setState(() => _buzzSending = false);
    }
  }

  Future<void> _sendText() async {
    final text = textC.text.trim();
    if (text.isEmpty) return;
    textC.clear();
    final rid = encodeReplyTarget(replyTo);
    setState(() => replyTo = null);
    try {
      await enqueueText(topicId, text, replyTo: rid);
    } catch (e) {
      textC.text = text; // no se pierde lo escrito
      if (mounted) snack(context, 'No se pudo guardar el mensaje: $e');
    }
  }

  /// Opciones de un mensaje pendiente (pulsación larga).
  void _pendingMenu(String clientId) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: kBarDark,
      builder: (c) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.refresh),
              title: const Text('Reintentar ahora'),
              onTap: () {
                Navigator.pop(c);
                toast('Reintentando…');
                flushOutbox();
              },
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline, color: Colors.redAccent),
              title: const Text('Descartar este mensaje'),
              subtitle: const Text('No se enviará'),
              onTap: () {
                Navigator.pop(c);
                discardOutbox(clientId);
              },
            ),
          ],
        ),
      ),
    );
  }

  void _toggleSelect(String id) =>
      setState(() => selected.remove(id) ? null : selected.add(id));

  void _markSelectedUnheard() {
    final ids = msgs
        .where((m) =>
            selected.contains(m['id']) &&
            m['kind'] == 'audio' &&
            !isMineMessage(m))
        .map((m) => m['id'] as String)
        .toList();
    if (ids.isEmpty) return;
    markUnheard(ids);
    if (_sharedPlayingMessageId != null && ids.contains(_sharedPlayingMessageId)) {
      unawaited(_sharedChatAudioPlayer.pause());
      unawaited(_saveSharedPlaybackPosition(force: true));
    }
    setState(selected.clear);
    snack(context, ids.length == 1
        ? 'Audio marcado como no escuchado en este móvil'
        : '${ids.length} audios marcados como no escuchados en este móvil');
  }

  Future<void> _moveSelected() async {
    final chosen = [
      ...msgs,
      ...mediaMsgs.map((m) => {
        ...m,
        'sender_id': m['sender_device_id'],
        'sender_user_id': m['sender_user_id'],
        '_media': true,
      }),
    ].where((m) => selected.contains(m['id']) && m['_pending'] != true).toList();
    if (chosen.isEmpty) return;
    List<Map<String, dynamic>> available = [];
    try {
      final rows = await sb.from('topics').select('id,name,emoji')
          .eq('room', room).order('created_at', ascending: true);
      available = (rows as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .where((t) => t['id'] != topicId)
          .toList();
    } catch (e) {
      if (mounted) snack(context, 'No se pudieron cargar los temas: $e');
      return;
    }
    if (available.isEmpty) {
      snack(context, 'No hay otro tema al que mover estos mensajes');
      return;
    }
    String? targetId;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, refreshDialog) => AlertDialog(
          title: const Text('Mover mensajes a otro tema'),
          content: DropdownButtonFormField<String>(
            value: targetId,
            isExpanded: true,
            decoration: const InputDecoration(labelText: 'Tema de destino'),
            items: [
              for (final t in available)
                DropdownMenuItem<String>(
                  value: t['id'] as String,
                  child: Text('${t['emoji'] ?? '💬'} ${t['name'] ?? 'Tema'}'),
                ),
            ],
            onChanged: (value) => refreshDialog(() => targetId = value),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Cancelar')),
            FilledButton(
              onPressed: targetId == null ? null : () => Navigator.pop(dialogContext, true),
              child: const Text('Mover'),
            ),
          ],
        ),
      ),
    );
    final destination = targetId;
    if (confirmed != true || destination == null) return;
    final messageIds = chosen.where((m) => m['_media'] != true)
        .map((m) => m['id'] as String).toList();
    final audioIds = chosen.where((m) => m['_media'] != true && m['kind'] == 'audio')
        .map((m) => m['id'] as String).toList();
    final textIds = chosen.where((m) => m['_media'] != true && m['kind'] != 'audio')
        .map((m) => m['id'] as String).toList();
    final mediaIds = chosen.where((m) => m['_media'] == true)
        .map((m) => m['id'] as String).toList();
    try {
      if (textIds.isNotEmpty) {
        await sb.from('messages').update({'topic_id': destination})
            .eq('room', room).inFilter('id', textIds);
      }
      if (audioIds.isNotEmpty) {
        final response = await sb.functions.invoke('move-messages', body: {
          'room': room, 'device_id': deviceId,
          'from_topic_id': topicId, 'to_topic_id': destination,
          'message_ids': audioIds,
        });
        if (response.status < 200 || response.status >= 300) {
          throw Exception('El servidor no pudo mover los audios');
        }
      }
      if (mediaIds.isNotEmpty) {
        await mediaService.moveToTopic(
          room: room, deviceId: deviceId, fromTopicId: topicId,
          toTopicId: destination, mediaIds: mediaIds,
        );
      }
      if (!mounted) return;
      setState(() {
        msgs.removeWhere((m) => messageIds.contains(m['id']));
        mediaMsgs.removeWhere((m) => mediaIds.contains(m['id']));
        selected.clear();
      });
      unawaited(_refreshMedia());
      final target = available.firstWhere((t) => t['id'] == destination);
      snack(context, '${chosen.length} mensaje(s) movido(s) a ${target['name']}');
    } catch (e) {
      if (mounted) snack(context, 'No se pudieron mover todos los mensajes: $e');
      unawaited(_refreshMedia());
    }
  }

  Future<void> _copySelected() async {
    final list = msgs.where((m) => selected.contains(m['id']) && m['kind'] == 'text').toList();
    if (list.isEmpty) {
      snack(context, 'Selecciona al menos un mensaje de texto para copiar');
      return;
    }
    await Clipboard.setData(ClipboardData(
      text: list.map((m) => '${m['body'] ?? ''}').join('\n'),
    ));
    if (mounted) snack(context, list.length == 1 ? 'Mensaje copiado' : '${list.length} mensajes copiados');
  }

  Future<void> _editSelected() async {
    if (selected.length != 1) {
      snack(context, 'Selecciona un único mensaje tuyo para editarlo');
      return;
    }
    final matches = msgs.where((m) => selected.contains(m['id']));
    if (matches.isEmpty) return;
    final message = matches.first;
    if (!isMineMessage(message) || message['kind'] != 'text') {
      snack(context, 'Solo puedes editar tus propios mensajes de texto');
      return;
    }
    final controller = TextEditingController(text: '${message['body'] ?? ''}');
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Editar mensaje'),
        content: TextField(controller: controller, autofocus: true, minLines: 1, maxLines: 5),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Cancelar')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('Guardar')),
        ],
      ),
    );
    final edited = controller.text.trim();
    controller.dispose();
    if (ok != true || edited.isEmpty || edited == message['body']) return;
    try {
      await sb.from('messages').update({'body': edited}).eq('id', message['id']);
      if (mounted) setState(() {
        final index = msgs.indexWhere((m) => m['id'] == message['id']);
        if (index >= 0) msgs[index] = {...msgs[index], 'body': edited};
        selected.clear();
      });
      if (mounted) snack(context, 'Mensaje editado');
    } catch (e) {
      if (mounted) snack(context, 'No se pudo editar el mensaje: $e');
    }
  }

  Future<void> _doDelete(List<Map<String, dynamic>> list) async {
    try {
      await deleteMessages(list);
      final ids = list.map((m) => m['id'] as String).toSet();
      await removeCachedMessages(ids);
      if (mounted) {
        setState(() {
          msgs.removeWhere((m) => ids.contains(m['id']));
          selected.clear();
        });
      }
    } catch (e) {
      if (mounted) snack(context, 'No se pudo borrar: $e');
    }
  }

  Future<void> _deleteSelected() async {
    final list = msgs.where((m) => selected.contains(m['id'])).toList();
    if (list.isEmpty) return;
    final ok = await confirm(context, 'Borrar mensajes',
        '¿Borrar ${list.length} mensaje(s) para los dos? No se puede deshacer.');
    if (ok) await _doDelete(list);
  }

  Future<void> _deleteAll() async {
    if (msgs.isEmpty) return;
    final ok = await confirm(context, 'Borrar todos los mensajes',
        '¿Borrar los ${msgs.length} mensajes de este tema para los dos? No se puede deshacer.');
    if (ok) await _doDelete(List.of(msgs));
  }

  // ── Muy importante / primer audio sin escuchar ──

  Future<void> _toggleImportant() async {
    final mine = msgs
        .where((m) => selected.contains(m['id']) && isMineMessage(m))
        .toList();
    if (mine.isEmpty) {
      snack(context, 'Solo puedes marcar como importantes tus propios mensajes');
      return;
    }
    final makeImp = !mine.every((m) => m['important'] == true);
    try {
      await sb
          .from('messages')
          .update({'important': makeImp}).inFilter('id', mine.map((m) => m['id'] as String).toList());
      if (makeImp) {
        for (final m in mine) {
          final preview = m['kind'] == 'audio'
              ? '🎤 Ha enviado un mensaje de voz'
              : '${m['body'] ?? 'Mensaje muy importante'}';
          await sb.functions.invoke('send-alert', body: {
            'room': room,
            'topic_id': topicId,
            'sender_id': deviceId,
            'sender_name': myName,
            'alert_type': 'important',
            'message_preview': preview,
          });
        }
      }
      if (!mounted) return;
      setState(() {
        for (final m in mine) {
          m['important'] = makeImp;
        }
        selected.clear();
      });
      snack(
        context,
        makeImp
            ? 'Marcado como MUY IMPORTANTE: a tu amigo le saldrá en rojo y parpadeando'
            : 'Ya no está marcado como importante',
      );
    } catch (e) {
      if (mounted) snack(context, 'No se pudo marcar (¿ejecutaste el SQL nuevo?): $e');
    }
  }

  int _firstUnheardIndex() => msgs.indexWhere(
      (m) => !isMineMessage(m) && !isHeard(m['id'] as String));

  /// Va al audio más antiguo que no has escuchado, para seguir desde ahí.
  Future<void> _goFirstUnheard() async {
    final idx = _firstUnheardIndex();
    if (idx < 0) {
      snack(context, 'No tienes audios sin escuchar en este tema 🎉');
      return;
    }
    setState(() => _startOverride = max(0, idx - 2));
    for (var i = 0; i < 5; i++) {
      await Future.delayed(const Duration(milliseconds: 80));
      if (!mounted || !_scroll.hasClients) return;
      _scroll.jumpTo(_scroll.position.maxScrollExtent);
    }
  }

  Future<void> _deleteThisTopic() async {
    if (isImportantTopic(widget.topic)) {
      snack(context, 'El tema Importante no se puede borrar');
      return;
    }
    final ok = await confirm(context, 'Borrar tema',
        '¿Borrar "${widget.topic['name']}" con todos sus mensajes, para los dos? No se puede deshacer.');
    if (!ok) return;
    try {
      await deleteTopic(topicId, msgs);
      if (mounted) Navigator.pop(context, topicId);
    } catch (e) {
      if (mounted) snack(context, 'No se pudo borrar el tema: $e');
    }
  }

  // ── Pedir audios caducados ──

  Future<void> _askAudios(String? preId) async {
    final waiting = waitingIds();
    final missing = msgs
        .where((m) =>
            m['kind'] == 'audio' &&
            m['audio_url'] == null &&
            !localIds.contains(m['id']) &&
            !waiting.contains(m['id']))
        .toList();
    if (missing.isEmpty) {
      snack(context, 'No hay audios caducados por recuperar en este tema');
      return;
    }
    final sel = <String>{
      if (preId != null && missing.any((m) => m['id'] == preId)) preId,
    };
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, setD) => AlertDialog(
          title: const Text('Recuperar audios'),
          content: SizedBox(
            width: double.maxFinite,
            child: ListView(
              shrinkWrap: true,
              children: [
                const Padding(
                  padding: EdgeInsets.only(bottom: 8),
                  child: Text(
                    'Estos audios ya no están en el servidor ni en tu móvil. '
                    'Elige cuáles quieres pedirle a tu amigo.',
                    style: TextStyle(fontSize: 13),
                  ),
                ),
                for (final m in missing)
                  CheckboxListTile(
                    dense: true,
                    value: sel.contains(m['id']),
                    onChanged: (v) => setD(() {
                      v == true ? sel.add(m['id'] as String) : sel.remove(m['id']);
                    }),
                    title: Text(
                      '🎤 ${fmt(((m['duration_ms'] as num?) ?? 0) ~/ 1000)} · '
                      '${isMineMessage(m) ? 'Tú' : m['sender_name']}',
                    ),
                    subtitle: Text(() {
                      final t = DateTime.parse(m['created_at'] as String).toLocal();
                      return '${p2(t.day)}/${p2(t.month)}/${t.year} ${p2(t.hour)}:${p2(t.minute)}';
                    }()),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => setD(() {
                if (sel.length == missing.length) {
                  sel.clear();
                } else {
                  sel
                    ..clear()
                    ..addAll(missing.map((m) => m['id'] as String));
                }
              }),
              child: Text(sel.length == missing.length ? 'Ninguno' : 'Todos'),
            ),
            TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('Cancelar')),
            FilledButton(
              onPressed: sel.isEmpty ? null : () => Navigator.pop(c, true),
              child: Text('Pedir (${sel.length})'),
            ),
          ],
        ),
      ),
    );
    if (ok != true || sel.isEmpty) return;
    try {
      await sb.from('audio_requests').insert({
        'room': room,
        'requester_id': deviceId,
        'requester_name': myName,
        'message_ids': sel.toList(),
      });
      if (mounted) {
        snack(context,
            'Petición enviada. Cuando tu amigo la acepte, los audios se descargarán solos.');
      }
    } catch (e) {
      if (mounted) {
        snack(context, 'No se pudo enviar la petición (¿ejecutaste el SQL nuevo?): $e');
      }
    }
  }

  // ── Fondo del chat (solo en este móvil) ──

  Future<void> _setBgImage(StateSetter setSheet) async {
    final x = await openFile(acceptedTypeGroups: [
      const XTypeGroup(
        label: 'Imágenes',
        extensions: ['jpg', 'jpeg', 'png', 'webp'],
        mimeTypes: ['image/*'],
      ),
    ]);
    if (x == null) return;
    try {
      final base = await getApplicationDocumentsDirectory();
      final dir = Directory('${base.path}/fondos');
      if (!await dir.exists()) await dir.create(recursive: true);
      final dst = File(
          '${dir.path}/bg_${topicId}_${DateTime.now().millisecondsSinceEpoch}.img');
      await x.openRead().cast<List<int>>().pipe(dst.openWrite());
      await _forgetBgFile();
      await prefs.setString('bg_$topicId', 'img:${dst.path}');
      if (mounted) setState(() {});
      setSheet(() {});
    } catch (e) {
      if (mounted) snack(context, 'No se pudo poner la foto: $e');
    }
  }

  Future<void> _forgetBgFile() async {
    final v = prefs.getString('bg_$topicId');
    if (v != null && v.startsWith('img:')) {
      try {
        final f = File(v.substring(4));
        await FileImage(f).evict();
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
  }

  void _pickBackground() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: kBarDark,
      builder: (c) => StatefulBuilder(
        builder: (c, setSheet) {
          final cur = prefs.getString('bg_$topicId');
          final hasImg = cur != null && cur.startsWith('img:');
          void setChatColor(String key, Color? col) {
            setUi(key, col);
            if (mounted) setState(() {});
            setSheet(() {});
          }
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Personalizar este chat',
                        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 17)),
                    const SizedBox(height: 4),
                    const Text(
                      'Solo lo ves tú, y cada tema puede tener lo suyo.',
                      style: TextStyle(fontSize: 13, color: Colors.white70),
                    ),
                    const SizedBox(height: 14),
                    Wrap(
                      spacing: 12,
                      runSpacing: 12,
                      children: [
                        for (var i = 0; i < _bgPresets.length; i++)
                          GestureDetector(
                            onTap: () async {
                              await _forgetBgFile();
                              await prefs.setString('bg_$topicId', 'preset:$i');
                              if (mounted) setState(() {});
                              setSheet(() {});
                            },
                            child: Container(
                              width: 58,
                              height: 58,
                              decoration: presetDecoration(i).copyWith(
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(
                                  color: cur == 'preset:$i' ? kAccent : Colors.white24,
                                  width: cur == 'preset:$i' ? 3 : 1,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    OutlinedButton.icon(
                      onPressed: () => _setBgImage(setSheet),
                      icon: const Icon(Icons.photo_library_outlined),
                      label: const Text('Elegir foto de la galería'),
                    ),
                    if (hasImg) ...[
                      const SizedBox(height: 8),
                      const Text('Oscurecer la foto',
                          style: TextStyle(fontSize: 13, color: Colors.white70)),
                      Slider(
                        min: 0,
                        max: 0.8,
                        value: (prefs.getDouble('bgdim_$topicId') ?? 0.35).clamp(0.0, 0.8),
                        onChanged: (v) {
                          prefs.setDouble('bgdim_$topicId', v);
                          setState(() {});
                          setSheet(() {});
                        },
                      ),
                    ],
                    TextButton.icon(
                      onPressed: () async {
                        await _forgetBgFile();
                        await prefs.remove('bg_$topicId');
                        if (mounted) setState(() {});
                        setSheet(() {});
                      },
                      icon: const Icon(Icons.restore),
                      label: const Text('Volver al fondo por defecto'),
                    ),
                    sectionLabel('Cabecera de este chat'),
                    swatchRow(
                      _darkSwatches,
                      prefs.getInt('head_$topicId'),
                      (col) => setChatColor('head_$topicId', col),
                      () => setChatColor('head_$topicId', null),
                    ),
                    sectionLabel('Mis burbujas en este chat'),
                    swatchRow(
                      _bubbleSwatches,
                      prefs.getInt('mine_$topicId'),
                      (col) => setChatColor('mine_$topicId', col),
                      () => setChatColor('mine_$topicId', null),
                    ),
                    sectionLabel('Burbujas de tu amigo en este chat'),
                    swatchRow(
                      _bubbleSwatches,
                      prefs.getInt('other_$topicId'),
                      (col) => setChatColor('other_$topicId', col),
                      () => setChatColor('other_$topicId', null),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// Franja "Respondiendo a…" encima de la caja de escribir.
  Widget _replyStrip() {
    final r = replyTo!;
    final who = isMineMessage(r) ? 'Tú' : '${r['sender_name']}';
    return Container(
      margin: const EdgeInsets.fromLTRB(8, 6, 8, 0),
      padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
      decoration: BoxDecoration(
        color: Colors.white10,
        borderRadius: BorderRadius.circular(10),
        border: const Border(left: BorderSide(color: kAccent, width: 3)),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(who,
                    style: const TextStyle(
                        fontSize: 12, fontWeight: FontWeight.bold, color: kAccent)),
                Text(quoteText(r),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13, color: Colors.white70)),
              ],
            ),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            onPressed: () => setState(() => replyTo = null),
            icon: const Icon(Icons.close, size: 20),
          ),
        ],
      ),
    );
  }

  static const _chatEmojis = [
    '😀','😃','😄','😁','😆','😅','😂','🤣','🥲','😊','😍','🥰','😘','😎','🤔','🙄','😴','😭','😡','🥳','🤗','🤝','👏','👍','👎','❤️','🧡','💛','💚','💙','💜','🖤','💔','🔥','✨','🎉','💯','🙏','👌','🤌','💪','👀','🐱','🐶','🍕','☕','⚽','🏍️','💀','🤯','🥹','😇','😏','😜','🤩','🥺','😤','🤬','🤮','🤧','😷','🤒','🤕','💩','👻','👽','🤖','🎃','❤️‍🔥','💖','💘','💝','💞','💕','💫','⭐','🌟','⚡','☀️','🌙','🌈','☔','❄️','🌹','🌻','🍀','🍻','🍔','🍟','🍿','🎂','🎁','🎮','🎧','🎵','🎤','🏆','🚗','✈️','🚀','🏀','🎯','💻','📱','💡','🔧'
  ];

  void _toggleEmojiPanel() {
    if (_emojiPanelOpen) {
      setState(() => _emojiPanelOpen = false);
      _textFocus.requestFocus();
    } else {
      FocusScope.of(context).unfocus();
      setState(() => _emojiPanelOpen = true);
    }
  }

  Widget _emojiPanel() => Container(
    height: 245, color: kBarDark, padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
    child: Column(children: [
      Row(children: [
        const Expanded(child: Text('EMOJIS', style: TextStyle(fontWeight: FontWeight.bold, color: Colors.white70))),
        IconButton(tooltip: 'Volver al teclado', onPressed: () { setState(() => _emojiPanelOpen = false); _textFocus.requestFocus(); }, icon: const Icon(Icons.keyboard_alt_outlined)),
        IconButton(tooltip: 'Cerrar emojis y volver al teclado', onPressed: () { setState(() => _emojiPanelOpen = false); _textFocus.requestFocus(); }, icon: const Icon(Icons.close)),
      ]),
      Expanded(child: GridView.builder(
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 8, mainAxisSpacing: 2, crossAxisSpacing: 2),
        itemCount: _chatEmojis.length,
        itemBuilder: (_, index) => InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () {
            final value = _chatEmojis[index];
            final current = textC.value;
            final selection = current.selection;
            final start = selection.isValid ? selection.start : current.text.length;
            final end = selection.isValid ? selection.end : current.text.length;
            final updated = current.text.replaceRange(start, end, value);
            textC.value = TextEditingValue(text: updated, selection: TextSelection.collapsed(offset: start + value.length));
            setState(() {});
          },
          child: Center(child: Text(_chatEmojis[index], style: const TextStyle(fontSize: 25))),
        ),
      )),
    ]),
  );

  Widget _inputBar() {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
        child: recording
            ? Row(
                children: [
                  IconButton(
                    tooltip: 'Cancelar grabación',
                    onPressed: _discardRecording,
                    icon: const Icon(Icons.delete_outline, color: Colors.redAccent),
                  ),
                  Icon(
                    recordingPaused ? Icons.pause_circle_filled : Icons.fiber_manual_record,
                    color: recordingPaused ? Colors.orangeAccent : Colors.red,
                    size: 16,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(recordingPaused
                        ? 'Grabación pausada · ${fmt(secs)}'
                        : 'Grabando… ${fmt(secs)}'),
                  ),
                  IconButton(
                    tooltip: recordingPaused ? 'Reanudar' : 'Pausar',
                    onPressed: recordingPaused ? _resumeRec : _pauseRec,
                    icon: Icon(recordingPaused ? Icons.mic : Icons.pause),
                  ),
                  IconButton.filled(
                    tooltip: 'Escuchar antes de enviar',
                    onPressed: _stopRec,
                    icon: const Icon(Icons.stop),
                  ),
                ],
              )
            : previewPath != null
                ? Row(
                    children: [
                      IconButton(
                        tooltip: 'Descartar audio',
                        onPressed: _discardPreview,
                        icon: const Icon(Icons.delete_outline, color: Colors.redAccent),
                      ),
                      IconButton(
                        tooltip: previewPlaying ? 'Pausar vista previa' : 'Escuchar vista previa',
                        onPressed: _togglePreview,
                        icon: Icon(previewPlaying ? Icons.pause_circle : Icons.play_circle),
                        iconSize: 32,
                      ),
                      Expanded(child: Text('Vista previa · ${fmt(secs)}')),
                      IconButton.filled(
                        tooltip: 'Enviar audio',
                        onPressed: _sendPreview,
                        icon: const Icon(Icons.send),
                      ),
                    ],
                  )
                : Row(
                children: [
                  PopupMenuButton<String>(
                    enabled: !_mediaBusy,
                    tooltip: 'Adjuntar foto o vídeo',
                    icon: _mediaBusy
                        ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.attach_file),
                    onSelected: (value) {
                      if (value == 'camera_photo') _captureMedia('photo');
                      else if (value == 'camera_video') _captureMedia('video');
                      else _pickAndSendMedia(value);
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem(value: 'camera_photo', child: ListTile(leading: Icon(Icons.photo_camera), title: Text('Hacer foto'))),
                      PopupMenuItem(value: 'camera_video', child: ListTile(leading: Icon(Icons.videocam), title: Text('Grabar vídeo'))),
                      PopupMenuDivider(),
                      PopupMenuItem(value: 'photo', child: ListTile(leading: Icon(Icons.image), title: Text('Elegir foto'))),
                      PopupMenuItem(value: 'video', child: ListTile(leading: Icon(Icons.video_library), title: Text('Elegir vídeo'))),
                      PopupMenuItem(value: 'document', child: ListTile(leading: Icon(Icons.insert_drive_file), title: Text('Enviar documento'))),
                    ],
                  ),
                  IconButton(
                    tooltip: 'Insertar emoji',
                    onPressed: _toggleEmojiPanel,
                    icon: const Icon(Icons.emoji_emotions_outlined),
                  ),
                  Expanded(
                    child: TextField(
                      controller: textC,
                      focusNode: _textFocus,
                      onTap: () { if (_emojiPanelOpen) setState(() => _emojiPanelOpen = false); },
                      minLines: 1,
                      maxLines: 4,
                      textCapitalization: TextCapitalization.sentences,
                      onChanged: (_) => setState(() {}),
                      decoration: InputDecoration(
                        hintText: 'Mensaje',
                        isDense: true,
                        contentPadding:
                            const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                        border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(24)),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  textC.text.trim().isEmpty
                      ? IconButton.filled(
                          onPressed: _startRec,
                          icon: const Icon(Icons.mic),
                        )
                      : IconButton.filled(
                          onPressed: _sendText,
                          icon: const Icon(Icons.send),
                        ),
                ],
              ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Para no cargar miles de mensajes de golpe se muestran los últimos 300
    final start = (_startOverride ?? max(0, msgs.length - 300)).clamp(0, msgs.length).toInt();
    final view = msgs.sublist(start);
    // Al final, lo que aún no ha llegado al servidor (con reloj si está pendiente)
    final extra = outboxMessages(topicId, msgs.map((m) => m['id'] as String).toSet());
    final mediaRows = mediaMsgs.map((m) => {
      ...m,
      'sender_id': m['sender_device_id'],
      'sender_user_id': m['sender_user_id'],
      '_media': true,
    }).toList();
    final all = [...view, ...extra, ...mediaRows]
      ..sort((a, b) => createdMs(a).compareTo(createdMs(b)));
    final unheardList = msgs
        .where((m) => !isMineMessage(m) && !isHeard(m['id'] as String))
        .toList();
    final unheardCount = unheardList.length;
    final anyImpUnheard = unheardList.any((m) => m['important'] == true);
    final selectedReceivedAudioIds = msgs
        .where((m) =>
            selected.contains(m['id']) &&
            m['kind'] == 'audio' &&
            !isMineMessage(m))
        .map((m) => m['id'] as String)
        .toList();
    return PopScope(
      canPop: selected.isEmpty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(selected.clear);
      },
      child: Scaffold(
        backgroundColor: kChatBg,
        appBar: selected.isNotEmpty
            ? AppBar(
                leading: IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => setState(selected.clear),
                ),
                title: Text(
                    '${selected.length} seleccionado${selected.length == 1 ? '' : 's'}'),
                actions: [
                  IconButton(
                    tooltip: 'Seleccionar todo',
                    icon: const Icon(Icons.select_all),
                    onPressed: () => setState(() {
                      selected
                        ..clear()
                        ..addAll(msgs.map((m) => m['id'] as String));
                    }),
                  ),
                  IconButton(
                    tooltip: 'Copiar texto',
                    icon: const Icon(Icons.copy),
                    onPressed: _copySelected,
                  ),
                  IconButton(
                    tooltip: 'Mover al tema…',
                    icon: const Icon(Icons.drive_file_move_outline),
                    onPressed: _moveSelected,
                  ),
                  if (selectedReceivedAudioIds.isNotEmpty)
                    IconButton(
                      tooltip: 'Marcar como no escuchado (solo en este móvil)',
                      icon: const Icon(Icons.mark_email_unread_outlined),
                      onPressed: _markSelectedUnheard,
                    ),
                  if (selected.length == 1)
                    IconButton(
                      tooltip: 'Editar mensaje propio',
                      icon: const Icon(Icons.edit),
                      onPressed: _editSelected,
                    ),
                  IconButton(
                    tooltip: 'Marcar como MUY importante',
                    icon: const Icon(Icons.priority_high, color: Colors.redAccent),
                    onPressed: _toggleImportant,
                  ),
                  IconButton(
                    tooltip: 'Borrar',
                    icon: const Icon(Icons.delete),
                    onPressed: _deleteSelected,
                  ),
                ],
              )
            : AppBar(
                backgroundColor: prefs.getInt('head_$topicId') == null
                    ? null
                    : Color(prefs.getInt('head_$topicId')!),
                title: Text('${widget.topic['emoji']} ${widget.topic['name']}'),
                actions: [
                  IconButton(
                    tooltip: 'Enviar zumbador',
                    onPressed: _buzzSending ? null : _sendBuzz,
                    icon: _buzzSending
                        ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.notifications_active),
                  ),
                  PopupMenuButton<String>(
                    onSelected: (v) {
                      if (v == 'bg') _pickBackground();
                      if (v == 'first') _goFirstUnheard();
                      if (v == 'recover') _askAudios(null);
                      if (v == 'all') _deleteAll();
                      if (v == 'topic') _deleteThisTopic();
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem(
                          value: 'first',
                          child: Text('Ir al primer audio sin escuchar')),
                      PopupMenuItem(value: 'bg', child: Text('Personalizar chat')),
                      PopupMenuItem(
                          value: 'recover', child: Text('Recuperar audios caducados')),
                      PopupMenuItem(
                          value: 'all', child: Text('Borrar todos los mensajes')),
                      PopupMenuItem(value: 'topic', child: Text('Borrar este tema')),
                    ],
                  ),
                ],
              ),
        body: Container(
          decoration: chatBgDecoration(topicId),
          child: Column(
          children: [
            Expanded(
              child: all.isEmpty
                  ? const Center(child: Text('Manda el primer audio 🎤'))
                  : Stack(
                      children: [
                        ListView.builder(
                          // reverse: el final de la lista (lo más nuevo) queda abajo
                          reverse: true,
                          controller: _scroll,
                          padding: EdgeInsets.fromLTRB(
                              8, unheardCount > 0 ? 52 : 12, 8, 12),
                          itemCount: all.length + (start > 0 ? 1 : 0),
                          itemBuilder: (c, i) {
                            if (i == all.length) {
                              return Center(
                                child: TextButton(
                                  onPressed: () => setState(() => _startOverride = 0),
                                  child: Text('Ver $start mensajes anteriores'),
                                ),
                              );
                            }
                            final m = all[all.length - 1 - i];
                            final id = m['id'] as String;
                            final isPend = m['_pending'] == true;
                            final rid = m['reply_to'] as String?;
                            Map<String, dynamic>? mediaReply = _mediaReplyCache[rid];
                            if (mediaReply == null && rid != null) {
                              for (final item in mediaMsgs) {
                                if (item['id'] == rid) {
                                  mediaReply = item;
                                  break;
                                }
                              }
                            }
                            final orig = rid == null
                                ? null
                                : msgs.cast<Map<String, dynamic>?>().firstWhere(
                                    (x) => x!['id'] == rid,
                                    orElse: () => null);
                            if (m['_media'] == true) {
                              return MediaBubble(
                                key: ValueKey('media_$id'),
                                message: m,
                                selecting: selected.isNotEmpty,
                                selected: selected.contains(id),
                                onToggle: () => _toggleSelect(id),
                                onReply: () => setState(() => replyTo = m),
                              );
                            }
                            return Bubble(
                              key: _keys.putIfAbsent(id, () => GlobalKey()),
                              m: m,
                              highlight: _hlId == id,
                              quote: rid == null
                                  ? null
                                  : mediaReply != null
                                      ? (isMineMessage({'sender_id': mediaReply['sender_device_id'], 'sender_user_id': mediaReply['sender_user_id']}) ? 'Tú' : '${mediaReply['sender_name'] ?? 'Amigo'}',
                                          quoteText({...mediaReply, '_media': true}))
                                      : (orig == null
                                          ? ('', 'Mensaje eliminado')
                                          : (isMineMessage(orig)
                                              ? 'Tú'
                                              : '${orig['sender_name']}',
                                              quoteText(orig))),
                              onQuoteTap: rid == null || orig == null
                                  ? null
                                  : () => _goToMessage(rid),
                              onReply: isPend ? null : () => setState(() => replyTo = m),
                              pending: isPend,
                              selecting: !isPend && selected.isNotEmpty,
                              selected: !isPend && selected.contains(id),
                              // Pendiente: tocar = reintentar, mantener = opciones
                              onToggle:
                                  isPend ? () => _pendingMenu(id) : () => _toggleSelect(id),
                              onTap: isPend
                                  ? () {
                                      toast('Reintentando…');
                                      flushOutbox();
                                    }
                                  : null,
                              onRequest: () => _askAudios(id),
                            );
                          },
                        ),
                        if (unheardCount > 0)
                          Positioned(
                            top: 8,
                            left: 0,
                            right: 0,
                            child: Center(
                              child: Blink(
                                active: anyImpUnheard,
                                builder: (context, bt) => ActionChip(
                                  backgroundColor: Color.lerp(
                                      kBarDark, Colors.redAccent, anyImpUnheard ? bt : 0),
                                  avatar: Icon(
                                    anyImpUnheard
                                        ? Icons.priority_high
                                        : Icons.keyboard_double_arrow_up,
                                    size: 18,
                                  ),
                                  label: Text(
                                      '$unheardCount sin escuchar · ir al primero'),
                                  onPressed: _goFirstUnheard,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
            ),
            if (outboxItems(topicId).isNotEmpty) const LinearProgressIndicator(),
            Container(
              color: kBarDark,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [if (replyTo != null) _replyStrip(), if (_emojiPanelOpen) _emojiPanel(), _inputBar()],
              ),
            ),
          ],
        ),
        ),
      ),
    );
  }
}

// ───────────────────────── Mensaje multimedia ─────────────────────────

class MediaBubble extends StatefulWidget {
  final Map<String, dynamic> message;
  final bool selecting;
  final bool selected;
  final VoidCallback onToggle;
  final VoidCallback onReply;
  const MediaBubble({
    super.key,
    required this.message,
    required this.selecting,
    required this.selected,
    required this.onToggle,
    required this.onReply,
  });

  @override
  State<MediaBubble> createState() => _MediaBubbleState();
}

class _MediaBubbleState extends State<MediaBubble> {
  bool _opening = false;
  double _dragX = 0;

  Future<File> _file() => mediaService.localFile(
    widget.message['id'] as String, widget.message['mime_type'] as String,
  );

  Future<void> _open() async {
    if (_opening) return;
    _opening = true;
    try {
      final file = await _file();
      final exists = await file.exists();
      final url = widget.message['signed_url'] as String?;
      if (!exists && (url == null || url.isEmpty)) {
        if (mounted) snack(context, 'Este archivo ya no está en la nube y no hay copia local en este móvil.');
        return;
      }
      if (widget.message['kind'] == 'document') {
        if (exists) {
          await OpenFilex.open(file.path);
        } else if (url != null && url.isNotEmpty) {
          await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
        }
        return;
      }
      if (widget.message['kind'] == 'photo') {
        if (!mounted) return;
        await showDialog<void>(
          context: context,
          barrierColor: Colors.black,
          builder: (c) => Dialog.fullscreen(
            backgroundColor: Colors.black,
            child: Stack(children: [
              Center(child: InteractiveViewer(
                minScale: 0.5, maxScale: 5,
                child: exists
                    ? Image.file(file, fit: BoxFit.contain)
                    : Image.network(url!, fit: BoxFit.contain),
              )),
              Positioned(
                top: 24, right: 12,
                child: IconButton(
                  onPressed: () => Navigator.pop(c),
                  icon: const Icon(Icons.close, color: Colors.white, size: 30),
                ),
              ),
            ]),
          ),
        );
      } else {
        final controller = exists
            ? VideoPlayerController.file(file)
            : VideoPlayerController.networkUrl(Uri.parse(url!));
        try {
          await controller.initialize();
          if (!mounted) return;
          await showDialog<void>(
            context: context,
            barrierDismissible: false,
            builder: (c) => StatefulBuilder(builder: (c, refresh) => Dialog(
              backgroundColor: Colors.black,
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                AspectRatio(
                  aspectRatio: controller.value.aspectRatio > 0
                      ? controller.value.aspectRatio : 16 / 9,
                  child: VideoPlayer(controller),
                ),
                Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  IconButton(
                    color: Colors.white,
                    icon: Icon(controller.value.isPlaying ? Icons.pause : Icons.play_arrow),
                    onPressed: () {
                      if (controller.value.isPlaying) {
                        controller.pause();
                      } else {
                        controller.play();
                      }
                      refresh(() {});
                    },
                  ),
                  IconButton(
                    color: Colors.white,
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(c),
                  ),
                ]),
              ]),
            )),
          );
        } finally {
          await controller.dispose();
        }
      }
    } catch (e) {
      if (mounted) snack(context, 'No se pudo abrir el archivo: $e');
    } finally {
      _opening = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final m = widget.message;
    final mine = isMineMessage(m);
    final photo = m['kind'] == 'photo';
    final document = m['kind'] == 'document';
    final url = m['signed_url'] as String?;
    final fileFuture = _file();
    final time = DateTime.parse(m['created_at'] as String).toLocal();
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onLongPress: widget.onToggle,
      onTap: widget.selecting ? widget.onToggle : _open,
      onHorizontalDragUpdate: widget.selecting
          ? null
          : (details) => setState(() => _dragX = (_dragX + details.delta.dx).clamp(0.0, 70.0)),
      onHorizontalDragEnd: widget.selecting
          ? null
          : (_) {
              final shouldReply = _dragX > 45;
              setState(() => _dragX = 0);
              if (shouldReply) widget.onReply();
            },
      onHorizontalDragCancel: () => setState(() => _dragX = 0),
      child: Transform.translate(
        offset: Offset(_dragX, 0),
        child: Align(
        alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
        child: Container(
          margin: EdgeInsets.fromLTRB(4, 4, 4, 4),
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            color: bubbleColor(m['topic_id'] as String, mine),
            borderRadius: BorderRadius.circular(14),
            border: widget.selected ? Border.all(color: kAccent, width: 2) : null,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!mine) Padding(
                padding: const EdgeInsets.fromLTRB(4, 0, 4, 5),
                child: Text('${m['sender_name'] ?? 'Amigo'}',
                  style: const TextStyle(fontSize: 11, color: kAccent, fontWeight: FontWeight.bold)),
              ),
              if (document)
                SizedBox(
                  width: 240,
                  child: Row(children: [
                    const Padding(
                      padding: EdgeInsets.all(14),
                      child: Icon(Icons.insert_drive_file, size: 38, color: kAccent),
                    ),
                    Expanded(child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          m['file_name']?.toString() ?? 'Documento ${((m['mime_type'] as String?) ?? '').split('/').last.toUpperCase()}',
                          maxLines: 1, overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.bold)),
                        Text(fmtBytes((m['size_bytes'] as num?)?.toInt() ?? 0),
                          style: const TextStyle(fontSize: 11, color: Colors.white60)),
                        const Text('Toca para abrir', style: TextStyle(fontSize: 11, color: Colors.white70)),
                      ],
                    )),
                  ]),
                )
              else ClipRRect(
                borderRadius: BorderRadius.circular(9),
                child: SizedBox(
                  width: 220, height: 170,
                  child: photo
                      ? FutureBuilder<File>(
                          future: fileFuture,
                          builder: (context, snap) {
                            if (snap.hasData && snap.data!.existsSync()) {
                              return Image.file(snap.data!, fit: BoxFit.cover);
                            }
                            if (url != null && url.isNotEmpty) {
                              return Image.network(url, fit: BoxFit.cover,
                                errorBuilder: (_, __, ___) => const Center(child: Icon(Icons.image_not_supported, size: 42)));
                            }
                            return const Center(child: Icon(Icons.image_not_supported, size: 42));
                          },
                        )
                      : Container(
                          color: Colors.black87,
                          child: const Center(child: Icon(Icons.play_circle_fill, size: 62, color: Colors.white)),
                        ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 5, 4, 1),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Icon(document ? Icons.insert_drive_file : photo ? Icons.image : Icons.videocam, size: 13, color: Colors.white60),
                  const SizedBox(width: 4),
                  Text(document ? 'Documento' : photo ? 'Foto' : 'Vídeo',
                    style: const TextStyle(fontSize: 11, color: Colors.white70)),
                  const SizedBox(width: 8),
                  Text('${p2(time.hour)}:${p2(time.minute)}',
                    style: const TextStyle(fontSize: 11, color: Colors.white60)),
                ]),
              ),
            ],
          ),
        ),
        ),
      ),
    );
  }
}

// ───────────────────────── Burbuja (audio o texto) ─────────────────────────

class Bubble extends StatefulWidget {
  final Map<String, dynamic> m;
  final bool selecting; // hay mensajes seleccionados (modo borrar)
  final bool selected; // este mensaje está seleccionado
  final VoidCallback onToggle;
  final VoidCallback onRequest; // pedir este audio caducado al otro móvil
  final bool pending; // aún no enviado (se muestra un reloj)
  final VoidCallback? onTap; // toque normal (solo se usa en los pendientes)
  final bool highlight; // resaltado al saltar desde una cita
  final (String, String)? quote; // (autor, resumen) del mensaje citado
  final VoidCallback? onQuoteTap;
  final VoidCallback? onReply; // deslizar para responder
  const Bubble({
    super.key,
    required this.m,
    required this.selecting,
    required this.selected,
    required this.onToggle,
    required this.onRequest,
    this.pending = false,
    this.onTap,
    this.highlight = false,
    this.quote,
    this.onQuoteTap,
    this.onReply,
  });
  @override
  State<Bubble> createState() => _BubbleState();
}

class _BubbleState extends State<Bubble> {
  AudioPlayer? player;
  final subs = <StreamSubscription>[];
  bool playing = false;
  Duration pos = Duration.zero;
  Duration dur = Duration.zero;
  double speed = prefs.getDouble('speed') ?? 1.0;
  double _dx = 0; // desplazamiento al deslizar para responder
  String? _transcription;
  bool _transcriptionExpanded = false;
  bool _transcribing = false;
  double _transcriptionProgress = 0;

  bool get isAudio => widget.m['kind'] == 'audio';
  String get id => widget.m['id'] as String;
  bool get mine => isMineMessage(widget.m);

  void _tick() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    dur = Duration(milliseconds: (widget.m['duration_ms'] as int?) ?? 0);
    localTick.addListener(_tick);
    requestsNotifier.addListener(_tick);
    if (isAudio) {
      _loadSavedTranscription();
      _bindSharedPlayer();
      if (prefs.getString(_savedPlaybackIdKey) == id &&
          prefs.getString(_savedPlaybackTopicKey) == widget.m['topic_id'] &&
          (prefs.getInt(_savedPlaybackPositionKey) ?? 0) > 0) {
        unawaited(_restoreSavedPlayback());
      }
    }
  }

  Future<void> _restoreSavedPlayback() async {
    if (_restoringSavedPlayback || _restoreAttemptedId == id) return;
    final savedPosition = prefs.getInt(_savedPlaybackPositionKey) ?? 0;
    if (savedPosition <= 0 ||
        prefs.getString(_savedPlaybackIdKey) != id ||
        prefs.getString(_savedPlaybackTopicKey) != widget.m['topic_id']) return;
    _restoreAttemptedId = id;
    _restoringSavedPlayback = true;
    final p = _sharedChatAudioPlayer;
    try {
      final file = await localFile(id);
      final hasLocal = await file.exists();
      final url = widget.m['audio_url'] as String?;
      if (!hasLocal && (url == null || url.isEmpty)) return;
      await p.stop();
      _sharedPlayingMessageId = id;
      _sharedPlayingTopicId = widget.m['topic_id'] as String;
      final signedUrl = hasLocal ? null : await _signedAudioUrl(url!);
      await p.play(hasLocal ? DeviceFileSource(file.path) : UrlSource(signedUrl!));
      await p.seek(Duration(milliseconds: savedPosition));
      await p.setPlaybackRate(speed);
      if (mounted) {
        setState(() {
          pos = Duration(milliseconds: savedPosition);
          playing = true;
        });
      }
      debugPrint('Audiochat: audio restaurado desde ${savedPosition} ms');
    } catch (e) {
      _sharedPlayingMessageId = null;
      _sharedPlayingTopicId = null;
      debugPrint('Audiochat: no se pudo restaurar el audio: $e');
    } finally {
      _restoringSavedPlayback = false;
    }
  }

  void _bindSharedPlayer() {
    final p = _sharedChatAudioPlayer;
    player = p;
    subs.addAll([
      p.onPlayerStateChanged.listen((state) {
        if (!mounted) return;
        if (_sharedPlayingMessageId == id) {
          setState(() => playing = state == PlayerState.playing);
        } else if (playing) {
          setState(() => playing = false);
        }
      }),
      p.onPositionChanged.listen((value) {
        if (mounted && _sharedPlayingMessageId == id) setState(() => pos = value);
      }),
      p.onDurationChanged.listen((value) {
        if (mounted && _sharedPlayingMessageId == id && value > Duration.zero) {
          setState(() => dur = value);
        }
      }),
      p.onPlayerComplete.listen((_) {
        if (mounted && _sharedPlayingMessageId == id) {
          setState(() { pos = dur; playing = false; });
        }
      }),
    ]);
    if (_sharedPlayingMessageId == id) playing = p.state == PlayerState.playing;
  }

  @override
  void dispose() {
    localTick.removeListener(_tick);
    requestsNotifier.removeListener(_tick);
    for (final s in subs) {
      s.cancel();
    }
    // El reproductor es compartido y debe seguir vivo al salir del tema.
    super.dispose();
  }

  String get _transcriptionKey => 'audio_transcription_$id';

  Future<void> _loadSavedTranscription() async {
    final saved = prefs.getString(_transcriptionKey);
    if (saved != null && saved.trim().isNotEmpty && mounted) {
      setState(() => _transcription = saved);
    }
  }

  Future<void> _transcribeAudio() async {
    if (_transcribing || _transcription != null) {
      if (_transcription != null) {
        setState(() => _transcriptionExpanded = !_transcriptionExpanded);
      }
      return;
    }
    setState(() {
      _transcribing = true;
      _transcriptionProgress = 0;
      _transcriptionExpanded = true;
    });
    try {
      await _ensureWhisperTinyModel();
      var file = await localFile(id);
      if (!await file.exists()) {
        final url = widget.m['audio_url'] as String?;
        if (url == null || url.isEmpty) {
          throw StateError('Este audio ya no está disponible en este móvil ni en el servidor.');
        }
        await _download(
          id, url,
          expectedBytes: (widget.m['size_bytes'] as num?)?.toInt(),
        );
        file = await localFile(id);
      }
      if (!await file.exists()) {
        throw StateError('No se pudo descargar el audio para transcribirlo.');
      }
      final result = await _whisperController.transcribe(
        model: WhisperModel.tiny,
        audioPath: file.path,
        lang: 'es',
        onProgress: (percent) {
          if (mounted) setState(() => _transcriptionProgress = (percent / 100).clamp(0.0, 1.0));
        },
      );
      final text = result?.transcription.text.trim() ?? '';
      if (text.isEmpty) {
        throw StateError('No se ha podido reconocer voz en este audio.');
      }
      await prefs.setString(_transcriptionKey, text);
      if (mounted) setState(() => _transcription = text);
    } catch (e) {
      if (mounted) snack(context, 'No se pudo transcribir el audio: $e');
      if (mounted) setState(() => _transcriptionExpanded = false);
    } finally {
      if (mounted) setState(() => _transcribing = false);
    }
  }

  Future<void> _toggle() async {
    final f = await localFile(id);
    final hasLocal = await f.exists();
    final url = widget.m['audio_url'] as String?;
    if (!hasLocal && url == null) {
      if (mounted) snack(context, 'Este audio caducó y no está guardado en este móvil');
      return;
    }
    if (!mine && !isHeard(id)) addReceipts([id], 'heard_at');
    markHeard([id]);
    setState(() {});
    final p = _sharedChatAudioPlayer;
    player = p;
    if (playing && _sharedPlayingMessageId == id) {
      await p.pause();
      await _saveSharedPlaybackPosition(force: true);
    } else if (_sharedPlayingMessageId == id && p.state == PlayerState.paused) {
      await p.resume();
      await _saveSharedPlaybackPosition(force: true);
    } else {
      // Cambia la pista global sin destruir el reproductor al salir de la pantalla.
      if (_sharedPlayingMessageId != null) {
        await _saveSharedPlaybackPosition(force: true);
      }
      await p.stop();
      _sharedPlayingMessageId = id;
      _sharedPlayingTopicId = widget.m['topic_id'] as String;
      _restoreAttemptedId = null;
      await prefs.setString(_savedPlaybackIdKey, id);
      await prefs.setString(_savedPlaybackTopicKey, widget.m['topic_id'] as String);
      await prefs.setInt(_savedPlaybackPositionKey, 0);
      if (mounted) setState(() { playing = false; pos = Duration.zero; });
      final signedUrl = hasLocal ? null : await _signedAudioUrl(url!);
      try {
        await p.play(hasLocal ? DeviceFileSource(f.path) : UrlSource(signedUrl!));
      } catch (error) {
        if (!hasLocal || signedUrl == null) rethrow;
        await p.stop();
        await p.play(UrlSource(signedUrl));
      }
      await p.setPlaybackRate(speed);
    }
  }

  void _cycleSpeed() {
    setState(() => speed = speed == 1.0 ? 1.5 : (speed == 1.5 ? 2.0 : 1.0));
    prefs.setDouble('speed', speed);
    player?.setPlaybackRate(speed);
  }

  /// ✓ enviado · ✓✓ visto · ✓✓✓ escuchado (azul).
  Widget _ticks() {
    final heard = widget.m['heard_at'] != null;
    final seen = widget.m['seen_at'] != null;
    final c = heard ? Colors.lightBlueAccent : Colors.white60;
    if (heard) {
      return SizedBox(
        width: 26,
        child: Stack(
          children: [
            Icon(Icons.done_all, size: 14, color: c),
            Positioned(left: 9, child: Icon(Icons.done, size: 14, color: c)),
          ],
        ),
      );
    }
    return Icon(seen ? Icons.done_all : Icons.done, size: 14, color: c);
  }

  @override
  Widget build(BuildContext context) {
    final m = widget.m;
    final t = DateTime.parse(m['created_at'] as String).toLocal();
    final time = '${p2(t.hour)}:${p2(t.minute)}';
    final screenW = MediaQuery.of(context).size.width;
    final maxMs = max(dur.inMilliseconds, 1).toDouble();
    final unheard = isAudio && !mine && !isHeard(id);
    final imp = m['important'] == true;
    final blinkNow = imp && isAudio && !mine && !isHeard(id);
    final expired = isAudio && m['audio_url'] == null && !localIds.contains(id);
    final waitingReq = expired && waitingIds().contains(id);
    final unavailReq = expired && !waitingReq && unavailableIds().contains(id);

    // Todos los audios miden lo mismo, dure lo que dure
    final audioW = min(screenW * 0.7, 290.0);
    final sizeLabel = isAudio
        ? fmtBytes(audioBytes(m))
        : fmtBytes(utf8.encode('${m['body'] ?? ''}').length);

    final bg = bubbleColor(m['topic_id'] as String, mine);
    final radius = BorderRadius.only(
      topLeft: Radius.circular(mine ? 14 : 3),
      topRight: Radius.circular(mine ? 3 : 14),
      bottomLeft: const Radius.circular(14),
      bottomRight: const Radius.circular(14),
    );

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onLongPress: widget.onToggle,
      onTap: widget.selecting ? widget.onToggle : widget.onTap,
      onHorizontalDragUpdate: widget.onReply == null || widget.selecting
          ? null
          : (d) => setState(() => _dx = (_dx + d.delta.dx).clamp(0.0, 70.0)),
      onHorizontalDragEnd: widget.onReply == null || widget.selecting
          ? null
          : (_) {
              final go = _dx > 45;
              setState(() => _dx = 0);
              if (go) widget.onReply!();
            },
      onHorizontalDragCancel: () => setState(() => _dx = 0),
      child: Container(
        color: widget.selected || widget.highlight
            ? kAccent.withValues(alpha: 0.28)
            : Colors.transparent,
        transform: Matrix4.translationValues(_dx, 0, 0),
        child: AbsorbPointer(
          absorbing: widget.selecting,
          child: Align(
            alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
            child: Blink(
              active: blinkNow,
              builder: (context, bt) => Container(
              margin: EdgeInsets.only(
                top: 3,
                bottom: 3,
                left: mine ? 48 : 0,
                right: mine ? 0 : 48,
              ),
              padding: const EdgeInsets.fromLTRB(8, 6, 10, 4),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: radius,
                border: imp
                    ? Border.all(
                        color: blinkNow
                            ? Color.lerp(
                                Colors.redAccent.withValues(alpha: 0.25), Colors.redAccent, bt)!
                            : Colors.redAccent,
                        width: 2)
                    : unheard
                        ? Border.all(
                            color: Colors.redAccent.withValues(alpha: 0.7), width: 1.2)
                        : null,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (imp)
                    const Align(
                      alignment: Alignment.centerLeft,
                      child: Padding(
                        padding: EdgeInsets.only(left: 2, bottom: 2),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.priority_high, color: Colors.redAccent, size: 16),
                            Text('MUY IMPORTANTE',
                                style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold,
                                    color: Colors.redAccent)),
                          ],
                        ),
                      ),
                    ),
                  if (widget.quote != null)
                    GestureDetector(
                      onTap: widget.onQuoteTap,
                      child: Container(
                        width: isAudio ? audioW : null,
                        margin: const EdgeInsets.only(bottom: 4),
                        padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
                        decoration: BoxDecoration(
                          color: Colors.black26,
                          borderRadius: BorderRadius.circular(6),
                          border: const Border(
                              left: BorderSide(color: kAccent, width: 3)),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (widget.quote!.$1.isNotEmpty)
                              Text(widget.quote!.$1,
                                  style: const TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.bold,
                                      color: kAccent)),
                            ConstrainedBox(
                              constraints: BoxConstraints(maxWidth: screenW * 0.6),
                              child: Text(widget.quote!.$2,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                      fontSize: 12, color: Colors.white70)),
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (unheard)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Container(
                        margin: const EdgeInsets.only(left: 2, bottom: 5),
                        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                        decoration: BoxDecoration(
                          color: Colors.redAccent.withValues(alpha: 0.18),
                          border: Border.all(color: Colors.redAccent, width: 1.4),
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.mark_email_unread, color: Colors.redAccent, size: 15),
                            SizedBox(width: 5),
                            Text('NO ESCUCHADO', style: TextStyle(
                              color: Colors.redAccent, fontSize: 11,
                              fontWeight: FontWeight.w900, letterSpacing: 0.6,
                            )),
                          ],
                        ),
                      ),
                    ),
                  if (expired)
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: screenW * 0.68),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            onPressed: waitingReq ? null : widget.onRequest,
                            icon: Icon(waitingReq
                                ? Icons.hourglass_top
                                : Icons.download_for_offline),
                            iconSize: 34,
                            padding: EdgeInsets.zero,
                            constraints:
                                const BoxConstraints(minWidth: 40, minHeight: 40),
                          ),
                          Flexible(
                            child: Text(
                              waitingReq
                                  ? 'Esperando a que te lo reenvíen…'
                                  : unavailReq
                                      ? 'Tu amigo no lo tenía · toca para pedirlo otra vez'
                                      : 'Audio no descargado · toca para pedirlo',
                              style: const TextStyle(
                                  fontSize: 13, color: Colors.white70),
                            ),
                          ),
                        ],
                      ),
                    )
                  else if (isAudio)
                    SizedBox(
                      width: audioW,
                      child: Row(
                        children: [
                          IconButton(
                            onPressed: _toggle,
                            color: blinkNow
                                ? Color.lerp(Colors.white, Colors.redAccent, bt)
                                : null,
                            icon: Icon(
                                playing ? Icons.pause_circle : Icons.play_circle),
                            iconSize: 36,
                            padding: EdgeInsets.zero,
                            constraints:
                                const BoxConstraints(minWidth: 40, minHeight: 40),
                          ),
                          Expanded(
                            child: SliderTheme(
                              data: SliderTheme.of(context).copyWith(
                                trackHeight: 3,
                                thumbColor: (isHeard(id) || playing)
                                    ? Theme.of(context).colorScheme.primary
                                    : Colors.grey,
                                thumbShape: const RoundSliderThumbShape(
                                    enabledThumbRadius: 6),
                                overlayShape: const RoundSliderOverlayShape(
                                    overlayRadius: 12),
                              ),
                              child: Slider(
                                value: pos.inMilliseconds.toDouble().clamp(0, maxMs),
                                max: maxMs,
                                onChanged: (v) => player
                                    ?.seek(Duration(milliseconds: v.round())),
                              ),
                            ),
                          ),
                          InkWell(
                            onTap: _cycleSpeed,
                            borderRadius: BorderRadius.circular(12),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 6, vertical: 4),
                              child: Text(
                                '${speed == speed.roundToDouble() ? speed.toInt() : speed}x',
                                style: const TextStyle(
                                    fontSize: 13, fontWeight: FontWeight.bold),
                              ),
                            ),
                          ),
                        ],
                      ),
                    )
                  else
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: screenW * 0.72),
                      child: Text(
                        '${m['body'] ?? (m['remote_deleted_at'] != null ? 'Contenido antiguo no disponible en la nube' : '')}',
                        style: const TextStyle(fontSize: 16),
                      ),
                    ),
                  if (isAudio && !expired) ...[
                    SizedBox(
                      width: audioW,
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          onPressed: _transcribing ? null : _transcribeAudio,
                          style: TextButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                            minimumSize: const Size(0, 30),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          icon: _transcribing
                              ? const SizedBox(
                                  width: 14, height: 14,
                                  child: CircularProgressIndicator(strokeWidth: 2),
                                )
                              : Icon(
                                  _transcription == null
                                      ? Icons.text_snippet
                                      : (_transcriptionExpanded ? Icons.expand_less : Icons.expand_more),
                                  size: 17,
                                ),
                          label: Text(
                            _transcribing
                                ? 'Preparando Tiny… ${(_transcriptionProgress * 100).round()}%'
                                : _transcription == null
                                    ? 'Transcribir'
                                    : (_transcriptionExpanded ? 'Ocultar transcripción' : 'Ver transcripción'),
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                      ),
                    ),
                    if (_transcription != null && _transcriptionExpanded)
                      Container(
                        width: audioW,
                        alignment: Alignment.centerLeft,
                        margin: const EdgeInsets.only(left: 4, bottom: 5),
                        padding: const EdgeInsets.all(9),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: SelectableText(
                          _transcription!,
                          style: const TextStyle(fontSize: 13, height: 1.35),
                        ),
                      ),
                  ],
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        isAudio
                            ? '${fmt(pos.inSeconds)} / ${fmt(dur.inSeconds)} · $sizeLabel · $time'
                            : '$sizeLabel · $time',
                        style: const TextStyle(fontSize: 11, color: Colors.white60),
                      ),
                      if (widget.pending) ...[
                        const SizedBox(width: 4),
                        const Icon(Icons.schedule, size: 13, color: Colors.white60),
                      ] else if (mine) ...[
                        const SizedBox(width: 4),
                        _ticks(),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            ),
          ),
        ),
      ),
    );
  }
}
