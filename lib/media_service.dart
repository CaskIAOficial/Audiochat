import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/services.dart';

/// Cliente independiente para multimedia. No usa ni modifica la conexión
/// Supabase principal de Audiochat (Famiter).
class MediaService {
  MediaService._();
  static final MediaService instance = MediaService._();

  static const String _baseUrl = 'https://snmxeeegspcuyqzgrzhf.supabase.co';
  static const String _publishableKey = 'sb_publishable_iVgblNctSXKcQOsvdL_ABQ_h9LhF09o';
  static const int maxFileBytes = 45 * 1024 * 1024;

  Directory? _directory;
  final Set<String> _downloadsInFlight = {};
  final Set<String> _acknowledged = {};
  bool _uploading = false;
  static const _queueKey = 'audiochat_media_upload_queue_v1';
  static const _gallerySavedKey = 'audiochat_gallery_saved_media_v1';
  static const _downloadRetryKey = 'audiochat_media_download_retry_v1';
  static const int _maxAutomaticDownloadAttempts = 6;
  static const MethodChannel _galleryChannel = MethodChannel('audiochat/media_gallery');

  Future<List<Map<String, dynamic>>> _readUploadQueue() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(_queueKey);
    if (raw == null || raw.isEmpty) return [];
    try { return (jsonDecode(raw) as List).map((e) => Map<String, dynamic>.from(e as Map)).toList(); }
    catch (_) { return []; }
  }

  Future<void> _writeUploadQueue(List<Map<String, dynamic>> queue) async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_queueKey, jsonEncode(queue));
  }

  Future<int> pendingUploadCount() async => (await _readUploadQueue()).length;

  Future<Directory> _mediaDirectory() async {
    if (_directory != null) return _directory!;
    final base = await getApplicationDocumentsDirectory();
    final dir = Directory('${base.path}/media');
    if (!await dir.exists()) await dir.create(recursive: true);
    _directory = dir;
    return dir;
  }

  String _extension(String mime) {
    switch (mime.toLowerCase().split(';').first.trim()) {
      case 'image/jpeg': return 'jpg';
      case 'image/png': return 'png';
      case 'image/webp': return 'webp';
      case 'image/heic': return 'heic';
      case 'image/heif': return 'heif';
      case 'video/quicktime': return 'mov';
      case 'video/webm': return 'webm';
      case 'video/mp4': return 'mp4';
      case 'application/pdf': return 'pdf';
      case 'text/plain': return 'txt';
      case 'text/csv': return 'csv';
      case 'application/rtf': return 'rtf';
      case 'application/msword': return 'doc';
      case 'application/vnd.openxmlformats-officedocument.wordprocessingml.document': return 'docx';
      case 'application/vnd.ms-excel': return 'xls';
      case 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet': return 'xlsx';
      case 'application/vnd.ms-powerpoint': return 'ppt';
      case 'application/vnd.openxmlformats-officedocument.presentationml.presentation': return 'pptx';
      case 'application/zip': return 'zip';
      case 'application/x-7z-compressed': return '7z';
      default: return 'bin';
    }
  }

  Future<File> localFile(String id, String mime) async =>
      File('${(await _mediaDirectory()).path}/$id.${_extension(mime)}');

  /// Cuenta fotos, vídeos y documentos que existen físicamente en este móvil.
  /// Ignora archivos parciales de descarga y no consulta ni modifica la nube.
  Future<Map<String, int>> localStorageStats() async {
    final dir = await _mediaDirectory();
    var count = 0;
    var bytes = 0;
    const extensions = {
      'jpg', 'jpeg', 'png', 'webp', 'heic', 'heif',
      'mov', 'webm', 'mp4', 'pdf', 'txt', 'csv', 'rtf', 'doc', 'docx',
      'xls', 'xlsx', 'ppt', 'pptx', 'zip', '7z',
    };
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File || entity.path.endsWith('.part')) continue;
      final ext = entity.path.split('.').last.toLowerCase();
      if (!extensions.contains(ext)) continue;
      try {
        final size = await entity.length();
        if (size <= 0) continue;
        count++;
        bytes += size;
      } catch (_) {}
    }
    return {'count': count, 'bytes': bytes};
  }

  Future<Map<String, dynamic>> _request({
    required String action,
    required String room,
    required String deviceId,
    String? topicId,
    String? toTopicId,
    List<String>? mediaIds,
    String? mediaId,
    String? kind,
    String? mime,
    String? sender,
    String? fileName,
    int? durationMs,
    File? uploadFile,
  }) async {
    final client = HttpClient();
    try {
      final request = await client.postUrl(Uri.parse('$_baseUrl/functions/v1/media-api'));
      request.headers.set('apikey', _publishableKey);
      request.headers.set('x-audiochat-room', room);
      request.headers.set('x-audiochat-device-id', deviceId);
      request.headers.set('x-audiochat-action', action);
      if (topicId != null) request.headers.set('x-audiochat-topic-id', topicId);
      if (toTopicId != null) request.headers.set('x-audiochat-to-topic-id', toTopicId);
      if (mediaId != null) request.headers.set('x-audiochat-media-id', mediaId);
      if (kind != null) request.headers.set('x-audiochat-kind', kind);
      if (mime != null) request.headers.set('x-audiochat-mime', mime);
      if (sender != null) request.headers.set('x-audiochat-sender', sender);
      if (fileName != null) request.headers.set('x-audiochat-filename', fileName);
      if (durationMs != null) request.headers.set('x-audiochat-duration-ms', '$durationMs');
      request.headers.contentType = uploadFile == null
          ? ContentType.json
          : ContentType.parse(mime ?? 'application/octet-stream');
      if (uploadFile != null) {
        // Enviar desde disco por bloques: evita cargar hasta 45 MB completos
        // en RAM de una sola vez, especialmente importante en móviles modestos.
        await request.addStream(uploadFile.openRead());
      } else {
        request.write(mediaIds == null ? '{}' : jsonEncode({'media_ids': mediaIds}));
      }
      final response = await request.close().timeout(const Duration(seconds: 60));
      final body = await utf8.decoder.bind(response).join();
      final decoded = body.isEmpty ? <String, dynamic>{} :
          Map<String, dynamic>.from(jsonDecode(body) as Map);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw HttpException(decoded['error']?.toString() ??
            'Error multimedia HTTP ${response.statusCode}');
      }
      return decoded;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> register(String room, String deviceId, {String? senderName}) async {
    await _request(action: 'register', room: room, deviceId: deviceId, sender: senderName);
  }

  Future<Map<String, dynamic>> list(
    String room, String deviceId, String topicId, {String? senderName}
  ) => _request(
    action: 'list', room: room, deviceId: deviceId,
    topicId: topicId, sender: senderName,
  );

  Future<Map<String, dynamic>?> getItem({
    required String room,
    required String deviceId,
    required String mediaId,
  }) async {
    final result = await _request(
      action: 'get_item', room: room, deviceId: deviceId, mediaId: mediaId,
    );
    final item = result['item'];
    return item is Map ? Map<String, dynamic>.from(item) : null;
  }

  Future<void> moveToTopic({
    required String room,
    required String deviceId,
    required String fromTopicId,
    required String toTopicId,
    required List<String> mediaIds,
  }) async {
    await _request(
      action: 'move_topic', room: room, deviceId: deviceId,
      topicId: fromTopicId, toTopicId: toTopicId, mediaIds: mediaIds,
    );
  }

  /// Elimina únicamente las copias remotas de fotos y vídeos de esta sala.
  /// Los archivos locales y la cola de subidas pendientes se conservan.
  Future<Map<String, dynamic>> deleteAllRemote(String room, String deviceId) =>
      _request(action: 'delete_all', room: room, deviceId: deviceId);

  /// Encola primero en almacenamiento local persistente. Si falla la red o no
  /// hay espacio remoto, el archivo queda pendiente y se reintenta más tarde.
  Future<bool> upload({
    required String room,
    required String deviceId,
    required String topicId,
    required String mediaId,
    required String sender,
    required String kind,
    required String mime,
    required File file,
    String? fileName,
  }) async {
    final length = await file.length();
    if (length <= 0 || length > maxFileBytes) {
      throw const HttpException('El archivo debe ocupar entre 1 byte y 45 MB.');
    }
    final local = await localFile(mediaId, mime);
    if (!await local.exists()) await file.copy(local.path);
    final queue = await _readUploadQueue();
    if (!queue.any((e) => e['mediaId'] == mediaId)) {
      queue.add({
        'room': room, 'deviceId': deviceId, 'topicId': topicId,
        'mediaId': mediaId, 'sender': sender, 'kind': kind, 'mime': mime,
        'fileName': fileName ?? file.uri.pathSegments.last,
        'localPath': local.path, 'queuedAt': DateTime.now().millisecondsSinceEpoch,
      });
      queue.sort((a, b) => (a['queuedAt'] as int).compareTo(b['queuedAt'] as int));
      await _writeUploadQueue(queue);
    }
    await flushPendingUploads();
    final remaining = await _readUploadQueue();
    return !remaining.any((e) => e['mediaId'] == mediaId);
  }

  /// Sube de uno en uno y en orden FIFO. Un fallo detiene la cola para no
  /// saltarse el archivo prioritario; el original local nunca se elimina.
  Future<int> flushPendingUploads() async {
    if (_uploading) return 0;
    _uploading = true;
    var sent = 0;
    try {
      while (true) {
        final queue = await _readUploadQueue();
        if (queue.isEmpty) break;
        final item = queue.first;
        try {
          final file = File(item['localPath'] as String);
          if (!await file.exists() || await file.length() == 0) break;
          await _request(
            action: 'upload', room: item['room'] as String,
            deviceId: item['deviceId'] as String, topicId: item['topicId'] as String,
            mediaId: item['mediaId'] as String, sender: item['sender'] as String,
            kind: item['kind'] as String, mime: item['mime'] as String,
            fileName: item['fileName'] as String?, uploadFile: file,
          );
          queue.removeAt(0);
          await _writeUploadQueue(queue);
          sent++;
        } catch (e) {
          // Sin conexión, cuota llena o error remoto: mantener este archivo
          // y todos los siguientes en cola. Se reintentará en el próximo ciclo.
          break;
        }
      }
    } finally {
      _uploading = false;
    }
    return sent;
  }

  Future<void> _ensureGalleryCopy({
    required String id,
    required String kind,
    required String mime,
    required File file,
    String? fileName,
  }) async {
    if (kind != 'photo' && kind != 'video') return;
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getStringList(_gallerySavedKey) ?? <String>[];
    if (saved.contains(id)) return;
    await _galleryChannel.invokeMethod<String>('saveMedia', {
      'id': id,
      'path': file.path,
      'mimeType': mime,
      'fileName': fileName,
    });
    saved.add(id);
    await prefs.setStringList(_gallerySavedKey, saved);
  }

  Future<Map<String, dynamic>> _downloadRetryState() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_downloadRetryKey);
    if (raw == null || raw.isEmpty) return <String, dynamic>{};
    try { return Map<String, dynamic>.from(jsonDecode(raw) as Map); }
    catch (_) { return <String, dynamic>{}; }
  }

  Future<bool> _downloadRetryAllowed(String id) async {
    final state = await _downloadRetryState();
    final entry = state[id];
    if (entry is! Map) return true;
    final attempts = (entry['attempts'] as num?)?.toInt() ?? 0;
    final nextAt = (entry['nextAt'] as num?)?.toInt() ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (attempts >= _maxAutomaticDownloadAttempts) {
      // Tras seis fallos, pausar 24 h; después se permite un nuevo ciclo lento.
      if (now < nextAt) return false;
      state[id] = <String, dynamic>{'attempts': 0, 'nextAt': 0};
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_downloadRetryKey, jsonEncode(state));
      return true;
    }
    return now >= nextAt;
  }

  Future<void> _recordDownloadFailure(String id) async {
    final state = await _downloadRetryState();
    final old = state[id] is Map ? Map<String, dynamic>.from(state[id] as Map) : <String, dynamic>{};
    final attempts = ((old['attempts'] as num?)?.toInt() ?? 0) + 1;
    // Reintentos espaciados y limitados: nunca repetir una descarga cada 20 s indefinidamente.
    const delays = <int>[1, 5, 20, 60, 360];
    final delayMinutes = attempts <= delays.length ? delays[attempts - 1] : 24 * 60;
    old['attempts'] = attempts;
    old['nextAt'] = DateTime.now().millisecondsSinceEpoch + delayMinutes * 60 * 1000;
    state[id] = old;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_downloadRetryKey, jsonEncode(state));
  }

  Future<void> _clearDownloadFailure(String id) async {
    final state = await _downloadRetryState();
    if (state.remove(id) == null) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_downloadRetryKey, jsonEncode(state));
  }

  Future<bool> downloadAndAcknowledge({
    required Map<String, dynamic> item,
    required String room,
    required String deviceId,
  }) async {
    final id = item['id'] as String;
    if (!_downloadsInFlight.add(id)) return false;
    try {
      final mime = item['mime_type'] as String;
      final file = await localFile(id, mime);
      final retryAllowed = await _downloadRetryAllowed(id);
    if (await file.exists() && await file.length() > 0) {
      // Si el archivo ya estaba en el almacenamiento privado de Audiochat,
      // también lo publicamos en la galería al actualizar a esta versión.
      try {
        await _ensureGalleryCopy(
          id: id, kind: item['kind'] as String? ?? '',
          mime: mime, file: file, fileName: item['file_name'] as String?,
        );
      } catch (_) {
        // La descarga y el chat siguen funcionando aunque la galería falle.
      }
      if (retryAllowed && !_acknowledged.contains(id)) {
        try {
          await _request(action: 'ack', room: room, deviceId: deviceId, mediaId: id);
          _acknowledged.add(id);
          await _clearDownloadFailure(id);
        } catch (_) {
          await _recordDownloadFailure(id);
          rethrow;
        }
      }
      return false;
    }
    final url = item['signed_url'] as String?;
    if (url == null || url.isEmpty || item['remote_deleted_at'] != null) return false;
    if (!retryAllowed) return false;

    final client = HttpClient();
    final part = File('${file.path}.part');
    try {
      final req = await client.getUrl(Uri.parse(url));
      final response = await req.close().timeout(const Duration(seconds: 60));
      if (response.statusCode != 200) {
        await response.drain();
        throw HttpException('No se pudo descargar el archivo (HTTP ${response.statusCode})');
      }
      await response.pipe(part.openWrite());
      if (await part.length() == 0) throw const HttpException('El archivo descargado está vacío');
      if (await file.exists()) await file.delete();
      await part.rename(file.path);
      // Copia a MediaStore: aparecerá en Galería/Fotos fuera de Audiochat.
      try {
        await _ensureGalleryCopy(
          id: id, kind: item['kind'] as String? ?? '',
          mime: mime, file: file, fileName: item['file_name'] as String?,
        );
      } catch (_) {
        // No perder el mensaje ni impedir el ACK por un fallo del indexado.
      }
      await _request(action: 'ack', room: room, deviceId: deviceId, mediaId: id);
      _acknowledged.add(id);
      await _clearDownloadFailure(id);
      return true;
    } catch (_) {
      await _recordDownloadFailure(id);
      rethrow;
    } finally {
      client.close(force: true);
      if (await part.exists()) {
        try { await part.delete(); } catch (_) {}
      }
    }
    } finally {
      _downloadsInFlight.remove(id);
    }
  }
}
