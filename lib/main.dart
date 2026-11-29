import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

const _supabaseUrl = String.fromEnvironment('SUPABASE_URL');
const _supabaseKey = String.fromEnvironment('SUPABASE_ANON_KEY');
const _buildNumber = int.fromEnvironment('BUILD_NUMBER', defaultValue: 0);
const _releasesApi =
    'https://api.github.com/repos/CaskIAOficial/Audiochat/releases/latest';

late final SharedPreferences prefs;
final notifier = FlutterLocalNotificationsPlugin();
String? openTopicId; // tema abierto ahora mismo (para no notificar de ese)
Set<String> _heard = {}; // ids de mensajes ya escuchados / vistos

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

/// Ordena del más antiguo al más nuevo.
List<Map<String, dynamic>> sorted(List<Map<String, dynamic>> d) =>
    [...d]..sort((a, b) => createdMs(a).compareTo(createdMs(b)));

bool isHeard(String id) => _heard.contains(id);
void markHeard(Iterable<String> ids) {
  final before = _heard.length;
  _heard.addAll(ids);
  if (_heard.length != before) {
    var list = _heard.toList();
    if (list.length > 3000) list = list.sublist(list.length - 3000);
    prefs.setStringList('heard', list);
  }
}

void snack(BuildContext c, String s) =>
    ScaffoldMessenger.of(c).showSnackBar(SnackBar(content: Text(s)));

Future<bool> confirm(BuildContext c, String title, String text) async {
  final r = await showDialog<bool>(
    context: c,
    builder: (d) => AlertDialog(
      title: Text(title),
      content: Text(text),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(d, false),
            child: const Text('Cancelar')),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
          onPressed: () => Navigator.pop(d, true),
          child: const Text('Borrar'),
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
}

/// Borra un tema entero con todos sus mensajes.
Future<void> deleteTopic(String topicId, List<Map<String, dynamic>> topicMsgs) async {
  await sb.from('topics').delete().eq('id', topicId);
  await _removeFiles(_audioPaths(topicMsgs));
}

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

/// Busca una versión nueva en GitHub Releases y ofrece descargarla.
Future<void> checkUpdate(BuildContext context) async {
  snack(context, 'Buscando actualización…');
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
      snack(context, 'Ya tienes la última versión (v$_buildNumber)');
      return;
    }
    final assets = (j['assets'] as List).cast<Map<String, dynamic>>();
    final apk = assets.where((a) => (a['name'] as String).endsWith('.apk'));
    if (apk.isEmpty) {
      snack(context, 'Hay versión nueva pero aún no tiene APK');
      return;
    }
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
    if (context.mounted) snack(context, 'Error al buscar actualización: $e');
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  prefs = await SharedPreferences.getInstance();
  _heard = (prefs.getStringList('heard') ?? []).toSet();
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
        .order('created_at', ascending: true)
        .listen((d) {
      if (mounted) setState(() => topics = sorted(d));
    });
    subM = sb
        .from('messages')
        .stream(primaryKey: ['id'])
        .eq('room', room)
        .order('created_at', ascending: true)
        .listen(_onMessages);
  }

  void _onMessages(List<Map<String, dynamic>> raw) {
    if (!mounted) return;
    final data = sorted(raw);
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
    } else if (!prefs.containsKey('heard')) {
      // Primera vez con esta versión: lo que ya había se da por visto
      markHeard(data.map((m) => m['id'] as String));
      prefs.setStringList('heard', _heard.toList());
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

  void _forgetTopic(String id) {
    topics.removeWhere((t) => t['id'] == id);
    messages.removeWhere((m) => m['topic_id'] == id);
  }

  Future<void> _deleteTopic(Map<String, dynamic> t, List<Map<String, dynamic>> msgs) async {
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

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Temas'),
        actions: [
          PopupMenuButton<String>(
            onSelected: (v) async {
              if (v == 'update') {
                checkUpdate(context);
              } else if (v == 'out') {
                await prefs.remove('room');
                await prefs.remove('name');
                widget.onLogout();
              }
            },
            itemBuilder: (_) => [
              PopupMenuItem(
                  enabled: false,
                  child: Text('Código: $room · versión $_buildNumber')),
              const PopupMenuItem(
                  value: 'update', child: Text('Buscar actualización')),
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
                final unread = msgs
                    .where((m) => m['sender_id'] != deviceId && !isHeard(m['id'] as String))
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
  List<Map<String, dynamic>> msgs = []; // de más antiguo a más nuevo
  final textC = TextEditingController();
  final rec = AudioRecorder();
  final selected = <String>{}; // ids de mensajes seleccionados para borrar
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
        .order('created_at', ascending: true)
        .listen((d) {
      if (!mounted) return;
      final s = sorted(d);
      // Los textos se dan por vistos al abrir el chat; los audios, al escucharlos
      markHeard(s.where((m) => m['kind'] == 'text').map((m) => m['id'] as String));
      setState(() => msgs = s);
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
    // Calidad de voz: mono y 48 kbps (~0,35 MB por minuto)
    await rec.start(
      const RecordConfig(
        encoder: AudioEncoder.aacLc,
        bitRate: 48000,
        sampleRate: 22050,
        numChannels: 1,
      ),
      path: path,
    );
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

  void _toggleSelect(String id) =>
      setState(() => selected.remove(id) ? null : selected.add(id));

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

  Future<void> _deleteThisTopic() async {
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
    return PopScope(
      canPop: selected.isEmpty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(selected.clear);
      },
      child: Scaffold(
      backgroundColor: const Color(0xFF0B141A),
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
                  tooltip: 'Borrar',
                  icon: const Icon(Icons.delete),
                  onPressed: _deleteSelected,
                ),
              ],
            )
          : AppBar(
              title: Text('${widget.topic['emoji']} ${widget.topic['name']}'),
              actions: [
                PopupMenuButton<String>(
                  onSelected: (v) {
                    if (v == 'all') _deleteAll();
                    if (v == 'topic') _deleteThisTopic();
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 'all', child: Text('Borrar todos los mensajes')),
                    PopupMenuItem(value: 'topic', child: Text('Borrar este tema')),
                  ],
                ),
              ],
            ),
      body: Column(
        children: [
          Expanded(
            child: msgs.isEmpty
                ? const Center(child: Text('Manda el primer audio 🎤'))
                : ListView.builder(
                    // reverse: el final de la lista (lo más nuevo) queda abajo
                    reverse: true,
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
                    itemCount: msgs.length,
                    itemBuilder: (c, i) {
                      final m = msgs[msgs.length - 1 - i];
                      final id = m['id'] as String;
                      return Bubble(
                        key: ValueKey(id),
                        m: m,
                        selecting: selected.isNotEmpty,
                        selected: selected.contains(id),
                        onToggle: () => _toggleSelect(id),
                      );
                    },
                  ),
          ),
          if (sending) const LinearProgressIndicator(),
          _inputBar(),
        ],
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
  const Bubble({
    super.key,
    required this.m,
    required this.selecting,
    required this.selected,
    required this.onToggle,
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

  bool get isAudio => widget.m['kind'] == 'audio';
  String get id => widget.m['id'] as String;
  bool get mine => widget.m['sender_id'] == deviceId;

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
    markHeard([id]);
    setState(() {});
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
    final t = DateTime.parse(m['created_at'] as String).toLocal();
    final time =
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    final screenW = MediaQuery.of(context).size.width;
    final maxMs = max(dur.inMilliseconds, 1).toDouble();
    final unheard = isAudio && !mine && !isHeard(id);

    // El audio es más ancho cuanto más dura (entre 200 px y el 72 % de la pantalla)
    final minW = 200.0;
    final maxW = max(minW, screenW * 0.72);
    final audioW = minW + (maxW - minW) * (min(dur.inSeconds, 90) / 90);

    final bg = mine ? const Color(0xFF005C4B) : const Color(0xFF202C33);
    final radius = BorderRadius.only(
      topLeft: Radius.circular(mine ? 14 : 3),
      topRight: Radius.circular(mine ? 3 : 14),
      bottomLeft: const Radius.circular(14),
      bottomRight: const Radius.circular(14),
    );

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onLongPress: widget.onToggle,
      onTap: widget.selecting ? widget.onToggle : null,
      child: Container(
        color: widget.selected
            ? Colors.teal.withValues(alpha: 0.28)
            : Colors.transparent,
        child: AbsorbPointer(
          absorbing: widget.selecting,
          child: Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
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
          border: unheard
              ? Border.all(color: Colors.redAccent.withValues(alpha: 0.7), width: 1.2)
              : null,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (isAudio)
              SizedBox(
                width: audioW,
                child: Row(
                  children: [
                    if (unheard)
                      const Padding(
                        padding: EdgeInsets.only(right: 2),
                        child: Icon(Icons.error, color: Colors.redAccent, size: 20),
                      ),
                    IconButton(
                      onPressed: _toggle,
                      icon: Icon(playing ? Icons.pause_circle : Icons.play_circle),
                      iconSize: 36,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
                    ),
                    Expanded(
                      child: SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: 3,
                          thumbShape:
                              const RoundSliderThumbShape(enabledThumbRadius: 6),
                          overlayShape:
                              const RoundSliderOverlayShape(overlayRadius: 12),
                        ),
                        child: Slider(
                          value: pos.inMilliseconds.toDouble().clamp(0, maxMs),
                          max: maxMs,
                          onChanged: (v) =>
                              player?.seek(Duration(milliseconds: v.round())),
                        ),
                      ),
                    ),
                    InkWell(
                      onTap: _cycleSpeed,
                      borderRadius: BorderRadius.circular(12),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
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
                child: Text('${m['body'] ?? ''}', style: const TextStyle(fontSize: 16)),
              ),
            Text(
              isAudio ? '${fmt(dur.inSeconds)} · $time' : time,
              style: const TextStyle(fontSize: 11, color: Colors.white60),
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
