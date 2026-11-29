import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

const _supabaseUrl = String.fromEnvironment('SUPABASE_URL');
const _supabaseKey = String.fromEnvironment('SUPABASE_ANON_KEY');

late final SharedPreferences prefs;
final notifier = FlutterLocalNotificationsPlugin();
String? openTopicId; // tema abierto ahora mismo (para no notificar de ese)

SupabaseClient get sb => Supabase.instance.client;
String get room => prefs.getString('room') ?? '';
String get myName => prefs.getString('name') ?? '';
String get deviceId {
  var id = prefs.getString('device');
  if (id == null) {
    id = '${DateTime.now().microsecondsSinceEpoch}-${Random().nextInt(1 << 31)}';
    prefs.setString('device', id);
  }
  return id;
}

String fmt(int s) => '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
int createdMs(Map<String, dynamic> m) =>
    DateTime.parse(m['created_at'] as String).millisecondsSinceEpoch;
void snack(BuildContext c, String s) =>
    ScaffoldMessenger.of(c).showSnackBar(SnackBar(content: Text(s)));

Future<void> notify(String title, String body) {
  return notifier.show(
    DateTime.now().millisecondsSinceEpoch ~/ 1000 % 100000,
    title,
    body,
    const NotificationDetails(
      android: AndroidNotificationDetails(
        'mensajes',
        'Mensajes',
        importance: Importance.high,
        priority: Priority.high,
      ),
    ),
  );
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  prefs = await SharedPreferences.getInstance();
  // Limpia la URL por si se copió con algo extra (/rest/v1/, barra final, espacios)
  final u = Uri.parse(_supabaseUrl.trim());
  final cleanUrl = u.host.isEmpty ? _supabaseUrl.trim() : '${u.scheme}://${u.host}';
  await Supabase.initialize(url: cleanUrl, anonKey: _supabaseKey.trim());
  await notifier.initialize(const InitializationSettings(
    android: AndroidInitializationSettings('@mipmap/ic_launcher'),
  ));
  await notifier
      .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>()
      ?.requestNotificationsPermission();
  runApp(const App());
}

class App extends StatefulWidget {
  const App({super.key});
  @override
  State<App> createState() => _AppState();
}

class _AppState extends State<App> {
  bool get logged => room.isNotEmpty && myName.isNotEmpty;
  void refresh() => setState(() {});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Audios',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: Colors.teal,
        brightness: Brightness.dark,
        useMaterial3: true,
      ),
      home: logged ? HomeScreen(onLogout: refresh) : SetupScreen(onDone: refresh),
    );
  }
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

  Future<void> _enter() async {
    final code = codeC.text.trim().toLowerCase();
    final name = nameC.text.trim();
    if (code.length < 4 || name.isEmpty) {
      snack(context, 'Pon un nombre y un código de al menos 4 caracteres');
      return;
    }
    await prefs.setString('room', code);
    await prefs.setString('name', name);
    widget.onDone();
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
            ],
          ),
        ),
      ),
    );
  }
}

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

class _HomeScreenState extends State<HomeScreen> {
  List<Map<String, dynamic>> topics = [];
  List<Map<String, dynamic>> messages = [];
  final seen = <String>{};
  bool firstLoad = true;
  StreamSubscription? subT, subM;

  @override
  void initState() {
    super.initState();
    subT = sb
        .from('topics')
        .stream(primaryKey: ['id'])
        .eq('room', room)
        .order('created_at')
        .listen((d) {
      if (mounted) setState(() => topics = d);
    });
    subM = sb
        .from('messages')
        .stream(primaryKey: ['id'])
        .eq('room', room)
        .order('created_at')
        .listen(_onMessages);
  }

  void _onMessages(List<Map<String, dynamic>> data) {
    if (!mounted) return;
    if (!firstLoad) {
      for (final m in data.where((m) => !seen.contains(m['id']))) {
        if (m['sender_id'] != deviceId && m['topic_id'] != openTopicId) {
          final t = topics.where((t) => t['id'] == m['topic_id']);
          final label = t.isEmpty ? '' : ' · ${t.first['emoji']} ${t.first['name']}';
          notify(
            '${m['sender_name']}$label',
            m['kind'] == 'audio' ? '🎤 Audio nuevo' : '${m['body'] ?? ''}',
          );
        }
      }
    }
    seen.addAll(data.map((m) => m['id'] as String));
    firstLoad = false;
    setState(() => messages = data);
  }

  @override
  void dispose() {
    subT?.cancel();
    subM?.cancel();
    super.dispose();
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

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Temas'),
        actions: [
          PopupMenuButton<String>(
            onSelected: (v) async {
              if (v == 'out') {
                await prefs.remove('room');
                await prefs.remove('name');
                widget.onLogout();
              }
            },
            itemBuilder: (_) => [
              PopupMenuItem(enabled: false, child: Text('Código: $room')),
              const PopupMenuItem(
                  value: 'out', child: Text('Cambiar código / nombre')),
            ],
          ),
        ],
      ),
      body: topics.isEmpty
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(32),
                child: Text(
                  'Aún no hay temas.\nCrea el primero con el botón de abajo.',
                  textAlign: TextAlign.center,
                ),
              ),
            )
          : ListView.separated(
              itemCount: topics.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (c, i) {
                final t = topics[i];
                final id = t['id'] as String;
                final msgs = messages.where((m) => m['topic_id'] == id).toList();
                final lastRead = prefs.getInt('read_$id') ?? 0;
                final unread = msgs
                    .where((m) => m['sender_id'] != deviceId && createdMs(m) > lastRead)
                    .length;
                final last = msgs.isEmpty ? null : msgs.last;
                final preview = last == null
                    ? 'Sin mensajes todavía'
                    : '${last['sender_id'] == deviceId ? 'Tú' : last['sender_name']}: '
                        '${last['kind'] == 'audio' ? '🎤 Audio' : last['body'] ?? ''}';
                return ListTile(
                  leading: CircleAvatar(
                    child: Text('${t['emoji']}', style: const TextStyle(fontSize: 20)),
                  ),
                  title: Text('${t['name']}'),
                  subtitle: Text(preview, maxLines: 1, overflow: TextOverflow.ellipsis),
                  trailing: unread > 0
                      ? Badge(label: Text('$unread'), backgroundColor: Colors.teal)
                      : null,
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => ChatScreen(topic: t)),
                  ).then((_) {
                    if (mounted) setState(() {});
                  }),
                );
              },
            ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _newTopic,
        icon: const Icon(Icons.add),
        label: const Text('Nuevo tema'),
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
  List<Map<String, dynamic>> msgs = [];
  final textC = TextEditingController();
  final rec = AudioRecorder();
  StreamSubscription? sub;
  Timer? timer;
  bool recording = false;
  bool sending = false;
  int secs = 0;

  String get topicId => widget.topic['id'] as String;

  @override
  void initState() {
    super.initState();
    openTopicId = topicId;
    sub = sb
        .from('messages')
        .stream(primaryKey: ['id'])
        .eq('topic_id', topicId)
        .order('created_at')
        .listen((d) {
      if (!mounted) return;
      setState(() => msgs = d);
      if (d.isNotEmpty) prefs.setInt('read_$topicId', createdMs(d.last));
    });
  }

  @override
  void dispose() {
    openTopicId = null;
    sub?.cancel();
    timer?.cancel();
    rec.dispose();
    textC.dispose();
    super.dispose();
  }

  Future<void> _startRec() async {
    if (!await rec.hasPermission()) {
      if (mounted) snack(context, 'Necesito permiso de micrófono');
      return;
    }
    final dir = await getTemporaryDirectory();
    final path = '${dir.path}/${DateTime.now().millisecondsSinceEpoch}.m4a';
    await rec.start(const RecordConfig(encoder: AudioEncoder.aacLc), path: path);
    secs = 0;
    timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => secs++);
    });
    setState(() => recording = true);
  }

  Future<void> _stopRec({required bool send}) async {
    timer?.cancel();
    final path = await rec.stop();
    final duration = secs;
    setState(() => recording = false);
    if (path == null) return;
    if (!send || duration < 1) {
      try {
        await File(path).delete();
      } catch (_) {}
      return;
    }
    setState(() => sending = true);
    try {
      final name = '$topicId/${DateTime.now().microsecondsSinceEpoch}_$deviceId.m4a';
      await sb.storage.from('audios').upload(
            name,
            File(path),
            fileOptions: const FileOptions(contentType: 'audio/mp4'),
          );
      final url = sb.storage.from('audios').getPublicUrl(name);
      await _insert({
        'kind': 'audio',
        'audio_url': url,
        'duration_ms': duration * 1000,
      });
    } catch (e) {
      if (mounted) snack(context, 'No se pudo enviar el audio: $e');
    } finally {
      if (mounted) setState(() => sending = false);
      try {
        await File(path).delete();
      } catch (_) {}
    }
  }

  Future<void> _sendText() async {
    final text = textC.text.trim();
    if (text.isEmpty) return;
    textC.clear();
    setState(() {});
    try {
      await _insert({'kind': 'text', 'body': text});
    } catch (e) {
      if (mounted) snack(context, 'No se pudo enviar: $e');
    }
  }

  Future<void> _insert(Map<String, dynamic> data) {
    return sb.from('messages').insert({
      'room': room,
      'topic_id': topicId,
      'sender_id': deviceId,
      'sender_name': myName,
      ...data,
    });
  }

  Widget _inputBar() {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
        child: recording
            ? Row(
                children: [
                  IconButton(
                    onPressed: () => _stopRec(send: false),
                    icon: const Icon(Icons.delete_outline, color: Colors.redAccent),
                  ),
                  const Icon(Icons.fiber_manual_record, color: Colors.red, size: 14),
                  const SizedBox(width: 8),
                  Expanded(child: Text('Grabando… ${fmt(secs)}')),
                  IconButton.filled(
                    onPressed: () => _stopRec(send: true),
                    icon: const Icon(Icons.send),
                  ),
                ],
              )
            : Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: textC,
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
                          onPressed: sending ? null : _startRec,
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
    return Scaffold(
      appBar: AppBar(
        title: Text('${widget.topic['emoji']} ${widget.topic['name']}'),
      ),
      body: Column(
        children: [
          Expanded(
            child: msgs.isEmpty
                ? const Center(child: Text('Manda el primer audio 🎤'))
                : ListView.builder(
                    reverse: true,
                    padding: const EdgeInsets.all(12),
                    itemCount: msgs.length,
                    itemBuilder: (c, i) {
                      final m = msgs[msgs.length - 1 - i];
                      return Bubble(key: ValueKey(m['id']), m: m);
                    },
                  ),
          ),
          if (sending) const LinearProgressIndicator(),
          _inputBar(),
        ],
      ),
    );
  }
}

// ───────────────────────── Burbuja (audio o texto) ─────────────────────────

class Bubble extends StatefulWidget {
  final Map<String, dynamic> m;
  const Bubble({super.key, required this.m});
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

  bool get isAudio => widget.m['kind'] == 'audio';

  @override
  void initState() {
    super.initState();
    dur = Duration(milliseconds: (widget.m['duration_ms'] as int?) ?? 0);
  }

  @override
  void dispose() {
    for (final s in subs) {
      s.cancel();
    }
    player?.dispose();
    super.dispose();
  }

  Future<void> _toggle() async {
    if (player == null) {
      final p = AudioPlayer();
      player = p;
      subs.addAll([
        p.onPlayerStateChanged.listen((s) {
          if (mounted) setState(() => playing = s == PlayerState.playing);
        }),
        p.onPositionChanged.listen((v) {
          if (mounted) setState(() => pos = v);
        }),
        p.onDurationChanged.listen((d) {
          if (mounted && d > Duration.zero) setState(() => dur = d);
        }),
        p.onPlayerComplete.listen((_) {
          if (mounted) setState(() => pos = Duration.zero);
        }),
      ]);
    }
    final p = player!;
    if (playing) {
      await p.pause();
    } else if (p.state == PlayerState.paused) {
      await p.resume();
    } else {
      await p.play(UrlSource(widget.m['audio_url'] as String));
      await p.setPlaybackRate(speed);
    }
  }

  void _cycleSpeed() {
    setState(() => speed = speed == 1.0 ? 1.5 : (speed == 1.5 ? 2.0 : 1.0));
    prefs.setDouble('speed', speed);
    player?.setPlaybackRate(speed);
  }

  @override
  Widget build(BuildContext context) {
    final m = widget.m;
    final mine = m['sender_id'] == deviceId;
    final t = DateTime.parse(m['created_at'] as String).toLocal();
    final time =
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    final cs = Theme.of(context).colorScheme;
    final maxMs = max(dur.inMilliseconds, 1).toDouble();

    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 3),
        padding: const EdgeInsets.fromLTRB(10, 6, 10, 4),
        decoration: BoxDecoration(
          color: mine ? cs.primaryContainer : cs.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!mine)
              Text('${m['sender_name']}',
                  style: TextStyle(
                      fontSize: 12, fontWeight: FontWeight.bold, color: cs.primary)),
            if (isAudio)
              SizedBox(
                width: 250,
                child: Row(
                  children: [
                    IconButton(
                      onPressed: _toggle,
                      icon: Icon(playing ? Icons.pause_circle : Icons.play_circle),
                      iconSize: 36,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
                    ),
                    Expanded(
                      child: Slider(
                        value: pos.inMilliseconds.toDouble().clamp(0, maxMs),
                        max: maxMs,
                        onChanged: (v) =>
                            player?.seek(Duration(milliseconds: v.round())),
                      ),
                    ),
                    TextButton(
                      onPressed: _cycleSpeed,
                      style: TextButton.styleFrom(
                          minimumSize: const Size(44, 32),
                          padding: EdgeInsets.zero),
                      child: Text('${speed == speed.roundToDouble() ? speed.toInt() : speed}x'),
                    ),
                  ],
                ),
              )
            else
              ConstrainedBox(
                constraints: BoxConstraints(
                    maxWidth: MediaQuery.of(context).size.width * 0.75),
                child: Text('${m['body'] ?? ''}'),
              ),
            Align(
              alignment: Alignment.centerRight,
              child: Text(
                isAudio ? '${fmt(dur.inSeconds)} · $time' : time,
                style: const TextStyle(fontSize: 11, color: Colors.white60),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
