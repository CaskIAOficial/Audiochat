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
import 'package:receive_sharing_intent/receive_sharing_intent.dart';
import 'package:share_plus/share_plus.dart' show SharePlus, ShareParams;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:video_player/video_player.dart';
import 'package:video_trimmer/video_trimmer.dart';
import 'package:saver_gallery/saver_gallery.dart';
import 'package:whisper_ggml/whisper_ggml.dart';
import 'call_service.dart';
import 'reminders.dart';
import 'media_service.dart';

const _supabaseUrl = String.fromEnvironment('SUPABASE_URL');
const _supabaseKey = String.fromEnvironment('SUPABASE_ANON_KEY');
const _buildNumber = int.fromEnvironment('BUILD_NUMBER', defaultValue: 0);
const _releasesApi =
    'https://api.github.com/repos/CaskIAOficial/Audiochat/releases/latest';
// Versión disponible en GitHub; null cuando el móvil ya está actualizado.
final ValueNotifier<int?> _availableUpdateVersion = ValueNotifier<int?>(null);
const _storageLimit = 1024 * 1024 * 1024; // 1 GB del plan gratuito de Supabase
const _maxVideoUploadBytes = 45 * 1000 * 1000; // 45 MB decimales exactos
const _whatsappImportLabel = 'Importado de WhatsApp';
const _defaultRetention = 20; // días que un audio está en el servidor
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
/// Pasa un audio grabado a texto con Whisper (para crear recordatorios por voz).
Future<String> _transcribeFileForReminder(String path) async {
  await _ensureWhisperTinyModel();
  final result = await _whisperController.transcribe(
    model: WhisperModel.tiny,
    audioPath: path,
    lang: 'es',
  );
  final text = result?.transcription.text.trim() ?? '';
  if (text.isEmpty) throw StateError('No se oyó nada');
  return text;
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
    await _rememberPushNotification(backgroundPrefs, topicId, messageId.isEmpty ? (data['alert_id'] ?? '') : messageId);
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

/// Identidad visual estable del participante. El device_id solo sirve para
/// operaciones técnicas; nunca debe decidir el lado de un mensaje histórico.
bool isMineMessage(Map<String, dynamic> message) {
  final currentUserId = sb.auth.currentUser?.id;
  final senderUserId = message['sender_user_id']?.toString();
  if (currentUserId != null && senderUserId != null && senderUserId.isNotEmpty) {
    return senderUserId == currentUserId;
  }
  final ownName = myName.trim().toLowerCase();
  final senderName = (message['sender_name'] ?? message['sender'] ?? '')
      .toString().trim().toLowerCase();
  if (ownName.isNotEmpty && senderName.isNotEmpty && ownName == senderName) {
    return true;
  }
  return message['sender_id'] == deviceId ||
      message['sender_device_id'] == deviceId;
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
        if (r['requester_id'] == deviceId &&
            (r['status'] == 'pending' || r['status'] == 'accepted'))
          ..._idList(r['message_ids']),
    };

/// Audios que pedí y el otro ya no tenía.
Set<String> unavailableIds() => {
      for (final r in requestsNotifier.value)
        if (r['requester_id'] == deviceId && r['status'] == 'done')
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
    unawaited(_cancelPushNotificationsForMessages(values));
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

final _dlQueue = <Map<String, dynamic>>[];
final _dlQueued = <String>{};
bool _dlRunning = false;
const _audioDownloadRetryKey = 'audiochat_audio_download_retry_v1';
const int _maxAudioDownloadAttempts = 6;

Future<Map<String, dynamic>> _audioDownloadRetryState() async {
  final raw = prefs.getString(_audioDownloadRetryKey);
  if (raw == null || raw.isEmpty) return <String, dynamic>{};
  try { return Map<String, dynamic>.from(jsonDecode(raw) as Map); }
  catch (_) { return <String, dynamic>{}; }
}

Future<bool> _audioDownloadRetryAllowed(String id) async {
  final state = await _audioDownloadRetryState();
  final entry = state[id];
  if (entry is! Map) return true;
  final attempts = (entry['attempts'] as num?)?.toInt() ?? 0;
  final nextAt = (entry['nextAt'] as num?)?.toInt() ?? 0;
  final now = DateTime.now().millisecondsSinceEpoch;
  if (attempts >= _maxAudioDownloadAttempts) {
    if (now < nextAt) return false;
    state[id] = <String, dynamic>{'attempts': 0, 'nextAt': 0};
    await prefs.setString(_audioDownloadRetryKey, jsonEncode(state));
    return true;
  }
  return now >= nextAt;
}

Future<void> _recordAudioDownloadFailure(String id) async {
  final state = await _audioDownloadRetryState();
  final old = state[id] is Map
      ? Map<String, dynamic>.from(state[id] as Map)
      : <String, dynamic>{};
  final attempts = ((old['attempts'] as num?)?.toInt() ?? 0) + 1;
  const delaysMinutes = <int>[1, 5, 20, 60, 360, 1440];
  final delayIndex = (attempts - 1).clamp(0, delaysMinutes.length - 1).toInt();
  old['attempts'] = attempts;
  old['nextAt'] = DateTime.now().millisecondsSinceEpoch +
      delaysMinutes[delayIndex] * 60000;
  state[id] = old;
  if (state.length > 1000) {
    final ordered = state.entries.toList()
      ..sort((a, b) => ((a.value as Map)['nextAt'] as num? ?? 0)
          .compareTo((b.value as Map)['nextAt'] as num? ?? 0));
    for (final entry in ordered.take(state.length - 1000)) {
      state.remove(entry.key);
    }
  }
  await prefs.setString(_audioDownloadRetryKey, jsonEncode(state));
}

Future<void> _clearAudioDownloadFailure(String id) async {
  final state = await _audioDownloadRetryState();
  if (state.remove(id) != null) {
    await prefs.setString(_audioDownloadRetryKey, jsonEncode(state));
  }
}

/// Descarga el audio al móvil (como WhatsApp), de uno en uno y sin
/// repetir una descarga que ya terminó o reintentar continuamente un fallo.
void enqueueDownload(Map<String, dynamic> m) {
  final id = m['id'] as String;
  if (m['kind'] != 'audio' || m['audio_url'] == null) return;
  if (localIds.contains(id) || _dlQueued.contains(id)) return;
  _dlQueued.add(id);
  _dlQueue.add(m);
  unawaited(_pumpDownloads());
}

Future<void> _pumpDownloads() async {
  if (_dlRunning) return;
  _dlRunning = true;
  try {
    while (_dlQueue.isNotEmpty) {
      final m = _dlQueue.removeAt(0);
      final id = m['id'] as String;
      try {
        final dst = await localFile(id);
        if (await dst.exists() && await dst.length() > 0) {
          localIds.add(id);
          localTick.value++;
          await _clearAudioDownloadFailure(id);
          continue;
        }
        if (!await _audioDownloadRetryAllowed(id)) continue;
        await _download(id, m['audio_url'] as String);
        await _clearAudioDownloadFailure(id);
      } catch (_) {
        try { await _recordAudioDownloadFailure(id); } catch (_) {}
      } finally {
        _dlQueued.remove(id);
      }
    }
  } finally {
    _dlRunning = false;
    if (_dlQueue.isNotEmpty) unawaited(_pumpDownloads());
  }
}

/// Convierte las URLs históricas de Storage en URLs firmadas cuando el
/// objeto pertenece al bucket privado "audios". La URL guardada en messages
/// sigue siendo estable; la URL firmada solo vive durante la reproducción/
/// descarga y nunca se persiste.
Future<String> _resolveAudioPlaybackUrl(String url) async {
  final uri = Uri.tryParse(url);
  if (uri == null) return url;
  final segments = uri.pathSegments;
  final objectIndex = segments.indexOf('object');
  if (objectIndex < 0 || objectIndex + 3 >= segments.length) return url;
  final accessType = segments[objectIndex + 1];
  final bucket = segments[objectIndex + 2];
  if (bucket != 'audios' ||
      !{'public', 'authenticated', 'sign'}.contains(accessType)) {
    return url;
  }
  final storagePath = segments.skip(objectIndex + 3).join('/');
  if (storagePath.isEmpty) return url;
  return sb.storage.from('audios').createSignedUrl(storagePath, 3600);
}

Future<void> _download(String id, String url) async {
  final dst = await localFile(id);
  if (await dst.exists()) {
    if (await dst.length() > 0) {
      localIds.add(id);
      return;
    }
    // Solo se retira un archivo vacío/incompleto; nunca una copia descargada.
    await dst.delete();
  }
  final part = File('${dst.path}.part');
  final client = HttpClient();
  try {
    final resolvedUrl = await _resolveAudioPlaybackUrl(url);
    final req = await client.getUrl(Uri.parse(resolvedUrl));
    final res = await req.close().timeout(const Duration(seconds: 60));
    if (res.statusCode != 200) {
      await res.drain();
      throw HttpException('HTTP ${res.statusCode}');
    }
    await res.pipe(part.openWrite());
    if (await part.length() <= 0) throw const HttpException('Audio vacío');
    await part.rename(dst.path);
    localIds.add(id);
    localTick.value++;
  } finally {
    client.close(force: true);
    if (await part.exists()) {
      try { await part.delete(); } catch (_) {}
    }
  }
}

Future<bool> _urlAlive(String url) async {
  final client = HttpClient();
  try {
    final resolvedUrl = await _resolveAudioPlaybackUrl(url);
    final req = await client.headUrl(Uri.parse(resolvedUrl));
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

String _pushNotificationIdsKey(String topicId) => 'push_notification_ids_$topicId';

Future<void> _rememberPushNotification(SharedPreferences storage, String topicId, String messageId) async {
  if (topicId.isEmpty || messageId.isEmpty) return;
  final key = _pushNotificationIdsKey(topicId);
  final ids = storage.getStringList(key) ?? <String>[];
  if (!ids.contains(messageId)) ids.add(messageId);
  if (ids.length > 1000) ids.removeRange(0, ids.length - 1000);
  await storage.setStringList(key, ids);
}

/// Retira las alertas especiales asociadas a mensajes que ya se han leído.
Future<void> _cancelPushNotificationsForMessages(Iterable<String> messageIds) async {
  final targets = messageIds.toSet();
  if (targets.isEmpty) return;
  // También cancela IDs de versiones anteriores que aún no guardaban el registro local.
  for (final id in targets) {
    await notifier.cancel(_stableNotificationId(id));
  }
  for (final key in prefs.getKeys().where((k) => k.startsWith('push_notification_ids_')).toList()) {
    final ids = prefs.getStringList(key) ?? <String>[];
    final removed = ids.where(targets.contains).toList();
    if (removed.isEmpty) continue;
    for (final id in removed) {
      await notifier.cancel(_stableNotificationId(id));
    }
    ids.removeWhere(targets.contains);
    if (ids.isEmpty) {
      await prefs.remove(key);
    } else {
      await prefs.setStringList(key, ids);
    }
  }
}

/// Al entrar en un tema se limpian todas sus alertas antiguas, incluidas las urgentes.
Future<void> _cancelPushNotificationsForTopic(String topicId) async {
  final key = _pushNotificationIdsKey(topicId);
  final ids = prefs.getStringList(key) ?? <String>[];
  for (final id in ids) {
    await notifier.cancel(_stableNotificationId(id));
  }
  await prefs.remove(key);
}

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
      if (sb.auth.currentUser?.id != null)
        'sender_user_id': sb.auth.currentUser!.id,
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
    if (sb.auth.currentUser?.id != null)
      'sender_user_id': sb.auth.currentUser!.id,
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
        content: Text('Tienes la v$_buildNumber. Se descargará el APK y '
            'solo tendrás que abrirlo para instalar.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Ahora no')),
          FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Descargar')),
        ],
      ),
    );
    if (ok == true) {
      await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
    }
  } catch (e) {
    if (context.mounted && !silent) snack(context, 'Error al buscar actualización: $e');
  }
}

// ───────────────────────── Importar copia de seguridad ─────────────────────────

/// Elige un .zip de copia de seguridad y restaura audios, no escuchados,
/// código, nombre e identidad. Devuelve true si se restauró.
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
    final d = j['device'] as String?;
    if (r == null || n == null || d == null) {
      throw Exception('La copia está incompleta');
    }
    await prefs.setString('room', r);
    await prefs.setString('name', n);
    await prefs.setString('device', d); // así tus mensajes siguen siendo tuyos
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
    await loadLocalIds().timeout(const Duration(seconds: 20));
    return true;
  } finally {
    try {
      await outDir.delete(recursive: true);
      await zipTmp.delete();
    } catch (_) {}
  }
}

final ValueNotifier<bool> _startupReady = ValueNotifier<bool>(false);
final ValueNotifier<String?> _startupError = ValueNotifier<String?>(null);

class StartupGate extends StatelessWidget {
  const StartupGate({super.key});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: _startupReady,
    builder: (context, ready, _) {
      if (ready) return const App();
      return MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData.dark(),
        home: Scaffold(
          backgroundColor: const Color(0xFF101010),
          body: SafeArea(
            child: Center(
              child: ValueListenableBuilder<String?>(
                valueListenable: _startupError,
                builder: (context, error, _) => Padding(
                  padding: const EdgeInsets.all(28),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.graphic_eq, size: 64),
                      const SizedBox(height: 18),
                      const Text('Audiochat', style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold)),
                      const SizedBox(height: 12),
                      if (error == null) ...[
                        const CircularProgressIndicator(),
                        const SizedBox(height: 14),
                        const Text('Preparando la aplicación…'),
                      ] else
                        Text(error, textAlign: TextAlign.center),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Mostrar una primera pantalla Flutter inmediatamente: el splash nativo
  // no debe quedarse visible mientras se inicializan servicios opcionales.
  runApp(const StartupGate());
  try {
    await _initializeAudiochat();
  } catch (error, stack) {
    debugPrint('Audiochat: error durante el arranque: $error\\n$stack');
    _startupError.value = 'No se pudo completar el inicio. Cierra y vuelve a abrir la aplicación. Detalle: $error';
  }
}

Future<void> _initializeAudiochat() async {
  // Whisper Tiny se prepara bajo demanda al pulsar «Transcribir».
  // Así el modelo de 77,7 MB no consume I/O durante el arranque normal.
  prefs = await SharedPreferences.getInstance().timeout(const Duration(seconds: 20));
  final savedUpdateVersion = prefs.getInt('available_update_version');
  if (savedUpdateVersion != null && savedUpdateVersion > _buildNumber) {
    _availableUpdateVersion.value = savedUpdateVersion;
  } else {
    _availableUpdateVersion.value = null;
    await prefs.remove('available_update_version');
  }
  // Un proceso nuevo significa que la app se cerró por completo: no restaurar
  // el último tema ni reanudar automáticamente el audio de la sesión anterior.
  // El plugin debe inicializarse antes de llamar a cancel(): en Android,
  // cancel() consulta las notificaciones programadas y puede fallar si no está inicializado.
  await notifier.initialize(
    const InitializationSettings(
      android: AndroidInitializationSettings('@mipmap/ic_launcher'),
    ),
    onDidReceiveBackgroundNotificationResponse: reminderBackgroundResponse,
    onDidReceiveNotificationResponse: (response) {
      if (response.payload?.startsWith('rem:') == true) {
        unawaited(Reminders.handleResponse(response));
        return;
      }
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
  await _clearSavedPlayback();
  await notifier.cancel(_playerNotificationId);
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
  await Supabase.initialize(url: cleanUrl, anonKey: _supabaseKey.trim()).timeout(const Duration(seconds: 20));
  // La interfaz principal ya dispone de preferencias, rutas locales y Supabase.
  // Firebase y las notificaciones continúan inicializándose sin bloquear el primer render.
  _startupReady.value = true;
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
  try {
    await Reminders.init();
  } catch (e) {
    debugPrint('Audiochat recordatorios: $e');
  }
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
      // El probador web puede enviar una notificación normal al propio móvil
      // para comprobar el canal incluso con Audiochat abierto.
      if (data['test_self'] == 'true' && alertType == 'message' && topicId.isNotEmpty) {
        unawaited(notifier.show(
          _stableNotificationId(data['alert_id'] ?? '${topicId}_test_message'),
          data['notification_title'] ?? 'Chat',
          data['notification_body'] ?? 'Notificación normal de prueba',
          const NotificationDetails(
            android: AndroidNotificationDetails(
              'mensajes',
              'Mensajes',
              channelDescription: 'Avisos de mensajes y audios nuevos',
              importance: Importance.high,
              priority: Priority.high,
            ),
          ),
          payload: topicId,
        ));
        return;
      }
      // En modo prueba individual, mostrar siempre las alertas especiales,
      // incluso si el usuario tiene abierto el mismo tema en primer plano.
      // Así el probador puede comprobar los cuatro canales sin necesitar otro móvil.
      final isSpecialAlert = alertType == 'buzz' ||
          alertType == 'important' || alertType == 'topic_important';
      if (data['test_self'] == 'true' &&
          topicId.isNotEmpty && isSpecialAlert) {
        unawaited(_rememberPushNotification(prefs, topicId, data['message_id']?.toString() ?? data['alert_id']?.toString() ?? ''));
        unawaited(showSpecialAlert(
          alertType: alertType!,
          alertId: data['alert_id'] ?? '${topicId}_${alertType}',
          topicId: topicId,
          title: data['notification_title'] ??
              (alertType == 'buzz'
                  ? '‼️ ZUMBADOR'
                  : alertType == 'topic_important'
                      ? '❗ IMPORTANTE'
                      : '❗ MUY IMPORTANTE'),
          body: data['notification_body'] ??
              (alertType == 'buzz'
                  ? 'Te están llamando a este tema'
                  : alertType == 'topic_important'
                      ? 'Aviso del tema Importante'
                      : 'Mensaje muy importante'),
        ));
        return;
      }
      // En uso normal, silencia únicamente el tema que el usuario está leyendo.
      if (topicId.isNotEmpty && topicId != openTopicId && isSpecialAlert) {
        unawaited(_rememberPushNotification(prefs, topicId, data['message_id']?.toString() ?? data['alert_id']?.toString() ?? ''));
        unawaited(showSpecialAlert(
          alertType: alertType!,
          alertId: data['alert_id'] ?? '${topicId}_${alertType}',
          topicId: topicId,
          title: data['notification_title'] ??
              (alertType == 'buzz'
                  ? '‼️ ZUMBADOR'
                  : alertType == 'topic_important'
                      ? '❗ IMPORTANTE'
                      : '❗ MUY IMPORTANTE'),
          body: data['notification_body'] ??
              (alertType == 'buzz'
                  ? 'Te están llamando a este tema'
                  : alertType == 'topic_important'
                      ? 'Aviso del tema Importante'
                      : 'Mensaje muy importante'),
        ));
      }    });
    try {
      await FirebaseMessaging.instance.requestPermission(
        alert: true, badge: true, sound: true,
      );
    } catch (e) {
      debugPrint('Audiochat: no se pudo solicitar permiso FCM: $e');
    }
    unawaited(registerCurrentDeviceForPush());
  }
}

class App extends StatefulWidget {
  const App({super.key});
  @override
  State<App> createState() => _AppState();
}

class _AppState extends State<App> with WidgetsBindingObserver {
  bool get logged => room.isNotEmpty && myName.isNotEmpty;
  void refresh() => setState(() {});

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    CallService.instance.onCallLog = (topic, text) => enqueueText(topic, text);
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
        builder: (context, child) => CallHost(
          room: logged ? room : '',
          deviceId: logged ? deviceId : '',
          name: myName,
          child: child ?? const SizedBox.shrink(),
        ),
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
  final codeC = TextEditingController(text: room);
  final nameC = TextEditingController(text: myName);
  bool importing = false;

  Future<void> _enter() async {
    final code = codeC.text.trim().toLowerCase();
    final name = nameC.text.trim();
    if (code.length < 4 || name.isEmpty) {
      snack(context, 'Pon un nombre y un código de al menos 4 caracteres');
      return;
    }
    await prefs.setString('room', code);
    await prefs.setString('name', name);
    unawaited(registerCurrentDeviceForPush());
    widget.onDone();
  }

  Future<void> _import() async {
    setState(() => importing = true);
    try {
      if (await importBackup()) widget.onDone();
    } catch (e) {
      if (mounted) snack(context, 'No se pudo importar: $e');
    } finally {
      if (mounted) setState(() => importing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.graphic_eq, size: 72),
              const SizedBox(height: 12),
              Text('Audios por temas',
                  style: Theme.of(context).textTheme.headlineSmall),
              const SizedBox(height: 28),
              TextField(
                controller: nameC,
                decoration: const InputDecoration(
                    labelText: 'Tu nombre', border: OutlineInputBorder()),
              ),
              const SizedBox(height: 14),
              TextField(
                controller: codeC,
                decoration: const InputDecoration(
                  labelText: 'Código secreto (el mismo que tu amigo)',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 20),
              SizedBox(
                width: double.infinity,
                child: FilledButton(onPressed: _enter, child: const Text('Entrar')),
              ),
              const SizedBox(height: 12),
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
  StreamSubscription<List<SharedMediaFile>>? _shareSubscription;
  final List<SharedMediaFile> _pendingSharedAudio = [];
  final Set<String> _handledSharedAudioPaths = {};
  bool _shareImportDialogOpen = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _localTopicOrder = prefs.getStringList('topic_order_$room') ?? <String>[];
    _shareSubscription = ReceiveSharingIntent.instance.getMediaStream().listen(
      _receiveSharedMedia,
      onError: (Object error) => debugPrint('Audiochat: error al recibir audio compartido: $error'),
    );
    unawaited(ReceiveSharingIntent.instance.getInitialMedia().then((items) {
      if (items.isNotEmpty) _receiveSharedMedia(items);
    }).catchError((Object error) {
      debugPrint('Audiochat: no se pudo leer el audio compartido al iniciar: $error');
    }));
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
        _promptNextSharedAudioImport();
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
          if (r['requester_id'] == deviceId) continue;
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
          if (r['requester_id'] != deviceId || seen.contains(rid)) continue;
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
    final data = sorted(raw);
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
      enqueueDownload(m); // guarda el audio en el móvil
    }
    _maybeCleanup();
    _processRequests();
  }

  Future<void> _syncAllMedia() async {
    if (_mediaSyncRunning || room.isEmpty || topics.isEmpty) return;
    _mediaSyncRunning = true;
    try {
      for (final topic in topics) {
        if (!mounted) break;
        try {
          final result = await mediaService.list(room, deviceId, '${topic['id']}', senderName: myName);
          mediaUsedBytes.value = (result['used_bytes'] as num?)?.toInt() ?? mediaUsedBytes.value;
          mediaQuotaBytes.value = (result['quota_bytes'] as num?)?.toInt() ?? mediaQuotaBytes.value;
          final events = ((result['events'] as List?) ?? const [])
              .map((e) => Map<String, dynamic>.from(e as Map));
          final seenKey = 'media_events_seen_$room';
          final seen = (prefs.getStringList(seenKey) ?? <String>[]).toSet();
          for (final event in events) {
            final eventId = '${event['id']}';
            if (!seen.add(eventId)) continue;
            if (event['event_type'] == 'storage_warning') {
              toast('Aviso: el almacenamiento de fotos y vídeos se acerca al 90 %.');
            } else if (event['event_type'] == 'cleanup_completed' ||
                event['event_type'] == 'manual_cleanup_completed') {
              toast('Limpieza multimedia realizada. Las copias del móvil siguen guardadas.');
            } else if (event['event_type'] == 'uploads_paused') {
              toast('Almacenamiento multimedia lleno: las nuevas subidas están pausadas.');
            }
          }
          await prefs.setStringList(seenKey, seen.toList().length > 200
              ? seen.toList().sublist(seen.length - 200) : seen.toList());
          final items = ((result['items'] as List?) ?? const [])
              .map((e) => Map<String, dynamic>.from(e as Map));
          for (final item in items) {
            try {
              await mediaService.downloadAndAcknowledge(
                item: item, room: room, deviceId: deviceId,
              );
            } catch (e) {
              debugPrint('Audiochat multimedia: descarga automática pendiente: $e');
            }
          }
        } catch (e) {
          debugPrint('Audiochat multimedia: sincronización pendiente: $e');
        }
      }
    } finally {
      _mediaSyncRunning = false;
    }
  }

  Future<void> _maybeCleanup() async {
    if (cleaning || firstLoad) return;
    cleaning = true;
    try {
      final n = await cleanupExpired(messages, retention);
      if (n > 0 && mounted) setState(() {});
    } catch (_) {
    } finally {
      cleaning = false;
    }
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
    _shareSubscription?.cancel();
    super.dispose();
  }

  void _receiveSharedMedia(List<SharedMediaFile> items) {
    for (final item in items) {
      final path = item.path;
      final lower = path.toLowerCase();
      final mime = (item.mimeType ?? '').toLowerCase();
      final isAudio = mime.startsWith('audio/') ||
          lower.endsWith('.m4a') || lower.endsWith('.mp3') ||
          lower.endsWith('.aac') || lower.endsWith('.wav') ||
          lower.endsWith('.ogg') || lower.endsWith('.opus') ||
          lower.endsWith('.3gp') || lower.endsWith('.amr');
      if (isAudio && path.isNotEmpty &&
          !_handledSharedAudioPaths.contains(path) &&
          !_pendingSharedAudio.any((e) => e.path == path)) {
        _pendingSharedAudio.add(item);
      }
    }
    _promptNextSharedAudioImport();
  }

  void _promptNextSharedAudioImport() {
    if (!mounted || !topicsLoaded || _shareImportDialogOpen ||
        _pendingSharedAudio.isEmpty) return;
    _shareImportDialogOpen = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_importNextSharedAudio());
      else _shareImportDialogOpen = false;
    });
  }

  Future<void> _importNextSharedAudio() async {
    if (!mounted || _pendingSharedAudio.isEmpty) {
      _shareImportDialogOpen = false;
      return;
    }
    final shared = _pendingSharedAudio.removeAt(0);
    final source = File(shared.path);
    if (!await source.exists() || await source.length() <= 0) {
      if (mounted) snack(context, 'WhatsApp no ha entregado un archivo de audio válido');
      ReceiveSharingIntent.instance.reset();
      _shareImportDialogOpen = false;
      _promptNextSharedAudioImport();
      return;
    }

    final dedicated = topics.where((t) =>
      (t['name'] ?? '').toString().trim().toLowerCase() == 'importados de whatsapp').toList();
    final initialTopic = dedicated.isNotEmpty
        ? dedicated.first['id'].toString()
        : (topics.isNotEmpty ? topics.first['id'].toString() : '');
    final senderGuess = messages.where((m) => !isMineMessage(m))
        .map((m) => (m['sender_name'] ?? '').toString().trim())
        .where((name) => name.isNotEmpty).toList();
    final senderController = TextEditingController(
      text: senderGuess.isEmpty ? 'Amigo' : senderGuess.last,
    );
    String selectedTopic = initialTopic;
    const createDedicatedTopic = '__create_imported_whatsapp__';
    final result = await showDialog<Map<String, String>?>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          title: const Text('Importar audio de WhatsApp'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('El audio aparecerá como recibido de tu amigo. Elige el tema donde guardarlo.'),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                value: selectedTopic,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Tema de destino'),
                items: [
                  for (final topic in topics)
                    DropdownMenuItem<String>(
                      value: topic['id'].toString(),
                      child: Text('${topic['emoji'] ?? '💬'} ${topic['name']}'),
                    ),
                  if (dedicated.isEmpty)
                    const DropdownMenuItem<String>(
                      value: createDedicatedTopic,
                      child: Text('＋ Crear «Importados de WhatsApp»'),
                    ),
                ],
                onChanged: (value) => setDialogState(() => selectedTopic = value ?? selectedTopic),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: senderController,
                decoration: const InputDecoration(labelText: 'Nombre de tu amigo en WhatsApp'),
                textCapitalization: TextCapitalization.words,
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Cancelar'),
            ),
            FilledButton(
              onPressed: () {
                final sender = senderController.text.trim();
                if (sender.isEmpty || selectedTopic.isEmpty) return;
                if (myName.trim().isNotEmpty && sender.toLowerCase() == myName.trim().toLowerCase()) {
                  snack(dialogContext, 'Escribe el nombre de tu amigo, no tu propio nombre');
                  return;
                }
                Navigator.pop(dialogContext, {
                  'topic': selectedTopic,
                  'sender': sender,
                });
              },
              child: const Text('Importar audio'),
            ),
          ],
        ),
      ),
    );
    senderController.dispose();
    if (!mounted) return;
    if (result == null) {
      _handledSharedAudioPaths.add(shared.path);
      ReceiveSharingIntent.instance.reset();
      _shareImportDialogOpen = false;
      _promptNextSharedAudioImport();
      return;
    }

    try {
      var topicId = result['topic']!;
      if (topicId == createDedicatedTopic) {
        final inserted = await sb.from('topics').insert({
          'room': room,
          'name': 'Importados de WhatsApp',
          'emoji': '🟢',
        }).select('id,name,emoji').single();
        topicId = inserted['id'].toString();
        if (mounted) setState(() => topics = sorted([...topics, Map<String, dynamic>.from(inserted)]));
      }
      await _saveWhatsAppAudio(
        source: source,
        topicId: topicId,
        senderName: result['sender']!,
        mimeType: shared.mimeType,
      );
      _handledSharedAudioPaths.add(shared.path);
      if (mounted) snack(context, 'Audio importado en el tema seleccionado');
    } catch (error) {
      if (mounted) snack(context, 'No se pudo importar el audio. El original de WhatsApp no se ha modificado: $error');
    } finally {
      _shareImportDialogOpen = false;
      ReceiveSharingIntent.instance.reset();
      _promptNextSharedAudioImport();
    }
  }

  Future<void> _saveWhatsAppAudio({
    required File source,
    required String topicId,
    required String senderName,
    String? mimeType,
  }) async {
    final id = newUuid();
    final leaf = source.uri.pathSegments.isEmpty ? '' : source.uri.pathSegments.last;
    final dot = leaf.lastIndexOf('.');
    final rawExtension = dot >= 0 ? leaf.substring(dot + 1) : '';
    final extension = rawExtension.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '').isEmpty
        ? ((mimeType ?? '').contains('ogg') ? 'ogg' : (mimeType ?? '').contains('mpeg') ? 'mp3' : 'm4a')
        : rawExtension.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
    final support = await getApplicationSupportDirectory();
    final imports = Directory('${support.path}/whatsapp_imports');
    await imports.create(recursive: true);
    final localCopy = File('${imports.path}/$id.$extension');
    await source.copy(localCopy.path); // conserva el archivo original de WhatsApp
    final probe = AudioPlayer();
    var durationMs = 0;
    try {
      await probe.setSourceDeviceFile(localCopy.path);
      durationMs = (await probe.getDuration() ?? Duration.zero).inMilliseconds;
    } catch (error) {
      debugPrint('Audiochat: no se pudo leer la duración del audio importado: $error');
    } finally {
      await probe.dispose();
    }
    final contentType = (mimeType != null && mimeType.startsWith('audio/'))
        ? mimeType.split(';').first.trim()
        : switch (extension) {
            'opus' || 'ogg' => 'audio/ogg',
            'mp3' => 'audio/mpeg',
            'wav' => 'audio/wav',
            'aac' => 'audio/aac',
            '3gp' || 'amr' => 'audio/3gpp',
            _ => 'audio/mp4',
          };
    final storagePath = '$topicId/${id}_whatsapp.$extension';
    await sb.storage.from('audios').upload(
      storagePath,
      localCopy,
      fileOptions: FileOptions(contentType: contentType, upsert: false),
    );
    final audioUrl = sb.storage.from('audios').getPublicUrl(storagePath);
    try {
      await sb.from('messages').insert({
        'id': id,
        'room': room,
        'topic_id': topicId,
        'sender_id': 'whatsapp-$id',
        'sender_user_id': null, // anula el default auth.uid(): este mensaje procede del amigo
        'sender_name': senderName,
        'kind': 'audio',
        'body': _whatsappImportLabel,
        'audio_url': audioUrl,
        'duration_ms': durationMs,
        'size_bytes': await localCopy.length(),
      });
      try { await localCopy.delete(); } catch (_) {}
    } catch (_) {
      try { await sb.storage.from('audios').remove([storagePath]); } catch (_) {}
      rethrow;
    }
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
            tooltip: 'Recordatorios',
            icon: const Icon(Icons.notifications_none),
            onPressed: () => Navigator.push(
                context, MaterialPageRoute(builder: (_) => RemindersScreen(transcribe: _transcribeFileForReminder))),
          ),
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
    final online = widget.messages
        .where((m) => m['kind'] == 'audio' && m['audio_url'] != null)
        .toList();
    final used = online.fold<int>(0, (a, m) => a + audioBytes(m));
    final mainRatio = (used / _storageLimit).clamp(0.0, 1.0).toDouble();
    final left = max(0, _storageLimit - used);
    String when;
    if (online.isEmpty) {
      when = 'No hay audios en el servidor';
    } else {
      final oldest = online.map(createdMs).reduce(min);
      final freeAt = DateTime.fromMillisecondsSinceEpoch(oldest)
          .add(Duration(days: widget.retention));
      final days = (freeAt.difference(DateTime.now()).inHours / 24).ceil();
      when = days <= 0
          ? 'Se liberará espacio hoy'
          : 'Se liberará espacio en $days día${days == 1 ? '' : 's'}';
    }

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
            'Audios y datos del chat: ${fmtBytes(used)} de 1 GB · quedan ${fmtBytes(left)}',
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
            '$when · texto y audios caducan a los ${widget.retention} días. Se protege el 40 % más reciente; al 90 % se elimina aproximadamente la mitad de los datos antiguos. Las copias locales de audio se conservan.',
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
          const Text('Fotos y vídeos · proyecto multimedia',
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
                    'A los 20 días se limpian los archivos antiguos y, al llegar al 90 %, se elimina aproximadamente la mitad de los más antiguos. Se reserva como mínimo el 20 % de la nube y solo se borran archivos confirmados en los dos móviles. Las copias locales nunca se eliminan.',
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
        'version': 1,
        'room': room,
        'name': myName,
        'device': deviceId,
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
  StreamSubscription? reactionSub;
  final Map<String, List<Map<String, dynamic>>> _reactionGroups = {};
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

  String _reactionKey(String targetType, String id) => '${targetType}:${id}';

  List<Map<String, dynamic>> _reactionsFor(Map<String, dynamic> message) {
    final type = message['_media'] == true ? 'media' : 'message';
    return _reactionGroups[_reactionKey(type, message['id'].toString())] ??
        const <Map<String, dynamic>>[];
  }

  void _listenToReactions() {
    reactionSub = sb
        .from('message_reactions')
        .stream(primaryKey: ['target_type', 'target_id', 'device_id'])
        .eq('topic_id', topicId)
        .listen((rows) {
      if (!mounted) return;
      final grouped = <String, List<Map<String, dynamic>>>{};
      for (final raw in rows) {
        final row = Map<String, dynamic>.from(raw);
        final key = _reactionKey(
          row['target_type'].toString(), row['target_id'].toString(),
        );
        grouped.putIfAbsent(key, () => <Map<String, dynamic>>[]).add(row);
      }
      setState(() {
        _reactionGroups
          ..clear()
          ..addAll(grouped);
      });
    }, onError: (Object error) {
      debugPrint('Audiochat: no se pudieron sincronizar las reacciones: $error');
    });
  }

  Future<void> _toggleReaction(Map<String, dynamic> message, String emoji) async {
    final userId = deviceId;
    final type = message['_media'] == true ? 'media' : 'message';
    final id = message['id'].toString();
    final key = _reactionKey(type, id);
    final current = List<Map<String, dynamic>>.from(_reactionGroups[key] ?? const []);
    final ownRows = current.where((r) => r['device_id']?.toString() == userId).toList();
    final own = ownRows.isEmpty ? null : ownRows.first;
    try {
      if (own != null && own['emoji'] == emoji) {
        await sb.from('message_reactions').delete()
            .eq('target_type', type).eq('target_id', id).eq('device_id', userId);
        current.removeWhere((r) => r['device_id']?.toString() == userId);
      } else {
        await sb.from('message_reactions').upsert({
          'target_type': type,
          'target_id': id,
          'room': room,
          'topic_id': topicId,
          'device_id': userId,
          'emoji': emoji,
        }, onConflict: 'target_type,target_id,device_id');
        current.removeWhere((r) => r['device_id']?.toString() == userId);
        current.add({
          'target_type': type, 'target_id': id, 'room': room,
          'topic_id': topicId, 'device_id': userId, 'emoji': emoji,
        });
      }
      if (mounted) setState(() {
        _reactionGroups[key] = current;
        // Tras reaccionar, salir del modo selección como en WhatsApp.
        selected.remove(id);
      });
    } catch (e) {
      if (mounted) snack(context, 'No se pudo guardar la reacción: $e');
    }
  }

  Future<void> _pickReaction(Map<String, dynamic> message) async {
    final picked = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: kBarDark,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: SizedBox(
          height: 330,
          child: Column(children: [
            const Padding(
              padding: EdgeInsets.all(12),
              child: Text('Reaccionar', style: TextStyle(
                color: Colors.white, fontWeight: FontWeight.bold, fontSize: 16,
              )),
            ),
            Expanded(child: GridView.builder(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 8, mainAxisSpacing: 4, crossAxisSpacing: 4,
              ),
              itemCount: _chatEmojis.length,
              itemBuilder: (_, index) => InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () => Navigator.pop(sheetContext, _chatEmojis[index]),
                child: Center(child: Text(_chatEmojis[index],
                  style: const TextStyle(fontSize: 26))),
              ),
            )),
          ]),
        ),
      ),
    );
    if (picked != null) await _toggleReaction(message, picked);
  }

  Future<void> _goToMessage(String id) async {
    final textIndex = msgs.indexWhere((m) => m['id'] == id);
    Map<String, dynamic>? media;
    for (final item in mediaMsgs) {
      if (item['id'] == id) { media = item; break; }
    }
    if (textIndex < 0 && media == null) {
      // getItem aporta el autor y el tipo para la cita, pero la fila visible
      // necesita también created_at y signed_url del listado multimedia.
      if (_mediaLoading) {
        for (var wait = 0; wait < 40 && _mediaLoading; wait++) {
          await Future.delayed(const Duration(milliseconds: 50));
        }
      } else {
        await _refreshMedia();
      }
      for (final item in mediaMsgs) {
        if (item['id'] == id) { media = item; break; }
      }
    }
    if (textIndex < 0 && media == null) {
      toast(_mediaReplyCache.containsKey(id)
          ? 'No se ha podido cargar el archivo original para mostrarlo'
          : 'Ese mensaje ya no existe o su archivo ha caducado');
      return;
    }
    if (textIndex >= 0) {
      setState(() => _startOverride = max(0, textIndex - 2));
    } else {
      final mediaTime = DateTime.parse(media!['created_at'] as String).millisecondsSinceEpoch;
      final firstNewerText = msgs.indexWhere((m) => createdMs(m) >= mediaTime);
      final startNearMedia = firstNewerText < 0
          ? max(0, msgs.length - 300)
          : max(0, firstNewerText - 2);
      setState(() => _startOverride = startNearMedia);
    }

    // La lista es virtual: recorremos desde el extremo más reciente hasta
    // que Flutter construya la fila buscada, incluso si es un archivo multimedia.
    for (var attempt = 0; attempt < 150; attempt++) {
      await WidgetsBinding.instance.endOfFrame;
      if (_keys[id]?.currentContext != null) break;
      if (!_scroll.hasClients) continue;
      final position = _scroll.position;
      if (attempt == 0) {
        _scroll.jumpTo(0);
        await Future.delayed(const Duration(milliseconds: 35));
        continue;
      }
      if (position.pixels >= position.maxScrollExtent) break;
      final next = (position.pixels + position.viewportDimension * 0.75)
          .clamp(0.0, position.maxScrollExtent);
      _scroll.jumpTo(next);
      await Future.delayed(const Duration(milliseconds: 35));
    }
    final ctx = _keys[id]?.currentContext;
    if (ctx == null || !ctx.mounted) {
      toast('No se ha podido localizar ese mensaje en la conversación');
      return;
    }
    await Scrollable.ensureVisible(ctx,
        alignment: 0.4, duration: const Duration(milliseconds: 250));
    if (!mounted) return;
    setState(() => _hlId = id);
    Future.delayed(const Duration(milliseconds: 1500), () {
      if (mounted && _hlId == id) setState(() => _hlId = null);
    });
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

  void _onOutbox() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    openTopicId = topicId;
    prefs.remove('notification_count_$topicId');
    unawaited(notifier.cancel(_stableNotificationId(topicId)));
    unawaited(_cancelPushNotificationsForTopic(topicId));
    outboxTick.addListener(_onOutbox);
    unawaited(_refreshMedia());
    _mediaTimer = Timer.periodic(const Duration(seconds: 20), (_) => _refreshMedia());
    _listenToReactions();
    sub = sb
        .from('messages')
        .stream(primaryKey: ['id'])
        .eq('topic_id', topicId)
        .order('created_at', ascending: true)
        .listen((d) {
      if (!mounted) return;
      final s = sorted(d);
      // Al entrar/actualizar el tema, retirar avisos urgentes ya existentes,
      // incluso los generados por versiones anteriores de la app.
      unawaited(_cancelPushNotificationsForMessages(s.map((m) => m['id'] as String)));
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
    reactionSub?.cancel();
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
      final result = await mediaService.list(room, deviceId, topicId, senderName: myName);
      mediaUsedBytes.value = (result['used_bytes'] as num?)?.toInt() ?? mediaUsedBytes.value;
      mediaQuotaBytes.value = (result['quota_bytes'] as num?)?.toInt() ?? mediaQuotaBytes.value;
      final rows = ((result['items'] as List?) ?? const [])
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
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

  Future<void> _uploadMediaFile(String kind, File file, String filename, {String caption = ''}) async {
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
    final maxBytes = kind == 'video' ? _maxVideoUploadBytes : MediaService.maxFileBytes;
    if (length <= 0 || length > maxBytes) {
      snack(context, 'El archivo debe ocupar como máximo 45 MB');
      return;
    }
    setState(() => _mediaBusy = true);
    try {
      final uploaded = await mediaService.upload(
        room: room, deviceId: deviceId, topicId: topicId,
        mediaId: newUuid(), sender: myName, kind: kind, mime: mime, file: file,
        fileName: filename,
      );
      // Pie de foto/vídeo/archivo: se envía como mensaje de texto justo después
      // (usa la cola de salida normal, así que no se pierde sin conexión).
      final cleanCaption = caption.trim();
      if (cleanCaption.isNotEmpty) await enqueueText(topicId, cleanCaption);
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

  Future<void> _previewAndSendMedia(String kind, File file, String filename) async {
    if (!mounted) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (_) => MediaSendPreviewScreen(
          file: file,
          filename: filename,
          kind: kind,
          onSend: (selectedFile, selectedName, caption) =>
              _uploadMediaFile(kind, selectedFile, selectedName, caption: caption),
        ),
      ),
    );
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
    await _previewAndSendMedia(kind, File(selectedFile.path), selectedFile.name);
  }

  Future<void> _captureMedia(String kind) async {
    if (_mediaBusy) return;
    if (kind == 'photo') {
      snack(context, 'La foto se guardará al terminar de hacerla');
    } else {
      snack(context, 'Puedes grabar vídeos grandes; para enviarlos tendrás que recortarlos a 45 MB.');
    }
    try {
      final picker = ImagePicker();
      final XFile? captured = kind == 'photo'
          ? await picker.pickImage(source: ImageSource.camera, imageQuality: 92)
          : await picker.pickVideo(source: ImageSource.camera, maxDuration: const Duration(minutes: 5));
      if (captured == null) return;

      final original = File(captured.path);
      if (kind == 'video') {
        // image_picker devuelve el archivo original de la grabación cuando la
        // cámara nativa termina. Primero lo persistimos en la galería; después
        // el visor trabaja con ese archivo de disco (captured.path), nunca con
        // una copia completa en memoria. Si falla la copia a galería, no se
        // elimina ni se descarta el original: todavía se puede revisar/recortar.
        try {
          if (!await original.exists()) {
            throw FileSystemException('La grabación no está disponible', captured.path);
          }
          final originalBytes = await original.length();
          if (originalBytes <= 0) {
            throw FileSystemException('La grabación está vacía', captured.path);
          }
          final saved = await SaverGallery.saveFile(
            filePath: original.path,
            skipIfExists: false,
            fileName: captured.name,
            androidRelativePath: 'Movies/Audiochat',
          );
          if (!saved.isSuccess) {
            throw FileSystemException(
              saved.errorMessage ?? 'No se pudo guardar en la galería',
              captured.path,
            );
          }
          if (mounted) snack(context, 'Vídeo original guardado en la galería. Abriendo el recortador…');
        } catch (saveError) {
          debugPrint('Audiochat: no se pudo guardar automáticamente el vídeo en galería: $saveError');
          if (mounted) {
            snack(context, 'No se pudo guardar en la galería, pero el original sigue disponible para recortarlo.');
          }
        }
      }

      if (!await original.exists() || await original.length() <= 0) {
        throw FileSystemException('El archivo original no está disponible', captured.path);
      }
      await _previewAndSendMedia(kind, original, captured.name);
    } catch (e) {
      if (mounted) snack(context, 'No se pudo finalizar la captura: $e');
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
        if (sb.auth.currentUser?.id != null)
          'sender_user_id': sb.auth.currentUser!.id,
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

  /// Llamada de voz: avisa por push (como el zumbador) y suena en el otro móvil.
  Future<void> _startVoiceCall() async {
    await CallService.instance.startCall(topicId: topicId, ringPush: () async {
      await sb.functions.invoke('send-alert', body: {
        'room': room,
        'topic_id': topicId,
        'sender_id': deviceId,
        'sender_name': myName,
        if (sb.auth.currentUser?.id != null)
          'sender_user_id': sb.auth.currentUser!.id,
        'alert_type': 'buzz',
      });
    });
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
      ...mediaMsgs.map((m) => {...m, 'sender_id': m['sender_device_id'], '_media': true}),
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
      final ids = list.map((m) => m['id']).toSet();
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
                    tooltip: 'Llamada de voz',
                    onPressed: _startVoiceCall,
                    icon: const Icon(Icons.call),
                  ),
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
                                key: _keys.putIfAbsent(id, () => GlobalKey()),
                                message: m,
                                highlight: _hlId == id,
                                reactions: _reactionsFor(m),
                                currentUserId: deviceId,
                                onAddReaction: () => _pickReaction(m),
                                onReact: (emoji) => _toggleReaction(m, emoji),
                                showQuickReactions: selected.length == 1 && selected.contains(id),
                                onQuickReact: (emoji) => _toggleReaction(m, emoji),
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
                              reactions: _reactionsFor(m),
                              currentUserId: deviceId,
                              onAddReaction: () => _pickReaction(m),
                              onReact: (emoji) => _toggleReaction(m, emoji),
                              showQuickReactions: !isPend && selected.length == 1 && selected.contains(id),
                              onQuickReact: (emoji) => _toggleReaction(m, emoji),
                              quote: rid == null
                                  ? null
                                  : mediaReply != null
                                      ? (isMineMessage(mediaReply) ? 'Tú' : '${mediaReply['sender_name'] ?? 'Amigo'}',
                                          quoteText({...mediaReply, '_media': true}))
                                      : (orig == null
                                          ? ('', 'Mensaje eliminado')
                                          : (isMineMessage(orig)
                                              ? 'Tú'
                                              : '${orig['sender_name']}',
                                              quoteText(orig))),
                              onQuoteTap: rid == null || (orig == null && mediaReply == null)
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

class QuickReactionBar extends StatelessWidget {
  const QuickReactionBar({super.key, required this.onReact, required this.onMore});
  final ValueChanged<String> onReact;
  final VoidCallback onMore;
  static const quick = ['👍', '❤️', '😂', '😮', '😢', '🙏'];
  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.center,
    child: Container(
      margin: const EdgeInsets.only(bottom: 7),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(color: const Color(0xFF302044),
        borderRadius: BorderRadius.circular(28), border: Border.all(color: Colors.white24),
        boxShadow: const [BoxShadow(color: Colors.black38, blurRadius: 9, offset: Offset(0, 3))]),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        for (final emoji in quick)
          InkWell(borderRadius: BorderRadius.circular(20), onTap: () => onReact(emoji),
            child: Padding(padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
              child: Text(emoji, style: const TextStyle(fontSize: 23)))),
        const SizedBox(width: 3),
        InkWell(borderRadius: BorderRadius.circular(20), onTap: onMore,
          child: const Padding(padding: EdgeInsets.all(4),
            child: Icon(Icons.add_circle_outline, color: Colors.white, size: 23))),
      ]),
    ),
  );
}

// ───────────────────────── Mensaje multimedia ─────────────────────────

class MessageReactionBar extends StatelessWidget {
  const MessageReactionBar({
    super.key,
    required this.reactions,
    required this.currentUserId,
    required this.onAdd,
    required this.onTap,
    this.showAdd = false,
  });

  final List<Map<String, dynamic>> reactions;
  final String? currentUserId;
  final VoidCallback onAdd;
  final ValueChanged<String> onTap;
  final bool showAdd;

  @override
  Widget build(BuildContext context) {
    final grouped = <String, List<Map<String, dynamic>>>{};
    for (final reaction in reactions) {
      final emoji = reaction['emoji']?.toString() ?? '';
      if (emoji.isNotEmpty) grouped.putIfAbsent(emoji, () => []).add(reaction);
    }
    return Padding(
      padding: const EdgeInsets.only(top: 5),
      child: Wrap(
        spacing: 5,
        runSpacing: 4,
        children: [
          for (final entry in grouped.entries)
            Material(
              color: Colors.black26,
              borderRadius: BorderRadius.circular(16),
              child: InkWell(
                borderRadius: BorderRadius.circular(16),
                onTap: () => onTap(entry.key),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: entry.value.any((r) =>
                          r['device_id']?.toString() == currentUserId)
                          ? kAccent : Colors.white24,
                    ),
                  ),
                  child: Text('${entry.key} ${entry.value.length}',
                    style: const TextStyle(fontSize: 13)),
                ),
              ),
            ),
          if (showAdd) InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: onAdd,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: Colors.black26,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: Colors.white24),
              ),
              child: const Icon(Icons.add_reaction_outlined, size: 17,
                color: Colors.white70),
            ),
          ),
        ],
      ),
    );
  }
}

class MediaBubble extends StatefulWidget {
  final Map<String, dynamic> message;
  final bool highlight;
  final List<Map<String, dynamic>> reactions;
  final String? currentUserId;
  final VoidCallback onAddReaction;
  final ValueChanged<String> onReact;
  final bool showQuickReactions;
  final ValueChanged<String> onQuickReact;
  final bool selecting;
  final bool selected;
  final VoidCallback onToggle;
  final VoidCallback onReply;
  const MediaBubble({
    super.key,
    required this.message,
    required this.highlight,
    required this.reactions,
    required this.currentUserId,
    required this.onAddReaction,
    required this.onReact,
    required this.showQuickReactions,
    required this.onQuickReact,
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
      onDoubleTap: widget.selecting ? null : () => widget.onReact('👍'),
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
            border: widget.selected || widget.highlight
                ? Border.all(color: kAccent, width: widget.highlight ? 2.5 : 2)
                : null,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.showQuickReactions)
                QuickReactionBar(onReact: widget.onQuickReact, onMore: widget.onAddReaction),
              if (!mine) Padding(
                padding: const EdgeInsets.fromLTRB(4, 0, 4, 5),
                child: Text('${m['sender_name'] ?? m['sender'] ?? 'Amigo'}',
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
              if (widget.reactions.isNotEmpty)
                MessageReactionBar(
                  reactions: widget.reactions,
                  currentUserId: widget.currentUserId,
                  onAdd: widget.onAddReaction,
                  onTap: widget.onReact,
                  showAdd: false,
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
  final List<Map<String, dynamic>> reactions;
  final String? currentUserId;
  final VoidCallback onAddReaction;
  final ValueChanged<String> onReact;
  final bool showQuickReactions;
  final ValueChanged<String> onQuickReact;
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
    this.reactions = const [],
    this.currentUserId,
    required this.onAddReaction,
    required this.onReact,
    this.showQuickReactions = false,
    required this.onQuickReact,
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
      final playbackUrl = hasLocal ? null : await _resolveAudioPlaybackUrl(url!);
      await p.play(hasLocal ? DeviceFileSource(file.path) : UrlSource(playbackUrl!));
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
        await _download(id, url);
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
      final playbackUrl = hasLocal ? null : await _resolveAudioPlaybackUrl(url!);
      try {
        await p.play(hasLocal ? DeviceFileSource(f.path) : UrlSource(playbackUrl!));
      } catch (error) {
        if (!hasLocal || playbackUrl == null) rethrow;
        await p.stop();
        await p.play(UrlSource(playbackUrl));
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

  Future<void> _openMessageLink(String value) async {
    final target = value.startsWith('www.') ? 'https://$value' : value;
    final uri = Uri.tryParse(target);
    if (uri == null || !uri.hasScheme || !uri.hasAuthority) {
      snack(context, 'Este enlace no es válido');
      return;
    }
    try {
      final opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!opened && mounted) {
        snack(context, 'No hay ninguna aplicación disponible para abrir este enlace');
      }
    } catch (e) {
      if (mounted) snack(context, 'No se pudo abrir el enlace: $e');
    }
  }

  Widget _linkifiedMessage(String value) {
    final expression = RegExp(r'(https?://[^\s]+|www\.[^\s]+)', caseSensitive: false);
    final spans = <InlineSpan>[];
    var cursor = 0;
    for (final match in expression.allMatches(value)) {
      final raw = match.group(0)!;
      var link = raw;
      while (link.isNotEmpty && '.,!?;:)]}'.contains(link[link.length - 1])) {
        link = link.substring(0, link.length - 1);
      }
      if (link.isEmpty) continue;
      if (match.start > cursor) {
        spans.add(TextSpan(text: value.substring(cursor, match.start)));
      }
      spans.add(WidgetSpan(
        alignment: PlaceholderAlignment.baseline,
        baseline: TextBaseline.alphabetic,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => unawaited(_openMessageLink(link)),
          child: Text(
            link,
            style: const TextStyle(
              fontSize: 16,
              color: Colors.lightBlueAccent,
              decoration: TextDecoration.underline,
              decorationColor: Colors.lightBlueAccent,
            ),
          ),
        ),
      ));
      final punctuation = raw.substring(link.length);
      if (punctuation.isNotEmpty) spans.add(TextSpan(text: punctuation));
      cursor = match.end;
    }
    if (cursor < value.length) spans.add(TextSpan(text: value.substring(cursor)));
    if (spans.isEmpty) spans.add(TextSpan(text: value));
    return Text.rich(TextSpan(children: spans),
      style: const TextStyle(fontSize: 16));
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

    final importedWhatsapp = isAudio && m['body'] == _whatsappImportLabel;
    final bg = importedWhatsapp
        ? const Color(0xFF174B35)
        : bubbleColor(m['topic_id'] as String, mine);
    final radius = BorderRadius.only(
      topLeft: Radius.circular(mine ? 14 : 3),
      topRight: Radius.circular(mine ? 3 : 14),
      bottomLeft: const Radius.circular(14),
      bottomRight: const Radius.circular(14),
    );

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onLongPress: widget.onToggle,
      onDoubleTap: widget.pending || widget.selecting
          ? null
          : () => widget.onReact('👍'),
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
          absorbing: widget.selecting && !widget.showQuickReactions,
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
                                : (importedWhatsapp ? Colors.lightGreenAccent : null),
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
                                thumbColor: importedWhatsapp
                                    ? Colors.lightGreenAccent
                                    : (isHeard(id) || playing)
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
                      child: _linkifiedMessage('${m['body'] ?? ''}'),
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
                  if (widget.showQuickReactions)
                    QuickReactionBar(onReact: widget.onQuickReact, onMore: widget.onAddReaction),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (importedWhatsapp) ...[
                        const Icon(Icons.download_done, size: 13, color: Colors.lightGreenAccent),
                        const SizedBox(width: 3),
                        const Text('Importado de WhatsApp · ',
                            style: TextStyle(fontSize: 11, color: Colors.lightGreenAccent)),
                      ],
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
                  if (!widget.pending && widget.reactions.isNotEmpty)
                    MessageReactionBar(
                      reactions: widget.reactions,
                      currentUserId: widget.currentUserId,
                      onAdd: widget.onAddReaction,
                      onTap: widget.onReact,
                      showAdd: false,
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


/// Revisión previa al envío. El original nunca se modifica.
class MediaSendPreviewScreen extends StatefulWidget {
  const MediaSendPreviewScreen({
    super.key,
    required this.file,
    required this.filename,
    required this.kind,
    required this.onSend,
  });
  final File file;
  final String filename;
  final String kind;
  final Future<void> Function(File file, String filename, String caption) onSend;
  @override
  State<MediaSendPreviewScreen> createState() => _MediaSendPreviewScreenState();
}

class _MediaSendPreviewScreenState extends State<MediaSendPreviewScreen> {
  final Trimmer _trimmer = Trimmer();
  final TextEditingController _captionController = TextEditingController();
  bool _trimmerReady = false, _sending = false, _checkingTrim = false, _savingOriginal = false;
  double _startValue = 0, _endValue = 0;
  int? _checkedBytes;
  File? _readyVideoFile;
  String? _trimMessage;
  Timer? _trimDebounce;
  int _trimRevision = 0;
  bool _exportingTrim = false;
  bool _showVideoPreview = false;
  final Set<File> _temporaryExports = {};
  bool get _isVideo => widget.kind == 'video';
  bool get _canSend => !_sending && (!_isVideo || (!_checkingTrim &&
      _readyVideoFile != null && _checkedBytes != null &&
      _checkedBytes! <= _maxVideoUploadBytes));

  @override
  void initState() {
    super.initState();
    if (_isVideo) _initializeVideo();
  }

  Future<void> _initializeVideo() async {
    try {
      final originalBytes = await widget.file.length();
      await _trimmer.loadVideo(videoPath: widget.file.path);
      if (!mounted) return;
      final duration = _trimmer.videoPlayerController?.value.duration ?? Duration.zero;
      setState(() {
        _trimmerReady = true;
        _endValue = duration.inMilliseconds.toDouble();
        if (originalBytes <= _maxVideoUploadBytes) {
          _readyVideoFile = widget.file;
          _checkedBytes = originalBytes;
          _trimMessage = 'Vídeo listo para enviar';
        } else {
          _trimMessage = 'Recorta este vídeo para poder enviarlo. El máximo es 45 MB.';
        }
      });
    } catch (e) {
      debugPrint('Audiochat: no se pudo preparar el recortador: $e');
      if (mounted) setState(() {
        _trimMessage = 'No se pudo preparar el vídeo. El original sigue intacto.';
        _trimmerReady = false;
      });
    }
  }

  void _onTrimChanged({double? start, double? end}) {
    if (!_trimmerReady || _sending) return;
    if (start != null) _startValue = start;
    if (end != null) _endValue = end;
    _trimRevision++;
    final revision = _trimRevision;
    _trimDebounce?.cancel();
    final duration = _trimmer.videoPlayerController?.value.duration ?? Duration.zero;
    final fullSelection = _startValue <= 1 &&
        (_endValue - duration.inMilliseconds).abs() <= 150;
    final originalSize = widget.file.existsSync() ? widget.file.lengthSync() : 0;
    setState(() {
      _checkingTrim = !fullSelection || originalSize > _maxVideoUploadBytes;
      _readyVideoFile = fullSelection && originalSize > 0 &&
              originalSize <= _maxVideoUploadBytes ? widget.file : null;
      _checkedBytes = _readyVideoFile == null ? null : originalSize;
      _trimMessage = _checkingTrim
          ? 'Soltando el recorte… comprobando el tamaño real'
          : 'Vídeo listo para enviar';
    });
    if (fullSelection && originalSize <= _maxVideoUploadBytes) return;
    _trimDebounce = Timer(const Duration(milliseconds: 850), () {
      _exportAndCheckTrim(revision);
    });
  }

  Future<void> _exportAndCheckTrim(int revision) async {
    if (!mounted || !_trimmerReady || revision != _trimRevision) return;
    if (_exportingTrim) return;
    _exportingTrim = true;
    setState(() {
      _checkingTrim = true;
      _readyVideoFile = null;
      _checkedBytes = null;
      _trimMessage = 'Generando el recorte y comprobando su tamaño real…';
    });
    final completer = Completer<String?>();
    try {
      await _trimmer.saveTrimmedVideo(
        startValue: _startValue,
        endValue: _endValue,
        storageDir: StorageDir.temporaryDirectory,
        videoFolderName: 'audiochat_trimmed',
        videoFileName: 'audiochat_${DateTime.now().microsecondsSinceEpoch}',
        onSave: (path) {
          if (!completer.isCompleted) completer.complete(path);
        },
      );
      final outputPath = await completer.future.timeout(
        const Duration(minutes: 5), onTimeout: () => null,
      );
      if (outputPath == null) {
        if (mounted && revision == _trimRevision) setState(() {
          _checkingTrim = false;
          _trimMessage = 'No se pudo generar el recorte. Prueba otra selección.';
        });
        return;
      }
      final output = File(outputPath);
      if (!await output.exists()) throw FileSystemException('No existe el recorte', outputPath);
      final actualBytes = await output.length();
      _temporaryExports.add(output);
      if (!mounted || revision != _trimRevision) return;
      if (actualBytes > _maxVideoUploadBytes) {
        setState(() {
          _checkingTrim = false;
          _readyVideoFile = null;
          _checkedBytes = actualBytes;
          _trimMessage = 'Todavía supera los 45 MB reales. Recorta un poco más.';
        });
      } else if (actualBytes <= 0) {
        setState(() {
          _checkingTrim = false;
          _readyVideoFile = null;
          _checkedBytes = actualBytes;
          _trimMessage = 'El recorte está vacío. Selecciona otro fragmento.';
        });
      } else {
        setState(() {
          _checkingTrim = false;
          _readyVideoFile = output;
          _checkedBytes = actualBytes;
          _trimMessage = 'Tamaño real comprobado. Ya puedes enviarlo.';
        });
      }
    } catch (e) {
      debugPrint('Audiochat: error comprobando recorte: $e');
      if (mounted && revision == _trimRevision) setState(() {
        _checkingTrim = false;
        _readyVideoFile = null;
        _trimMessage = 'No se pudo comprobar el recorte. No se enviará.';
      });
    } finally {
      _exportingTrim = false;
      if (mounted && revision != _trimRevision) {
        final duration = _trimmer.videoPlayerController?.value.duration ?? Duration.zero;
        final fullSelection = _startValue <= 1 &&
            (_endValue - duration.inMilliseconds).abs() <= 150;
        final originalSize = widget.file.existsSync() ? widget.file.lengthSync() : 0;
        if (!(fullSelection && originalSize > 0 && originalSize <= _maxVideoUploadBytes)) {
          _trimDebounce?.cancel();
          _trimDebounce = Timer(const Duration(milliseconds: 250), () {
            _exportAndCheckTrim(_trimRevision);
          });
        }
      }
    }
  }

  Future<void> _saveOriginalVideo() async {
    if (_savingOriginal || !_isVideo) return;
    setState(() => _savingOriginal = true);
    try {
      if (!await widget.file.exists()) throw FileSystemException('El vídeo original ya no está disponible');
      final result = await SaverGallery.saveFile(
        filePath: widget.file.path,
        skipIfExists: false,
        fileName: widget.filename,
        androidRelativePath: 'Movies/Audiochat',
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(result.isSuccess
            ? 'Vídeo original completo guardado en el dispositivo'
            : 'No se pudo guardar el vídeo: ${result.errorMessage ?? 'error desconocido'}'),
      ));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('No se pudo descargar el vídeo original: $e')),
      );
    } finally {
      if (mounted) setState(() => _savingOriginal = false);
    }
  }

  Future<void> _send() async {
    if (!_canSend) return;
    setState(() => _sending = true);
    try {
      final selected = _isVideo ? _readyVideoFile! : widget.file;
      final selectedName = _isVideo && selected.path != widget.file.path
          ? selected.path.split(Platform.pathSeparator).last : widget.filename;
      await widget.onSend(selected, selectedName, _captionController.text);
    } finally {
      if (mounted) Navigator.of(context).pop();
    }
  }

  String _sizeLabel(int bytes) {
    if (bytes < 1000) return '$bytes B';
    if (bytes < 1000000) return '${(bytes / 1000).toStringAsFixed(0)} KB';
    return '${(bytes / 1000000).toStringAsFixed(2)} MB';
  }

  @override
  void dispose() {
    _trimDebounce?.cancel();
    _captionController.dispose();
    _trimmer.dispose();
    for (final file in _temporaryExports) {
      try { if (file.existsSync()) file.deleteSync(); } catch (_) {}
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isPhoto = widget.kind == 'photo';
    final isVideo = _isVideo;
    final title = isPhoto ? 'Vista previa de foto' :
        isVideo ? 'Vista previa de vídeo' : 'Vista previa del documento';
    final originalSize = widget.file.existsSync() ? widget.file.lengthSync() : 0;
    final displayBytes = _checkedBytes ?? originalSize;
    return Scaffold(
      backgroundColor: const Color(0xFF100B18),
      appBar: AppBar(
        backgroundColor: kBarDark,
        title: Text(title),
        leading: IconButton(
          tooltip: 'Cancelar',
          onPressed: _sending ? null : () => Navigator.of(context).pop(),
          icon: const Icon(Icons.close),
        ),
        actions: [
          if (isVideo) IconButton(
            tooltip: 'Descargar vídeo completo',
            onPressed: _savingOriginal || _sending ? null : _saveOriginalVideo,
            icon: _savingOriginal
                ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.download),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: Center(
                child: isPhoto
                    ? InteractiveViewer(
                        minScale: 0.5, maxScale: 4,
                        child: Image.file(widget.file, fit: BoxFit.contain,
                          errorBuilder: (_, __, ___) => const Icon(Icons.broken_image, size: 72, color: Colors.white54)),
                      )
                    : isVideo
                        ? (_trimmerReady
                            ? Stack(
                                fit: StackFit.expand,
                                children: [
                                  if (_showVideoPreview)
                                    VideoViewer(trimmer: _trimmer)
                                  else
                                    Center(
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          const Icon(Icons.video_file, size: 64, color: Colors.white70),
                                          const SizedBox(height: 10),
                                          OutlinedButton.icon(
                                            onPressed: () => setState(() => _showVideoPreview = true),
                                            icon: const Icon(Icons.play_arrow),
                                            label: const Text('Previsualizar vídeo'),
                                          ),
                                          const SizedBox(height: 6),
                                          const Text(
                                            'Puedes recortar el vídeo sin reproducirlo',
                                            style: TextStyle(color: Colors.white60, fontSize: 12),
                                          ),
                                        ],
                                      ),
                                    ),
                                  if (_checkingTrim || displayBytes > _maxVideoUploadBytes)
                                    Center(
                                      child: Container(
                                        margin: const EdgeInsets.symmetric(horizontal: 24),
                                        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
                                        decoration: BoxDecoration(
                                          color: Colors.white,
                                          borderRadius: BorderRadius.circular(10),
                                          boxShadow: const [
                                            BoxShadow(color: Colors.black45, blurRadius: 12),
                                          ],
                                        ),
                                        child: const Text(
                                          'Recorta este vídeo para poder subirlo. El tamaño máximo permitido es de 45 MB.',
                                          textAlign: TextAlign.center,
                                          style: TextStyle(
                                            color: Colors.black87,
                                            fontWeight: FontWeight.w700,
                                            fontSize: 15,
                                          ),
                                        ),
                                      ),
                                    ),
                                ],
                              )
                            : const Column(mainAxisSize: MainAxisSize.min, children: [
                                Icon(Icons.video_file, size: 76, color: Colors.white70),
                                SizedBox(height: 12),
                                Text('Preparando vídeo…', style: TextStyle(color: Colors.white70)),
                                SizedBox(height: 12),
                                CircularProgressIndicator(),
                              ]))
                        : Padding(
                            padding: const EdgeInsets.all(28),
                            child: Column(mainAxisSize: MainAxisSize.min, children: [
                              const Icon(Icons.insert_drive_file, size: 88, color: kAccent),
                              const SizedBox(height: 18),
                              Text(widget.filename, textAlign: TextAlign.center,
                                style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w600)),
                              const SizedBox(height: 8),
                              Text(_sizeLabel(originalSize), style: const TextStyle(color: Colors.white60)),
                              const SizedBox(height: 8),
                              const Text('Este documento todavía no se ha enviado.', style: TextStyle(color: Colors.white70)),
                            ]),
                          ),
              ),
            ),
            if (isVideo && _trimmerReady) Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                  const Text('Tamaño del vídeo', style: TextStyle(color: Colors.white70)),
                  Text(_checkingTrim ? 'Comprobando…' : _sizeLabel(displayBytes),
                    style: const TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.bold)),
                ]),
                const SizedBox(height: 8),
                TrimViewer(
                  trimmer: _trimmer,
                  initialStartValue: _startValue,
                  initialEndValue: _endValue,
                  areaProperties: const TrimAreaProperties(thumbnailQuality: 10),
                  viewerHeight: 54,
                  viewerWidth: MediaQuery.of(context).size.width - 32,
                  onChangeStart: (value) => _onTrimChanged(start: value),
                  onChangeEnd: (value) => _onTrimChanged(end: value),
                  editorProperties: TrimEditorProperties(
                    borderPaintColor: kAccent,
                    borderWidth: 3,
                    circlePaintColor: Colors.white,
                    handleStyle: TrimHandleStyle.line,
                  ),
                ),
                const SizedBox(height: 6),
                Text(_trimMessage ?? 'Selecciona el fragmento que quieres enviar.',
                  style: TextStyle(color: _canSend ? Colors.lightGreenAccent : Colors.white70, fontSize: 12)),
              ]),
            ),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              color: kBarDark,
              child: TextField(
                controller: _captionController,
                enabled: !_sending,
                minLines: 1,
                maxLines: 4,
                textCapitalization: TextCapitalization.sentences,
                style: const TextStyle(color: Colors.white),
                decoration: InputDecoration(
                  hintText: 'Añade un mensaje…',
                  hintStyle: const TextStyle(color: Colors.white54),
                  filled: true,
                  fillColor: Colors.white10,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(24),
                    borderSide: BorderSide.none),
                ),
              ),
            ),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
              decoration: const BoxDecoration(color: kBarDark),
              child: Row(children: [
                Expanded(child: OutlinedButton.icon(
                  onPressed: _sending ? null : () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.delete_outline),
                  label: const Text('Cancelar'),
                  style: OutlinedButton.styleFrom(foregroundColor: Colors.white,
                    side: const BorderSide(color: Colors.white38),
                    padding: const EdgeInsets.symmetric(vertical: 14)),
                )),
                const SizedBox(width: 12),
                Expanded(child: FilledButton.icon(
                  onPressed: _canSend ? _send : null,
                  icon: _checkingTrim
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.send),
                  label: Text(_sending ? 'Enviando…' : _checkingTrim ? 'Comprobando…' : 'Enviar'),
                  style: FilledButton.styleFrom(
                    backgroundColor: _canSend ? kAccent : Colors.grey.shade700,
                    disabledBackgroundColor: Colors.grey.shade800,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 14)),
                )),
              ]),
            ),
          ],
        ),
      ),
    );
  }
}

