import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:logging/logging.dart';
import 'package:quax/sync/sync_api_router.dart';

/// Heartbeat interval kept safely under Cloudflare Tunnel's 100-second idle disconnect timeout.
const Duration defaultRelayHeartbeatInterval = Duration(seconds: 35);

/// Explicit connect/upgrade timeout so edge outages cannot leave WebSocket.connect hung forever.
const Duration defaultRelayConnectTimeout = Duration(seconds: 15);

/// Maximum silence allowed from the relay before assuming a half-open TCP socket and reconnecting.
const Duration defaultRelayPongTimeout = Duration(seconds: 80);

const Duration defaultRelayReconnectBase = Duration(seconds: 1);
const Duration defaultRelayReconnectMax = Duration(seconds: 30);

enum SyncTunnelState { disconnected, connecting, connected, reconnecting, stopped }

/// Outbound WebSocket reverse-tunnel client bridging a remote HTTPS/WSS relay (e.g. Cloudflare Tunnel)
/// directly to the local [SyncApiRouter].
///
/// Frame protocol:
/// - Incoming request frame: `{"id": "...", "method": "GET", "path": "/v1/sync?since_seq=0", "headers": {...}, "body_b64": ""}`
/// - Outgoing response frame: `{"id": "...", "status": 200, "headers": {...}, "body_b64": "..."}`
/// - Heartbeat frames: `{"type": "ping"}` / `{"type": "pong"}` plus native WS `pingInterval: 35s`.
class SyncRelayTunnelClient {
  static final _log = Logger('SyncRelayTunnelClient');
  static const Duration _closeTimeout = Duration(seconds: 2);

  final Uri relayUri;
  final String? relayToken;
  final SyncApiRouter router;
  final Duration heartbeatInterval;
  final Duration connectTimeout;
  final Duration pongTimeout;
  final Duration reconnectBase;
  final Duration reconnectMax;
  final DateTime Function() _now;
  final Future<WebSocket> Function(String url, {Map<String, dynamic>? headers}) _connect;
  final void Function(SyncTunnelState state, String? error)? onStateChanged;

  SyncTunnelState _state = SyncTunnelState.disconnected;
  DateTime? _lastConnectedAt;
  DateTime? _lastReceivedAt;
  String? _lastError;
  bool _running = false;
  int _attempt = 0;
  int _generation = 0;
  WebSocket? _socket;
  StreamSubscription<dynamic>? _subscription;
  Timer? _heartbeatTimer;
  Timer? _pongTimer;
  Timer? _reconnectTimer;
  final Random _random = Random();

  SyncRelayTunnelClient({
    required this.relayUri,
    this.relayToken,
    required this.router,
    this.heartbeatInterval = defaultRelayHeartbeatInterval,
    this.connectTimeout = defaultRelayConnectTimeout,
    this.pongTimeout = defaultRelayPongTimeout,
    this.reconnectBase = defaultRelayReconnectBase,
    this.reconnectMax = defaultRelayReconnectMax,
    DateTime Function()? now,
    Future<WebSocket> Function(String url, {Map<String, dynamic>? headers})? connect,
    this.onStateChanged,
  }) : _now = now ?? DateTime.now,
       _connect = connect ?? ((url, {headers}) => _defaultConnect(url, headers: headers, timeout: connectTimeout));

  static Future<WebSocket> _defaultConnect(
    String url, {
    Map<String, dynamic>? headers,
    required Duration timeout,
  }) async {
    final httpClient = HttpClient()..connectionTimeout = timeout;
    try {
      final socket = await WebSocket.connect(
        url,
        headers: headers,
        customClient: httpClient,
      ).timeout(timeout);
      // The WebSocket now owns the detached socket; release the keep-alive pool without force-closing it.
      httpClient.close(force: false);
      return socket;
    } catch (_) {
      httpClient.close(force: true);
      rethrow;
    }
  }

  SyncTunnelState get state => _state;

  DateTime? get lastConnectedAt => _lastConnectedAt;

  DateTime? get lastReceivedAt => _lastReceivedAt;

  String? get lastError => _lastError;

  int get reconnectAttempt => _attempt;

  bool get isConnected => _state == SyncTunnelState.connected;

  bool get isRunning => _running;

  Map<String, dynamic> toStatusJson() => {
    'state': _state.name,
    'connected': isConnected,
    'attempt': _attempt,
    'last_connected_at': _lastConnectedAt?.millisecondsSinceEpoch,
    'last_received_at': _lastReceivedAt?.millisecondsSinceEpoch,
    'last_error': _lastError,
  };

  Future<void> start() async {
    if (_running) return;
    _running = true;
    _attempt = 0;
    await _connectOnce();
  }

  Future<void> stop() async {
    _running = false;
    _generation++;
    _attempt = 0;
    _cancelTimers();
    final sub = _subscription;
    _subscription = null;
    final socket = _socket;
    _socket = null;
    _setState(SyncTunnelState.stopped, null);
    if (sub != null) {
      unawaited(sub.cancel().catchError((_) {}));
    }
    if (socket != null) {
      await _closeQuietly(socket, WebSocketStatus.normalClosure, 'stopped');
    }
  }

  /// Immediately wakes a reconnecting/disconnected tunnel (resetting backoff by default),
  /// or probes an idle connected socket.
  ///
  /// When [force] is true, any existing socket is torn down and replaced immediately.
  void triggerReconnectNow({bool resetBackoff = true, bool force = false}) {
    if (!_running) return;
    final socket = _socket;
    if (socket != null && _state == SyncTunnelState.connected && !force) {
      if (socket.readyState == WebSocket.open) {
        final lastRx = _lastReceivedAt ?? _lastConnectedAt;
        final silence = lastRx == null ? Duration.zero : _now().difference(lastRx);
        if (silence < pongTimeout) {
          if (silence >= heartbeatInterval) {
            _sendFrame(socket, {'type': 'ping', 'ts': _now().millisecondsSinceEpoch});
          }
          return;
        }
        _log.warning('Tunnel silent for ${silence.inSeconds}s on reconnect trigger; forcing reconnect');
      }
    }

    _cancelTimers();
    final oldSub = _subscription;
    _subscription = null;
    _socket = null;
    if (oldSub != null) {
      unawaited(oldSub.cancel().catchError((_) {}));
    }
    if (socket != null) {
      unawaited(_closeQuietly(socket, WebSocketStatus.goingAway, 'manual_reconnect'));
    }
    if (resetBackoff) {
      _attempt = 0;
    }
    unawaited(_connectOnce());
  }

  Future<void> _connectOnce() async {
    if (!_running) return;
    final gen = ++_generation;
    _setState(_attempt == 0 ? SyncTunnelState.connecting : SyncTunnelState.reconnecting, _lastError);
    try {
      final headers = <String, dynamic>{
        if (relayToken != null && relayToken!.isNotEmpty) 'Authorization': 'Bearer $relayToken',
      };
      final socket = await _connect(relayUri.toString(), headers: headers).timeout(connectTimeout);
      if (!_running || gen != _generation) {
        unawaited(_closeQuietly(socket, WebSocketStatus.normalClosure, 'superseded'));
        return;
      }
      socket.pingInterval = heartbeatInterval;
      _socket = socket;
      _attempt = 0;
      final connectedAt = _now();
      _lastConnectedAt = connectedAt;
      _lastReceivedAt = connectedAt;
      _setState(SyncTunnelState.connected, null);
      _startHeartbeat(socket);
      _resetPongTimer(socket);

      _subscription = socket.listen(
        (data) => unawaited(_handleMessage(socket, data)),
        onError: (Object error) => _onDisconnected(socket, error.toString()),
        onDone: () => _onDisconnected(socket, _describeClose(socket)),
        cancelOnError: true,
      );
    } catch (error) {
      if (!_running || gen != _generation) return;
      _log.warning('SyncRelayTunnelClient connect failed', error);
      _scheduleReconnect(error is TimeoutException ? 'connect_timeout' : error.toString());
    }
  }

  void _startHeartbeat(WebSocket socket) {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(heartbeatInterval, (timer) {
      if (!identical(_socket, socket)) {
        timer.cancel();
        return;
      }
      if (socket.readyState != WebSocket.open) {
        _onDisconnected(socket, 'socket_not_open');
        return;
      }
      final lastRx = _lastReceivedAt;
      if (lastRx != null && _now().difference(lastRx) >= pongTimeout) {
        _log.warning('Tunnel heartbeat timed out after ${_now().difference(lastRx).inSeconds}s');
        _onDisconnected(socket, 'heartbeat_timeout');
        return;
      }
      try {
        socket.add(jsonEncode({'type': 'ping', 'ts': _now().millisecondsSinceEpoch}));
      } catch (error) {
        _onDisconnected(socket, error.toString());
      }
    });
  }

  void _resetPongTimer(WebSocket socket) {
    _pongTimer?.cancel();
    _pongTimer = Timer(pongTimeout, () {
      if (!identical(_socket, socket)) return;
      _log.warning('No relay frame received for ${pongTimeout.inMilliseconds}ms; forcing reconnect');
      _onDisconnected(socket, 'heartbeat_timeout');
    });
  }

  Future<void> _handleMessage(WebSocket socket, dynamic raw) async {
    if (!identical(_socket, socket)) return;
    _lastReceivedAt = _now();
    _resetPongTimer(socket);

    if (raw is! String) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;
      final frame = decoded;

      final type = frame['type'];
      if (type == 'ping') {
        _sendFrame(socket, {'type': 'pong', 'ts': frame['ts'] ?? _now().millisecondsSinceEpoch});
        return;
      }
      if (type == 'pong') {
        return;
      }

      final id = frame['id'] as String?;
      final method = frame['method'] as String?;
      final rawPath = frame['path'] as String?;
      if (id == null || method == null || rawPath == null) return;

      final rawHeaders = frame['headers'];
      final headers = <String, String>{
        if (rawHeaders is Map)
          for (final entry in rawHeaders.entries) entry.key.toString().toLowerCase(): entry.value.toString(),
      };
      final bodyB64 = frame['body_b64'] as String? ?? '';
      List<int> bodyBytes;
      try {
        bodyBytes = bodyB64.isEmpty ? const [] : base64Decode(bodyB64);
      } catch (_) {
        _sendFrame(socket, {
          'id': id,
          'status': HttpStatus.badRequest,
          'headers': {'content-type': 'application/json; charset=utf-8'},
          'body_b64': base64Encode(utf8.encode('{"error":"invalid_body_b64"}')),
        });
        return;
      }

      final uri = Uri.parse(rawPath.startsWith('/') ? rawPath : '/$rawPath');
      final response = await router.handle(
        SyncHttpRequest(
          method: method,
          path: uri.path,
          queryParameters: uri.queryParameters,
          headers: headers,
          bodyBytes: bodyBytes,
        ),
      );

      _sendFrame(socket, {
        'id': id,
        'status': response.statusCode,
        'headers': response.headers,
        'body_b64': base64Encode(response.bodyBytes),
      });
    } catch (error, stackTrace) {
      _log.warning('Failed to handle relay frame', error, stackTrace);
    }
  }

  void _sendFrame(WebSocket socket, Map<String, dynamic> frame) {
    if (!identical(_socket, socket)) return;
    if (socket.readyState != WebSocket.open) {
      _onDisconnected(socket, 'socket_not_open');
      return;
    }
    try {
      socket.add(jsonEncode(frame));
    } catch (error) {
      _onDisconnected(socket, error.toString());
    }
  }

  void _onDisconnected(WebSocket socket, String reason) {
    if (!identical(_socket, socket)) return;
    _socket = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _pongTimer?.cancel();
    _pongTimer = null;
    final sub = _subscription;
    _subscription = null;
    if (sub != null) {
      unawaited(sub.cancel().catchError((_) {}));
    }
    unawaited(_closeQuietly(socket, WebSocketStatus.goingAway, reason));
    if (!_running) return;
    _scheduleReconnect(reason);
  }

  void _scheduleReconnect(String error) {
    if (!_running) return;
    _attempt++;
    final expMs = reconnectBase.inMilliseconds * (1 << min(_attempt - 1, 6));
    final cappedMs = min(expMs, reconnectMax.inMilliseconds);
    final jitterMs = _random.nextInt(max(1, cappedMs ~/ 5));
    final delay = Duration(milliseconds: min(cappedMs + jitterMs, reconnectMax.inMilliseconds));
    _setState(SyncTunnelState.reconnecting, error);
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(delay, () => unawaited(_connectOnce()));
  }

  void _cancelTimers() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _pongTimer?.cancel();
    _pongTimer = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
  }

  Future<void> _closeQuietly(WebSocket socket, int code, String reason) async {
    try {
      await socket.close(code, reason).timeout(_closeTimeout);
    } catch (_) {
      // Ignore errors or timeouts while tearing down an already dropped/half-open socket.
    }
  }

  String _describeClose(WebSocket socket) {
    final code = socket.closeCode;
    final reason = socket.closeReason;
    if (code == null && (reason == null || reason.isEmpty)) return 'closed';
    if (reason == null || reason.isEmpty) return 'closed ($code)';
    return 'closed ($code: $reason)';
  }

  void _setState(SyncTunnelState next, String? error) {
    _state = next;
    _lastError = error;
    onStateChanged?.call(next, error);
  }
}
