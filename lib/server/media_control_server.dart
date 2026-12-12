import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../api/media_control_api.dart';
import '../models/media.dart';
import 'home_assistant.dart';
import 'server_settings.dart';
import 'web_ui.dart';

class MediaControlServer {
  static const String homeAssistantEntityId = 'media_player.media_control_hub';

  MediaControlServer({
    required this.api,
    ServerSettings? settings,
    this.sseTickInterval = const Duration(seconds: 1),
    this.sseHeartbeatInterval = const Duration(seconds: 15),
    this.sseResyncInterval = const Duration(seconds: 60),
  }) : _settings = settings ?? const ServerSettings();

  final MediaControlApi api;

  /// How often the server checks for playback changes for SSE
  /// clients. Full clients are pushed every tick (historic
  /// behaviour); lightweight clients only when something changed.
  final Duration sseTickInterval;

  /// Idle lightweight SSE clients get a comment heartbeat this often
  /// so the connection (and any middlebox state) stays alive without
  /// waking the client for a full snapshot.
  final Duration sseHeartbeatInterval;

  /// Lightweight SSE clients get a fresh snapshot at least this
  /// often, bounding clock/position drift from local interpolation.
  final Duration sseResyncInterval;

  HttpServer? _server;
  ServerSettings _settings;
  final Set<_SseClient> _sseClients = <_SseClient>{};
  Timer? _sseTimer;

  bool get isRunning => _server != null;

  int? get port => _server?.port;

  void updateSettings(ServerSettings settings) {
    _settings = settings;
  }

  Future<Uri> start({int port = 8080}) async {
    if (_server != null) {
      return Uri.parse('http://127.0.0.1:${_server!.port}');
    }

    final server = await HttpServer.bind(
      _resolveAddress(_settings.normalizedListenInterface),
      port,
    );
    server.listen(
      _handleRequest,
      onError: (Object error, StackTrace stackTrace) {
        stderr.writeln('MediaControlServer error: $error\n$stackTrace');
      },
    );
    _server = server;
    // Check for playback changes once a second for SSE clients.
    // Control commands also trigger an immediate push via
    // _notifySseClients(force: true).
    _sseTimer?.cancel();
    _sseTimer = Timer.periodic(sseTickInterval, (_) {
      _notifySseClients();
    });
    return Uri.parse('http://127.0.0.1:${server.port}');
  }

  InternetAddress _resolveAddress(String interfaceName) {
    final normalized = interfaceName.trim();
    if (normalized.isEmpty || normalized == '0.0.0.0' || normalized == 'all') {
      return InternetAddress.anyIPv4;
    }
    return InternetAddress(normalized);
  }

  Future<void> stop() async {
    _sseTimer?.cancel();
    _sseTimer = null;
    for (final client in _sseClients.toList()) {
      try {
        await client.response.close();
      } catch (_) {
        // Client already gone; nothing to clean up.
      }
    }
    _sseClients.clear();
    final server = _server;
    _server = null;
    if (server != null) {
      await server.close(force: true);
    }
  }

  /// Pushes the current snapshot to connected SSE clients.
  ///
  /// Full clients (the Web UI, desk console) keep the historic
  /// behaviour: a complete snapshot, artwork included, every tick.
  /// Lightweight clients (`/api/events?artwork=0`, e.g. aiixi-clip)
  /// get a metadata-only snapshot only when something meaningful
  /// changed, the position jumped (seek/stall), a control command
  /// forced a push, or the resync interval elapsed; in between they
  /// receive only a comment heartbeat. That keeps a small display
  /// from waking every second for a snapshot it can interpolate.
  ///
  /// With [only], just that client is served (its initial snapshot);
  /// other clients are not spammed when someone new connects.
  /// Clients that already disconnected are dropped silently.
  Future<void> _notifySseClients({
    bool force = false,
    _SseClient? only,
  }) async {
    final targets = only != null
        ? <_SseClient>[only]
        : _sseClients.toList();
    if (targets.isEmpty) {
      return;
    }
    // Fetch artwork only if someone being served actually wants it,
    // so a lone lightweight client costs no PNG/base64 work at all.
    final needArtwork = targets.any((_SseClient c) => c.includeArtwork);
    MediaSnapshot snapshot;
    try {
      snapshot = await api.getSnapshot(includeArtwork: needArtwork);
    } catch (_) {
      return;
    }
    final now = DateTime.now();
    for (final client in targets) {
      if (!_sseClients.contains(client)) {
        continue;
      }
      try {
        if (client.includeArtwork ||
            force ||
            client.lastPushed == null ||
            _liteSignature(snapshot) != client.lastSignature ||
            _positionJumped(client.lastPushed!, snapshot) ||
            now.difference(client.lastSentAt!) >= sseResyncInterval) {
          final payload =
              'data: ${jsonEncode(snapshot.toJson(includeArtwork: client.includeArtwork))}\n\n';
          client.response.write(payload);
          await client.response.flush();
          client.lastPushed = snapshot;
          client.lastSignature = _liteSignature(snapshot);
          client.lastSentAt = now;
          client.lastHeartbeatAt = now;
        } else if (now.difference(client.lastHeartbeatAt!) >=
            sseHeartbeatInterval) {
          client.response.write(': ping\n\n');
          await client.response.flush();
          client.lastHeartbeatAt = now;
        }
      } catch (_) {
        _sseClients.remove(client);
      }
    }
  }

  /// Change-detection signature for lightweight clients: everything
  /// except the snapshot timestamp and per-session positions, which
  /// advance on their own while playing and are interpolated by the
  /// client from the last pushed snapshot.
  String _liteSignature(MediaSnapshot snapshot) {
    final json = snapshot.toJson(includeArtwork: false);
    json.remove('timestampMs');
    for (final session in json['sessions'] as List<dynamic>) {
      (session as Map<String, dynamic>).remove('positionMs');
    }
    return jsonEncode(json);
  }

  /// True when a playing session's position is far from where local
  /// interpolation from the last pushed snapshot would put it: a
  /// seek, a stall, or the player correcting itself. The client
  /// needs a fresh anchor in all of those cases.
  bool _positionJumped(MediaSnapshot previous, MediaSnapshot current) {
    final elapsedMs = current.timestamp
        .difference(previous.timestamp)
        .inMilliseconds;
    for (final session in current.sessions) {
      if (!session.isPlaying) {
        continue;
      }
      for (final old in previous.sessions) {
        if (old.packageName != session.packageName || !old.isPlaying) {
          continue;
        }
        final predicted = old.positionMs + elapsedMs;
        if ((session.positionMs - predicted).abs() > 2000) {
          return true;
        }
      }
    }
    return false;
  }

  Future<void> _handleRequest(HttpRequest request) async {
    _applyCorsHeaders(request.response);

    if (request.method == 'OPTIONS') {
      request.response.statusCode = HttpStatus.noContent;
      await request.response.close();
      return;
    }

    final normalizedPath = _normalizePath(request.uri.path);
    if (!_settings.isAuthorized(request)) {
      request.response.statusCode = HttpStatus.unauthorized;
      request.response.headers.set(
        HttpHeaders.wwwAuthenticateHeader,
        'Bearer realm="media_control"',
      );
      _writeJson(request.response, <String, dynamic>{
        'error':
            '需要驗證：請在網址使用密碼前綴，或帶 Authorization: Bearer <密碼> / X-Api-Key: <密碼>',
      });
      return;
    }

    try {
      if (normalizedPath == '/' && request.method == 'GET') {
        request.response.headers.contentType = ContentType.html;
        request.response.write(
          buildWebUiHtml(updateMode: _settings.normalizedWebUiUpdateMode),
        );
        await request.response.close();
        return;
      }

      if (normalizedPath == '/api/auth/check' && request.method == 'GET') {
        _writeJson(request.response, <String, dynamic>{
          'authenticated': true,
          'auth_required': _settings.authRequired,
        });
        return;
      }

      if (normalizedPath == '/api/events' && request.method == 'GET') {
        final response = request.response;
        // bufferOutput must be false, otherwise Dart buffers the event
        // body until the response is closed (which never happens for SSE)
        // and no event ever reaches the client, even after flush().
        response.bufferOutput = false;
        response.headers.contentType = ContentType.parse(
          'text/event-stream; charset=utf-8',
        );
        response.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
        response.headers.set('connection', 'keep-alive');
        // ?artwork=0 selects the lightweight stream: no base64 cover
        // art, pushed only on change plus a comment heartbeat. The
        // default stream is unchanged for the Web UI / desk console.
        final sseClient = _SseClient(
          response,
          includeArtwork: _includeArtwork(request),
        );
        _sseClients.add(sseClient);
        // Send this client the current snapshot immediately; the
        // broadcast timer and control commands handle the rest.
        await _notifySseClients(only: sseClient);
        // Keep the connection open until the client disconnects; the
        // response is closed by stop() or by a write failure in
        // _notifySseClients(). Do not close it here.
        return;
      }

      if (normalizedPath == '/api/state' && request.method == 'GET') {
        // Lightweight variant for small displays (e.g. aiixi-clip):
        // ?artwork=0 omits the base64 cover art, which is nearly the
        // whole response. The platform side is told too, so the phone
        // skips the PNG/base64 encoding work, not just the transfer.
        final includeArtwork = _includeArtwork(request);
        final snapshot = await api.getSnapshot(includeArtwork: includeArtwork);
        _writeJson(
          request.response,
          snapshot.toJson(includeArtwork: includeArtwork),
        );
        return;
      }

      if (normalizedPath == '/api/home-assistant/media-player' &&
          request.method == 'GET') {
        final snapshot = await api.getSnapshot();
        _writeJson(
          request.response,
          snapshot.toHomeAssistantMediaPlayerJson(homeAssistantEntityId),
        );
        return;
      }

      if (normalizedPath == '/api/home-assistant/config' &&
          request.method == 'GET') {
        // Config metadata carries no session data; skip artwork work.
        final snapshot = await api.getSnapshot(includeArtwork: false);
        _writeJson(
          request.response,
          snapshot.toHomeAssistantConfigJson(
            homeAssistantEntityId,
            authRequired: _settings.authRequired,
          ),
        );
        return;
      }

      if (normalizedPath == '/api/home-assistant/media-player/command' &&
          request.method == 'POST') {
        final body = await utf8.decoder.bind(request).join();
        final payload = body.isEmpty
            ? <String, dynamic>{}
            : jsonDecode(body) as Map<String, dynamic>;
        final action = extractHomeAssistantAction(payload);
        final packageName = extractStringField(payload, <String>[
          'packageName',
          'package_name',
        ]);
        final positionMs = extractSeekPositionMs(payload);

        await _executeHomeAssistantAction(
          action: action,
          packageName: packageName,
          positionMs: positionMs,
        );

        _writeJson(request.response, <String, dynamic>{'ok': true});
        await _notifySseClients(force: true);
        return;
      }

      if (normalizedPath.startsWith('/api/control/') &&
          request.method == 'POST') {
        final action = normalizedPath.split('/').last;
        final body = await utf8.decoder.bind(request).join();
        final payload = body.isEmpty
            ? <String, dynamic>{}
            : jsonDecode(body) as Map<String, dynamic>;
        final packageName = payload['packageName'] as String?;

        switch (action) {
          case 'play':
            await api.play(packageName: packageName);
            break;
          case 'pause':
            await api.pause(packageName: packageName);
            break;
          case 'next':
            await api.next(packageName: packageName);
            break;
          case 'previous':
            await api.previous(packageName: packageName);
            break;
          case 'seek':
          case 'seekTo':
            final positionMs = extractSeekPositionMs(payload, required: true)!;
            await api.seekTo(
              packageName: packageName,
              position: Duration(milliseconds: positionMs),
            );
            break;
          default:
            request.response.statusCode = HttpStatus.notFound;
            _writeJson(request.response, <String, dynamic>{
              'error': 'Unknown action: $action',
            });
            return;
        }

        _writeJson(request.response, <String, dynamic>{'ok': true});
        await _notifySseClients(force: true);
        return;
      }

      request.response.statusCode = HttpStatus.notFound;
      _writeJson(request.response, <String, dynamic>{'error': '找不到頁面'});
    } on FormatException catch (error) {
      request.response.statusCode = HttpStatus.badRequest;
      _writeJson(request.response, <String, dynamic>{'error': error.message});
    } on ArgumentError catch (error) {
      request.response.statusCode = HttpStatus.badRequest;
      _writeJson(request.response, <String, dynamic>{
        'error': error.message ?? error.toString(),
      });
    } catch (error) {
      request.response.statusCode = HttpStatus.internalServerError;
      _writeJson(request.response, <String, dynamic>{
        'error': error.toString(),
      });
    }
  }

  /// Whether a request wants cover art. Default is yes (the historic
  /// behaviour); `?artwork=0` (or false/no) selects the lightweight
  /// metadata-only response.
  bool _includeArtwork(HttpRequest request) {
    final value = request.uri.queryParameters['artwork']?.toLowerCase();
    return value != '0' && value != 'false' && value != 'no';
  }

  String _normalizePath(String path) {
    if (_settings.normalizedPassword.isEmpty) {
      return path.isEmpty ? '/' : path;
    }

    final prefix = _settings.routePrefix;
    if (path == prefix || path == '$prefix/') {
      return '/';
    }
    if (path.startsWith('$prefix/')) {
      return path.substring(prefix.length);
    }
    return path.isEmpty ? '/' : path;
  }

  void _applyCorsHeaders(HttpResponse response) {
    // No Access-Control-Allow-Origin wildcard: the Web UI is served from
    // this same server, and Home Assistant calls it server-to-server, so
    // cross-origin browser access is not needed. Previously `*` let any
    // website on the LAN call the control API when no password was set.
    response.headers.set(
      HttpHeaders.accessControlAllowHeadersHeader,
      'content-type, authorization, x-api-key',
    );
    response.headers.set(
      HttpHeaders.accessControlAllowMethodsHeader,
      'GET,POST,OPTIONS',
    );
  }

  void _writeJson(HttpResponse response, Map<String, dynamic> data) {
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(data));
    response.close();
  }

  Future<void> _executeHomeAssistantAction({
    required String action,
    required String? packageName,
    required int? positionMs,
  }) async {
    switch (action) {
      case 'media_play':
      case 'play':
        await api.play(packageName: packageName);
        return;
      case 'media_pause':
      case 'pause':
        await api.pause(packageName: packageName);
        return;
      case 'media_play_pause':
      case 'toggle':
        // Only the active session's identity is needed here.
        final snapshot = await api.getSnapshot(includeArtwork: false);
        final activeSession = snapshot.activeSession;
        final targetPackage = packageName ?? activeSession?.packageName;
        if (activeSession?.isPlaying == true) {
          await api.pause(packageName: targetPackage);
        } else {
          await api.play(packageName: targetPackage);
        }
        return;
      case 'media_next_track':
      case 'next':
        await api.next(packageName: packageName);
        return;
      case 'media_previous_track':
      case 'previous':
        await api.previous(packageName: packageName);
        return;
      case 'media_seek':
      case 'seek':
      case 'seekTo':
        if (positionMs == null) {
          throw ArgumentError(
            'Seek action requires positionMs/position/seek_position in payload (root, data, or service_data).',
          );
        }
        await api.seekTo(
          packageName: packageName,
          position: Duration(milliseconds: positionMs),
        );
        return;
      default:
        throw ArgumentError('Unknown Home Assistant action: $action');
    }
  }
}

/// One connected SSE client and what it was last sent, so
/// lightweight clients can be pushed only on change.
class _SseClient {
  _SseClient(this.response, {required this.includeArtwork});

  final HttpResponse response;

  /// False for the lightweight `?artwork=0` stream.
  final bool includeArtwork;

  /// Last snapshot pushed to this client (lightweight clients only
  /// need it for change/position-jump detection).
  MediaSnapshot? lastPushed;
  String? lastSignature;
  DateTime? lastSentAt;
  DateTime? lastHeartbeatAt;
}
