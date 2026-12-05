import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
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

enum CallPhase { idle, calling, ringing, connecting, connected }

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
          _send('offer', {'sdp': offer.sdp, 'sdpType': offer.type});
        }
        break;
      case 'offer':
        if (cid == _callId && !_isCaller && _pc != null) {
          await _pc!.setRemoteDescription(RTCSessionDescription('${d['sdp']}', '${d['sdpType']}'));
          _remoteSet = true;
          await _flushIce();
          final answer = await _pc!.createAnswer({'offerToReceiveAudio': 1, 'offerToReceiveVideo': 0});
          await _pc!.setLocalDescription(answer);
          _send('answer', {'sdp': answer.sdp, 'sdpType': answer.type});
        }
        break;
      case 'answer':
        if (cid == _callId && _isCaller && _pc != null) {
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
  Future<void> startCall({Future<void> Function()? ringPush}) async {
    if (inCall || _channel == null) return;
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

  // ───────────────────────── WebRTC ─────────────────────────

  Future<void> _startPeer() async {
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
      if (s == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        if (phase != CallPhase.connected) {
          _setPhase(CallPhase.connected);
          seconds = 0;
          _clock?.cancel();
          _clock = Timer.periodic(const Duration(seconds: 1), (_) {
            seconds++;
            notifyListeners();
          });
          unawaited(Helper.setSpeakerphoneOn(speakerOn).catchError((Object _) {}));
        }
      } else if (s == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        _send('hangup');
        _finish('Se cortó la conexión');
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

  String _status() {
    switch (_svc.phase) {
      case CallPhase.calling:
        return 'Llamando…';
      case CallPhase.ringing:
        return 'Llamada entrante';
      case CallPhase.connecting:
        return 'Conectando…';
      case CallPhase.connected:
        final m = (_svc.seconds ~/ 60).toString().padLeft(2, '0');
        final s = (_svc.seconds % 60).toString().padLeft(2, '0');
        return '$m:$s';
      case CallPhase.idle:
        return '';
    }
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
    final active = _svc.phase == CallPhase.connected || _svc.phase == CallPhase.connecting;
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
            Text(_status(), style: const TextStyle(color: Colors.white70, fontSize: 18)),
            const Spacer(flex: 3),
            if (ringing)
              Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
                _round(Icons.call_end, Colors.red, _svc.reject, 'Rechazar'),
                _round(Icons.call, Colors.green, _svc.accept, 'Aceptar'),
              ])
            else
              Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
                if (active)
                  _round(_svc.muted ? Icons.mic_off : Icons.mic,
                      _svc.muted ? Colors.white30 : Colors.white12, _svc.toggleMute,
                      _svc.muted ? 'Silenciado' : 'Micrófono'),
                _round(Icons.call_end, Colors.red, _svc.hangUp, 'Colgar'),
                if (active)
                  _round(_svc.speakerOn ? Icons.volume_up : Icons.volume_down,
                      _svc.speakerOn ? Colors.white30 : Colors.white12, _svc.toggleSpeaker,
                      'Altavoz'),
              ]),
            const SizedBox(height: 48),
          ]),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final notice = _svc.notice;
    return Stack(children: [
      Positioned.fill(child: widget.child),
      if (_svc.inCall) _panel(),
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
