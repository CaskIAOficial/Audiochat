import 'dart:async';
import 'dart:math';
import 'dart:ui' show FontFeature;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// Servidores TURN opcionales (hueco para el futuro). Vacío = solo STUN gratis.
/// Ejemplo: {'urls': 'turn:mi-servidor:3478', 'username': 'u', 'credential': 'p'}
const List<Map<String, dynamic>> kTurnServers = [];

const List<String> _stunUrls = [
  'stun:stun.l.google.com:19302',
  'stun:stun1.l.google.com:19302',
];

/// Segundos que suena una llamada sin respuesta.
const int _ringSeconds = 45;

enum CallPhase { idle, calling, ringing, connecting, connected, reconnecting }

/// Segundos que se sigue intentando recuperar una llamada sin cobertura antes
/// de rendirse (cada 4 s se reintenta sola).
const int _reconnectGiveUpSeconds = 120;
const int _reconnectEverySeconds = 4;

/// Servicio en primer plano de Android: mantiene micrófono y red vivos al
/// cambiar de app o con la pantalla apagada.
const MethodChannel _nativeCall = MethodChannel('audiochat/call_service');

String formatCallData(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
}

String formatCallTime(int seconds) {
  final h = seconds ~/ 3600;
  final m = ((seconds % 3600) ~/ 60).toString().padLeft(2, '0');
  final s = (seconds % 60).toString().padLeft(2, '0');
  return h > 0 ? '$h:$m:$s' : '$m:$s';
}

/// Llamadas de voz entre los dos móviles. El audio va directo de móvil a móvil
/// (WebRTC). Supabase Realtime solo lleva mensajes pequeños de señalización
/// (invitar, aceptar, oferta, respuesta, candidatos, colgar): no se guarda nada
/// en la base de datos ni en el almacenamiento.
class CallService extends ChangeNotifier {
  CallService._();
  static final CallService instance = CallService._();

  // Configuración de la sala actual
  String _deviceId = '';
  String _myName = '';
  RealtimeChannel? _channel;
  String _channelKey = '';

  // Estado visible
  CallPhase phase = CallPhase.idle;
  String peerName = '';
  bool muted = false;
  bool speakerOn = false;
  int seconds = 0;
  String? notice; // mensaje corto al terminar (por ejemplo "No contesta")
  bool minimized = false; // la llamada sigue, pero se ve la app con una barra arriba
  int dataBytes = 0; // datos gastados en esta llamada (enviados + recibidos)
  int reconnectLeft = 0; // segundos que faltan para rendirse al reconectar
  int reconnectAttempt = 0;
  List<MediaDeviceInfo> outputs = [];
  String? outputId;

  /// Lo asigna la app: guarda en el chat el mensaje "Llamada finalizada".
  Future<void> Function(String topicId, String text)? onCallLog;
  String _topicId = '';
  bool _connectedOnce = false;
  DateTime? _startedAt;
  DateTime? _reconnectStart;
  Timer? _reconnectTimer;
  Timer? _graceTimer;
  bool _statsBusy = false;
  final Map<String, int> _pairMax = {};
  String? _lastOfferSdp;
  Map<String, dynamic>? _lastAnswer;

  // Estado interno de la llamada
  String _callId = '';
  bool _isCaller = false;
  RTCPeerConnection? _pc;
  MediaStream? _localStream;
  final List<RTCIceCandidate> _pendingIce = [];
  bool _remoteSet = false;
  Timer? _inviteTimer;
  Timer? _ringTimeout;
  Timer? _clock;
  Future<void> _queue = Future.value();

  bool get inCall => phase != CallPhase.idle;

  /// Se llama cada vez que cambian sala, dispositivo o nombre. No hace nada
  /// si no ha cambiado nada.
  void configure({required String room, required String deviceId, required String name}) {
    _myName = name;
    if (room.isEmpty || deviceId.isEmpty) return;
    final key = '$room|$deviceId';
    if (key == _channelKey && _channel != null) return;
    _deviceId = deviceId;
    _channelKey = key;
    final old = _channel;
    if (old != null) {
      unawaited(Supabase.instance.client.removeChannel(old));
    }
    final channel = Supabase.instance.client.channel(
      'call:$room',
      opts: const RealtimeChannelConfig(self: false, ack: false),
    );
    channel.onBroadcast(event: 'signal', callback: _onBroadcast).subscribe();
    _channel = channel;
  }

  // ───────────────────────── Señalización ─────────────────────────

  void _send(String kind, [Map<String, dynamic> extra = const {}]) {
    final channel = _channel;
    if (channel == null) return;
    final payload = <String, dynamic>{
      'k': kind,
      'cid': _callId,
      'from': _deviceId,
      'name': _myName,
      ...extra,
    };
    channel.sendBroadcastMessage(event: 'signal', payload: payload).catchError((Object e) {
      debugPrint('Audiochat llamada: no se pudo enviar $kind: $e');
      return ChannelResponse.error;
    });
  }

  void _onBroadcast(Map<String, dynamic> raw) {
    final inner = raw['payload'];
    final data = Map<String, dynamic>.from(inner is Map ? inner : raw);
    if (data['from'] == _deviceId || data['k'] == null) return;
    // Procesar de uno en uno y en orden (oferta antes que candidatos).
    _queue = _queue.then((_) => _handle(data)).catchError((Object e) {
      debugPrint('Audiochat llamada: error procesando señal: $e');
    });
  }

  Future<void> _handle(Map<String, dynamic> d) async {
    final kind = d['k'] as String;
    final cid = '${d['cid'] ?? ''}';
    final name = '${d['name'] ?? 'Tu amigo'}';
    switch (kind) {
      case 'invite':
        if (phase == CallPhase.idle) {
          _callId = cid;
          _isCaller = false;
          peerName = name;
          notice = null;
          _setPhase(CallPhase.ringing);
          _ringTimeout?.cancel();
          _ringTimeout = Timer(const Duration(seconds: _ringSeconds + 5), () {
            if (phase == CallPhase.ringing) _finish('Llamada perdida de $peerName');
          });
        } else if (cid != _callId) {
          _sendFor(cid, 'busy');
        }
        break;
      case 'busy':
        if (cid == _callId && phase == CallPhase.calling) _finish('$name está en otra llamada');
        break;
      case 'accept':
        if (cid == _callId && _isCaller && phase == CallPhase.calling) {
          _inviteTimer?.cancel();
          _ringTimeout?.cancel();
          _setPhase(CallPhase.connecting);
          await _startPeer();
          final offer = await _pc!.createOffer({'offerToReceiveAudio': 1, 'offerToReceiveVideo': 0});
          await _pc!.setLocalDescription(offer);
          _lastOfferSdp = offer.sdp;
          _send('offer', {'sdp': offer.sdp, 'sdpType': offer.type});
        }
        break;
      case 'offer':
        if (cid == _callId && !_isCaller && _pc != null) {
          // Misma oferta repetida (el otro móvil reintenta sin cobertura):
          // se reenvía la misma respuesta sin tocar la conexión.
          if (_lastOfferSdp == '${d['sdp']}' && _lastAnswer != null) {
            _send('answer', _lastAnswer!);
            break;
          }
          await _pc!.setRemoteDescription(RTCSessionDescription('${d['sdp']}', '${d['sdpType']}'));
          _lastOfferSdp = '${d['sdp']}';
          _remoteSet = true;
          await _flushIce();
          final answer = await _pc!.createAnswer({'offerToReceiveAudio': 1, 'offerToReceiveVideo': 0});
          await _pc!.setLocalDescription(answer);
          _lastAnswer = {'sdp': answer.sdp, 'sdpType': answer.type};
          _send('answer', _lastAnswer!);
        }
        break;
      case 'answer':
        if (cid == _callId && _isCaller && _pc != null) {
          final st = await _pc!.getSignalingState();
          if (st != RTCSignalingState.RTCSignalingStateHaveLocalOffer) break; // respuesta repetida
          await _pc!.setRemoteDescription(RTCSessionDescription('${d['sdp']}', '${d['sdpType']}'));
          _remoteSet = true;
          await _flushIce();
        }
        break;
      case 'ice':
        if (cid == _callId && inCall) {
          final c = RTCIceCandidate(
            '${d['cand']}',
            d['mid'] as String?,
            (d['mline'] as num?)?.toInt(),
          );
          if (_pc != null && _remoteSet) {
            await _pc!.addCandidate(c);
          } else {
            _pendingIce.add(c);
          }
        }
        break;
      case 'hangup':
        if (cid == _callId && inCall) {
          final wasRinging = phase == CallPhase.ringing;
          _finish(wasRinging ? 'Llamada perdida de $peerName' : 'Llamada terminada');
        }
        break;
    }
  }

  void _sendFor(String cid, String kind) {
    final keep = _callId;
    _callId = cid;
    _send(kind);
    _callId = keep;
  }

  Future<void> _flushIce() async {
    final pending = List<RTCIceCandidate>.from(_pendingIce);
    _pendingIce.clear();
    for (final c in pending) {
      await _pc?.addCandidate(c);
    }
  }

  // ───────────────────────── Acciones del usuario ─────────────────────────

  /// Llama al otro móvil. [ringPush] envía el aviso push (zumbador) por si la
  /// app del otro móvil está cerrada; mientras tanto la invitación se repite.
  Future<void> startCall({Future<void> Function()? ringPush, String topicId = ''}) async {
    if (inCall || _channel == null) return;
    _topicId = topicId;
    minimized = false;
    _callId = _newId();
    _isCaller = true;
    peerName = '';
    notice = null;
    _setPhase(CallPhase.calling);
    if (ringPush != null) {
      unawaited(ringPush().catchError((Object e) => debugPrint('Audiochat llamada: aviso push: $e')));
    }
    _send('invite');
    var ticks = 0;
    _inviteTimer?.cancel();
    _inviteTimer = Timer.periodic(const Duration(seconds: 3), (t) {
      ticks++;
      if (phase != CallPhase.calling) {
        t.cancel();
      } else if (ticks * 3 >= _ringSeconds) {
        t.cancel();
        _send('hangup');
        _finish('No contesta');
      } else {
        _send('invite');
      }
    });
  }

  Future<void> accept() async {
    if (phase != CallPhase.ringing) return;
    _ringTimeout?.cancel();
    _setPhase(CallPhase.connecting);
    try {
      await _startPeer();
    } catch (e) {
      _send('hangup');
      _finish('No se pudo usar el micrófono');
      return;
    }
    _send('accept');
  }

  void reject() {
    if (phase != CallPhase.ringing) return;
    _send('hangup');
    _finish('');
  }

  void hangUp() {
    if (!inCall) return;
    _send('hangup');
    _send('hangup');
    _finish('');
  }

  void toggleMute() {
    muted = !muted;
    for (final t in _localStream?.getAudioTracks() ?? <MediaStreamTrack>[]) {
      t.enabled = !muted;
    }
    notifyListeners();
  }

  Future<void> toggleSpeaker() async {
    speakerOn = !speakerOn;
    try {
      await Helper.setSpeakerphoneOn(speakerOn);
    } catch (e) {
      debugPrint('Audiochat llamada: altavoz: $e');
    }
    notifyListeners();
  }

  void setMinimized(bool v) {
    minimized = v;
    notifyListeners();
  }

  /// Lista las salidas de audio (altavoz, auricular, Bluetooth, cascos).
  Future<void> refreshOutputs() async {
    try {
      final all = await navigator.mediaDevices.enumerateDevices();
      outputs = all.where((d) => d.kind == 'audiooutput').toList();
    } catch (e) {
      outputs = [];
      debugPrint('Audiochat llamada: salidas de audio: $e');
    }
    notifyListeners();
  }

  Future<void> chooseOutput(String deviceId) async {
    try {
      await Helper.selectAudioOutput(deviceId);
      outputId = deviceId;
    } catch (e) {
      debugPrint('Audiochat llamada: cambiar salida: $e');
    }
    notifyListeners();
  }

  // ───────────────────────── Reconexión sin cobertura ─────────────────────────

  void _beginReconnect() {
    if (!inCall || phase == CallPhase.reconnecting) return;
    if (!_connectedOnce) {
      _send('hangup');
      _finish('Se cortó la conexión');
      return;
    }
    _reconnectStart = DateTime.now();
    reconnectAttempt = 0;
    reconnectLeft = _reconnectGiveUpSeconds;
    _setPhase(CallPhase.reconnecting);
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer.periodic(const Duration(seconds: 1), (_) => _reconnectTick());
    unawaited(_reconnectTick(force: true));
  }

  int _tickCount = 0;

  Future<void> _reconnectTick({bool force = false}) async {
    if (phase != CallPhase.reconnecting) {
      _reconnectTimer?.cancel();
      return;
    }
    final elapsed = DateTime.now().difference(_reconnectStart ?? DateTime.now()).inSeconds;
    reconnectLeft = max(0, _reconnectGiveUpSeconds - elapsed);
    notifyListeners();
    if (elapsed >= _reconnectGiveUpSeconds) {
      _send('hangup');
      _finish('Sin cobertura: llamada terminada');
      return;
    }
    if (!force && elapsed % _reconnectEverySeconds != 0) return;
    _tickCount++;
    reconnectAttempt = _tickCount;
    // Solo quien llamó propone la nueva conexión; el otro la acepta.
    if (!_isCaller || _pc == null) return;
    try {
      final st = await _pc!.getSignalingState();
      if (st == RTCSignalingState.RTCSignalingStateHaveLocalOffer && _lastOfferSdp != null) {
        _send('offer', {'sdp': _lastOfferSdp, 'sdpType': 'offer'});
        return;
      }
      _remoteSet = false;
      final offer = await _pc!.createOffer({
        'iceRestart': true,
        'offerToReceiveAudio': 1,
        'offerToReceiveVideo': 0,
      });
      await _pc!.setLocalDescription(offer);
      _lastOfferSdp = offer.sdp;
      _send('offer', {'sdp': offer.sdp, 'sdpType': offer.type});
    } catch (e) {
      debugPrint('Audiochat llamada: reintento de conexión: $e');
    }
  }

  // ───────────────────────── Datos y tiempo ─────────────────────────

  Future<void> _tick() async {
    final start = _startedAt;
    if (start != null) seconds = DateTime.now().difference(start).inSeconds;
    notifyListeners();
    if (_statsBusy || _pc == null) return;
    _statsBusy = true;
    try {
      final reports = await _pc!.getStats();
      var fallback = 0;
      for (final r in reports) {
        final v = r.values;
        int n(String k) => int.tryParse('${v[k] ?? 0}') ?? 0;
        if (r.type == 'candidate-pair') {
          final total = n('bytesSent') + n('bytesReceived');
          if (total > (_pairMax[r.id] ?? 0)) _pairMax[r.id] = total;
        } else if (r.type == 'outbound-rtp') {
          fallback += n('bytesSent');
        } else if (r.type == 'inbound-rtp') {
          fallback += n('bytesReceived');
        }
      }
      var sum = 0;
      for (final b in _pairMax.values) {
        sum += b;
      }
      final value = sum > 0 ? sum : fallback;
      if (value > dataBytes) dataBytes = value;
      notifyListeners();
    } catch (_) {
    } finally {
      _statsBusy = false;
    }
  }

  // ───────────────────────── WebRTC ─────────────────────────

  Future<void> _startPeer() async {
    dataBytes = 0;
    _pairMax.clear();
    _lastOfferSdp = null;
    _lastAnswer = null;
    _connectedOnce = false;
    _tickCount = 0;
    try {
      await _nativeCall.invokeMethod('start', {'title': peerName.isEmpty ? 'Llamada de voz' : 'Llamada con $peerName'});
    } catch (e) {
      debugPrint('Audiochat llamada: servicio en primer plano: $e');
    }
    final stream = await navigator.mediaDevices.getUserMedia({
      'audio': {'echoCancellation': true, 'noiseSuppression': true, 'autoGainControl': true},
      'video': false,
    });
    _localStream = stream;
    final pc = await createPeerConnection({
      'iceServers': [
        {'urls': _stunUrls},
        ...kTurnServers,
      ],
      'sdpSemantics': 'unified-plan',
    });
    _pc = pc;
    _remoteSet = false;
    for (final track in stream.getAudioTracks()) {
      await pc.addTrack(track, stream);
    }
    pc.onIceCandidate = (RTCIceCandidate c) {
      final cand = c.candidate;
      if (cand == null || cand.isEmpty) return;
      _send('ice', {'cand': cand, 'mid': c.sdpMid, 'mline': c.sdpMLineIndex});
    };
    pc.onConnectionState = (RTCPeerConnectionState s) {
      if (!inCall) return;
      if (s == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _graceTimer?.cancel();
        _reconnectTimer?.cancel();
        if (phase != CallPhase.connected) {
          final wasReconnect = phase == CallPhase.reconnecting;
          _setPhase(CallPhase.connected);
          if (!wasReconnect || _startedAt == null) {
            _startedAt = DateTime.now();
            seconds = 0;
          }
          _connectedOnce = true;
          _clock?.cancel();
          _clock = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
          unawaited(Helper.setSpeakerphoneOn(speakerOn).catchError((Object _) {}));
          unawaited(refreshOutputs());
        }
      } else if (s == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
        // Suele recuperarse solo; si en 3 s no, se empieza a reconectar.
        _graceTimer?.cancel();
        _graceTimer = Timer(const Duration(seconds: 3), _beginReconnect);
      } else if (s == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        _graceTimer?.cancel();
        _beginReconnect();
      }
    };
    // Si el otro lado se fue sin avisar, se detecta al desconectarse del todo.
    pc.onIceConnectionState = (RTCIceConnectionState s) {
      if (s == RTCIceConnectionState.RTCIceConnectionStateClosed && inCall) {
        _finish('Llamada terminada');
      }
    };
  }

  // ───────────────────────── Utilidades ─────────────────────────

  void _setPhase(CallPhase p) {
    phase = p;
    notifyListeners();
  }

  void _finish(String message) {
    _inviteTimer?.cancel();
    _ringTimeout?.cancel();
    _clock?.cancel();
    _reconnectTimer?.cancel();
    _graceTimer?.cancel();
    unawaited(_nativeCall.invokeMethod('stop').catchError((Object _) {}));
    // Mensaje "Llamada finalizada" en el chat (lo guarda quien llamó y le
    // llega al otro como cualquier mensaje).
    if (_connectedOnce && _isCaller && _topicId.isNotEmpty && onCallLog != null) {
      final start = _startedAt;
      final secs = start == null ? seconds : DateTime.now().difference(start).inSeconds;
      final text = '📞 Llamada finalizada · ${formatCallTime(secs)} · ${formatCallData(dataBytes)}';
      unawaited(onCallLog!(_topicId, text).catchError((Object e) => debugPrint('Audiochat llamada: aviso en chat: $e')));
    }
    _connectedOnce = false;
    _startedAt = null;
    minimized = false;
    outputs = [];
    outputId = null;
    final pc = _pc;
    final stream = _localStream;
    _pc = null;
    _localStream = null;
    _pendingIce.clear();
    _remoteSet = false;
    muted = false;
    if (speakerOn) {
      speakerOn = false;
      unawaited(Helper.setSpeakerphoneOn(false).catchError((Object _) {}));
    }
    // Soltar el micrófono siempre, también si algo falla al cerrar.
    unawaited(() async {
      try {
        for (final t in stream?.getTracks() ?? <MediaStreamTrack>[]) {
          await t.stop();
        }
        await stream?.dispose();
      } catch (_) {}
      try {
        await pc?.close();
      } catch (_) {}
    }());
    _callId = '';
    notice = message.isEmpty ? null : message;
    phase = CallPhase.idle;
    notifyListeners();
    if (notice != null) {
      Timer(const Duration(seconds: 4), () {
        if (phase == CallPhase.idle && notice == message) {
          notice = null;
          notifyListeners();
        }
      });
    }
  }

  static String _newId() {
    final r = Random.secure();
    return List.generate(16, (_) => r.nextInt(16).toRadixString(16)).join();
  }
}

/// Envuelve toda la app: muestra la pantalla de llamada por encima de lo demás
/// (llamada entrante, saliente o en curso) y mantiene la sala configurada.
class CallHost extends StatefulWidget {
  const CallHost({
    super.key,
    required this.room,
    required this.deviceId,
    required this.name,
    required this.child,
  });
  final String room;
  final String deviceId;
  final String name;
  final Widget child;
  @override
  State<CallHost> createState() => _CallHostState();
}

class _CallHostState extends State<CallHost> {
  final CallService _svc = CallService.instance;

  @override
  void initState() {
    super.initState();
    _svc.addListener(_changed);
    _configure();
  }

  @override
  void didUpdateWidget(CallHost old) {
    super.didUpdateWidget(old);
    _configure();
  }

  void _configure() => _svc.configure(
        room: widget.room,
        deviceId: widget.deviceId,
        name: widget.name,
      );

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _svc.removeListener(_changed);
    super.dispose();
  }

  bool _showOutputs = false;

  String _status() {
    switch (_svc.phase) {
      case CallPhase.calling:
        return 'Llamando…';
      case CallPhase.ringing:
        return 'Llamada entrante';
      case CallPhase.connecting:
        return 'Conectando…';
      case CallPhase.connected:
        return formatCallTime(_svc.seconds);
      case CallPhase.reconnecting:
        return 'Reconectando… (${_svc.reconnectLeft} s)';
      case CallPhase.idle:
        return '';
    }
  }

  bool get _live => _svc.phase == CallPhase.connected || _svc.phase == CallPhase.reconnecting;

  IconData _outputIcon(MediaDeviceInfo d) {
    final l = d.label.toLowerCase();
    if (l.contains('blue')) return Icons.bluetooth_audio;
    if (l.contains('head') || l.contains('wired')) return Icons.headphones;
    if (l.contains('ear')) return Icons.phone_in_talk;
    return Icons.volume_up;
  }

  String _outputName(MediaDeviceInfo d) {
    final l = d.label.toLowerCase();
    if (l.contains('blue')) return 'Bluetooth';
    if (l.contains('head') || l.contains('wired')) return 'Auriculares';
    if (l.contains('ear')) return 'Auricular';
    if (l.contains('speaker')) return 'Altavoz';
    return d.label.isEmpty ? 'Salida' : d.label;
  }

  Widget _round(IconData icon, Color color, VoidCallback? onTap, String label) {
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Material(
        color: color,
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(width: 68, height: 68, child: Icon(icon, color: Colors.white, size: 32)),
        ),
      ),
      const SizedBox(height: 8),
      Text(label, style: const TextStyle(color: Colors.white70, fontSize: 13)),
    ]);
  }

  Widget _panel() {
    final ringing = _svc.phase == CallPhase.ringing;
    final active = _svc.phase == CallPhase.connected ||
        _svc.phase == CallPhase.connecting ||
        _svc.phase == CallPhase.reconnecting;
    final title = _svc.peerName.isEmpty ? 'Llamada de voz' : _svc.peerName;
    return Positioned.fill(
      child: Material(
        color: const Color(0xFF100B18),
        child: SafeArea(
          child: Column(children: [
            const Spacer(flex: 2),
            const CircleAvatar(
              radius: 54,
              backgroundColor: Colors.white12,
              child: Icon(Icons.person, size: 64, color: Colors.white70),
            ),
            const SizedBox(height: 22),
            Text(title,
                style: const TextStyle(color: Colors.white, fontSize: 26, fontWeight: FontWeight.w600)),
            const SizedBox(height: 8),
            Text(_status(),
                style: TextStyle(
                    color: _svc.phase == CallPhase.reconnecting ? Colors.orangeAccent : Colors.white70,
                    fontSize: 22,
                    fontFeatures: const [FontFeature.tabularFigures()])),
            if (_live) ...[
              const SizedBox(height: 8),
              Text('Datos: ${formatCallData(_svc.dataBytes)}',
                  style: const TextStyle(color: Colors.white54, fontSize: 15)),
            ],
            if (_svc.phase == CallPhase.reconnecting)
              const Padding(
                padding: EdgeInsets.fromLTRB(32, 10, 32, 0),
                child: Text('Sin cobertura. Se reintenta sola; si vuelve la señal, la llamada sigue.',
                    textAlign: TextAlign.center, style: TextStyle(color: Colors.white38, fontSize: 13)),
              ),
            const Spacer(flex: 3),
            if (_showOutputs && active && _svc.outputs.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 16, left: 16, right: 16),
                child: Wrap(spacing: 8, runSpacing: 8, alignment: WrapAlignment.center, children: [
                  for (final d in _svc.outputs)
                    ChoiceChip(
                      avatar: Icon(_outputIcon(d), size: 18),
                      label: Text(_outputName(d)),
                      selected: _svc.outputId == d.deviceId,
                      onSelected: (_) {
                        _svc.chooseOutput(d.deviceId);
                        setState(() => _showOutputs = false);
                      },
                    ),
                ]),
              ),
            if (ringing)
              Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
                _round(Icons.call_end, Colors.red, _svc.reject, 'Rechazar'),
                _round(Icons.call, Colors.green, _svc.accept, 'Aceptar'),
              ])
            else ...[
              if (active)
                Padding(
                  padding: const EdgeInsets.only(bottom: 26),
                  child: Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
                    _round(_svc.muted ? Icons.mic_off : Icons.mic,
                        _svc.muted ? Colors.white30 : Colors.white12, _svc.toggleMute,
                        _svc.muted ? 'Silenciado' : 'Micrófono'),
                    _round(_svc.speakerOn ? Icons.volume_up : Icons.volume_down,
                        _svc.speakerOn ? Colors.white30 : Colors.white12, _svc.toggleSpeaker,
                        'Altavoz'),
                    _round(Icons.bluetooth_audio, _showOutputs ? Colors.white30 : Colors.white12, () async {
                      await _svc.refreshOutputs();
                      if (mounted) setState(() => _showOutputs = !_showOutputs);
                    }, 'Salida'),
                    _round(Icons.close_fullscreen, Colors.white12, () => _svc.setMinimized(true), 'Minimizar'),
                  ]),
                ),
              _round(Icons.call_end, Colors.red, _svc.hangUp, 'Colgar'),
            ],
            const SizedBox(height: 40),
          ]),
        ),
      ),
    );
  }

  /// Barra verde arriba cuando la llamada está minimizada: se sigue usando la
  /// app y un toque vuelve a la pantalla de llamada.
  Widget _banner() {
    final reconnecting = _svc.phase == CallPhase.reconnecting;
    final text = reconnecting
        ? 'Reconectando… (${_svc.reconnectLeft} s)'
        : _svc.phase == CallPhase.connected
            ? 'Llamada en curso · ${formatCallTime(_svc.seconds)} · ${formatCallData(_svc.dataBytes)}'
            : 'Conectando…';
    return Positioned(
      top: 0,
      left: 0,
      right: 0,
      child: Material(
        color: reconnecting ? Colors.orange.shade800 : Colors.green.shade700,
        child: SafeArea(
          bottom: false,
          child: InkWell(
            onTap: () => _svc.setMinimized(false),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              child: Row(children: [
                const Icon(Icons.call, color: Colors.white, size: 18),
                const SizedBox(width: 8),
                Expanded(
                    child: Text(text,
                        style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w600))),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.call_end, color: Colors.white, size: 20),
                  onPressed: _svc.hangUp,
                ),
              ]),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final notice = _svc.notice;
    return Stack(children: [
      Positioned.fill(child: widget.child),
      if (_svc.inCall && !_svc.minimized) _panel(),
      if (_svc.inCall && _svc.minimized && _svc.phase != CallPhase.ringing) _banner(),
      if (!_svc.inCall && notice != null)
        Positioned(
          left: 24,
          right: 24,
          bottom: 90,
          child: IgnorePointer(
            child: Material(
              color: Colors.black87,
              borderRadius: BorderRadius.circular(12),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                child: Text(notice,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white, fontSize: 15)),
              ),
            ),
          ),
        ),
    ]);
  }
}
