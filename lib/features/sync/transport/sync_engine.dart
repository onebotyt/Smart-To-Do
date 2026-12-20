import 'dart:async';
import 'dart:math';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;
import 'package:synctask/core/logger/app_logger.dart';
import 'package:synctask/features/media_transfer/media_storage_helper.dart';
import 'package:synctask/data/models/device.dart';
import 'package:synctask/data/models/task.dart';
import 'package:synctask/data/repositories/device_repository.dart';
import 'package:synctask/data/repositories/task_repository.dart';
import 'package:synctask/features/sync/models/sync_message.dart';
import 'package:synctask/features/sync/security/tls_identity.dart';

class SyncResult {
  final bool success;
  final int changesSent;
  final int changesReceived;
  final String? error;

  const SyncResult({
    required this.success,
    this.changesSent = 0,
    this.changesReceived = 0,
    this.error,
  });
}

class PairResult {
  final bool success;
  final Device? device;
  final String? error;

  const PairResult({
    required this.success,
    this.device,
    this.error,
  });
}

/// Core peer-to-peer TCP synchronization engine.
class SyncEngine {
  final TaskRepository _taskRepo;
  final DeviceRepository _deviceRepo;
  final int listenPort;

  static const int maxTransferFileBytes = 500 * 1024 * 1024;
  static const int maxTransferChunks = 10000;
  static const int maxPairingAttempts = 5;
  static final RegExp _safeTransferId = RegExp(r'^[a-zA-Z0-9_-]{1,80}$');

  SecureServerSocket? _serverSocket;
  TlsIdentity? _tlsIdentity;
  bool _isListening = false;

  // Active pairing PIN, expiry, and brute-force counter
  String? _activePairingPin;
  DateTime? _pairingPinExpiry;
  int _failedPairingAttempts = 0;

  // Replay protection: processed message IDs
  final Set<String> _processedMessageIds = {};

  // Status callbacks
  final StreamController<String> _statusController =
      StreamController<String>.broadcast();
  Stream<String> get statusStream => _statusController.stream;

  /// Max raw bytes allowed for direct clipboard image sync (10 MB).
  static const int maxClipboardImageBytes = 10 * 1024 * 1024;

  /// Predicate checked before accepting inbound clipboard items.
  /// If null, clipboard items are accepted whenever the corresponding callback is set.
  bool Function()? canAcceptClipboard;
  bool Function()? canAcceptClipboardImages;

  /// Callback when verified clipboard text is received from a trusted peer.
  /// Return true if accepted and applied, false if disabled/paused.
  bool Function(String text, String senderId)? onClipboardReceived;

  /// Callback when verified clipboard image bytes are received from a trusted peer.
  /// Return true if accepted and applied, false if disabled/paused.
  bool Function(Uint8List bytes, String mimeType, String hash, String senderId)?
      onClipboardImageReceived;

  /// Last error code encountered during a clipboard broadcast (never contains content).
  String? lastClipboardErrorCode;

  /// Callback when tasks are received and applied from a peer.
  void Function()? onTasksReceived;
  void Function(List<Task> tasks)? onRemoteTasksApplied;

  /// Callback when a new device is paired and trusted (incoming or outgoing).
  void Function(Device device)? onDevicePaired;

  /// Callbacks for direct peer-to-peer media and file transfers.
  void Function(String transferId, String fileName, int fileSize, String senderId, String senderName)?
      onFileTransferStarted;
  void Function(String transferId, int bytesReceived, int totalBytes)?
      onFileTransferProgress;
  void Function(String transferId, File file, String senderId, String senderName)?
      onFileTransferCompleted;
  void Function(String transferId, String error)?
      onFileTransferFailed;

  final Map<String, _InboundFileState> _inboundTransfers = {};

  SyncEngine({
    required TaskRepository taskRepo,
    required DeviceRepository deviceRepo,
    this.listenPort = 43884,
    TlsIdentity? tlsIdentity,
  })  : _taskRepo = taskRepo,
        _deviceRepo = deviceRepo,
        _tlsIdentity = tlsIdentity;

  bool get isListening => _isListening;
  int? get actualPort => _serverSocket?.port;
  int get port => actualPort ?? listenPort;
  String? get tlsFingerprint => _tlsIdentity?.fingerprint;

  final Map<String, DateTime> _activeQuickShareTokens = {};

  static bool _constantTimeEquals(String a, String b) {
    final ab = utf8.encode(a);
    final bb = utf8.encode(b);
    if (ab.length != bb.length) return false;
    var diff = 0;
    for (var i = 0; i < ab.length; i++) {
      diff |= ab[i] ^ bb[i];
    }
    return diff == 0;
  }

  Future<TlsIdentity> _ensureTlsIdentity() async {
    if (_tlsIdentity != null) return _tlsIdentity!;
    final localDeviceId = await _deviceRepo.getLocalDeviceId();
    _tlsIdentity = await TlsIdentity.loadOrCreate(deviceId: localDeviceId);
    return _tlsIdentity!;
  }

  static const int maxAuthClockSkewMs = 120000; // 2 minutes

  static Map<String, dynamic> _canonicalAuthPayload(Map<String, dynamic> payload) {
    final copy = Map<String, dynamic>.from(payload);
    copy.remove('_auth_ts');
    copy.remove('_auth_sig');
    return copy;
  }

  static String _buildCanonicalAuthString({
    required String serverFingerprint,
    required SyncMessage msg,
    required int authTs,
  }) {
    final payloadDigest = sha256
        .convert(utf8.encode(jsonEncode(_canonicalAuthPayload(msg.payload))))
        .toString();
    return 'synctask-v1|$serverFingerprint|${msg.id}|${msg.type}|${msg.senderId}|$authTs|$payloadDigest';
  }

  SyncMessage _signMessage(
    SyncMessage msg, {
    required String serverFingerprint,
    required TlsIdentity identity,
  }) {
    final authTs = DateTime.now().toUtc().millisecondsSinceEpoch;
    final canonical = _buildCanonicalAuthString(
      serverFingerprint: serverFingerprint,
      msg: msg,
      authTs: authTs,
    );
    final sig = identity.sign(canonical);
    final signedPayload = Map<String, dynamic>.from(msg.payload)
      ..['_auth_ts'] = authTs
      ..['_auth_sig'] = sig;
    return SyncMessage(
      id: msg.id,
      protocolVersion: msg.protocolVersion,
      type: msg.type,
      counter: msg.counter,
      senderId: msg.senderId,
      payload: signedPayload,
    );
  }

  bool _verifySignedMessage({
    required SyncMessage msg,
    required String peerCertPem,
    required String expectedPeerFingerprint,
    required TlsIdentity serverIdentity,
    String? peerIdForCache,
  }) {
    try {
      final certDer = TlsIdentity.pemToDer(peerCertPem);
      final actualFp = TlsIdentity.fingerprintOfDer(certDer);
      if (!_constantTimeEquals(actualFp, expectedPeerFingerprint)) {
        return false;
      }
      final authTs = msg.payload['_auth_ts'];
      final authSig = msg.payload['_auth_sig'];
      if (authTs is! int || authSig is! String || authSig.isEmpty) {
        return false;
      }
      final nowMs = DateTime.now().toUtc().millisecondsSinceEpoch;
      if ((nowMs - authTs).abs() > maxAuthClockSkewMs) {
        return false;
      }
      final canonical = _buildCanonicalAuthString(
        serverFingerprint: serverIdentity.fingerprint,
        msg: msg,
        authTs: authTs,
      );
      if (peerIdForCache != null) {
        return serverIdentity.verifyPeerSignature(
          peerId: peerIdForCache,
          certPem: peerCertPem,
          canonicalData: canonical,
          signatureBase64: authSig,
        );
      }
      return TlsIdentity.verifyWithCertPem(peerCertPem, canonical, authSig);
    } catch (_) {
      return false;
    }
  }

  Future<({SecureSocket socket, String? peerFingerprint})> _connectSecure({
    required String host,
    required int port,
    String? pinnedFingerprint,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final identity = await _ensureTlsIdentity();
    final ctx = identity.createSecurityContext();
    String? observedFingerprint;
    final socket = await SecureSocket.connect(
      host,
      port,
      context: ctx,
      timeout: timeout,
      onBadCertificate: (X509Certificate cert) {
        final fp = TlsIdentity.fingerprintOfDer(cert.der);
        observedFingerprint = fp;
        if (pinnedFingerprint != null && pinnedFingerprint.isNotEmpty) {
          return _constantTimeEquals(fp, pinnedFingerprint);
        }
        // Unpinned only during initial PIN pairing or Quick Share token auth
        return true;
      },
    );
    if (observedFingerprint == null && socket.peerCertificate != null) {
      observedFingerprint =
          TlsIdentity.fingerprintOfDer(socket.peerCertificate!.der);
    }
    if (pinnedFingerprint != null &&
        pinnedFingerprint.isNotEmpty &&
        (observedFingerprint == null ||
            !_constantTimeEquals(observedFingerprint!, pinnedFingerprint))) {
      await socket.close();
      throw const HandshakeException('Peer TLS certificate fingerprint mismatch');
    }
    return (socket: socket, peerFingerprint: observedFingerprint);
  }

  String generateQuickShareToken() {
    final rng = Random.secure();
    final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final token = 'qs_$hex';
    _activeQuickShareTokens[token] =
        DateTime.now().add(const Duration(minutes: 10));
    return token;
  }

  void revokeQuickShareToken(String token) {
    _activeQuickShareTokens.remove(token);
  }

  bool validateQuickShareToken(String? token) {
    if (token == null || token.isEmpty) return false;
    final expiry = _activeQuickShareTokens[token];
    if (expiry == null) return false;
    if (DateTime.now().isAfter(expiry)) {
      _activeQuickShareTokens.remove(token);
      return false;
    }
    return true;
  }

  /// Start the mutual-TLS TCP sync server listener.
  Future<void> start() async {
    if (_isListening) return;

    try {
      final identity = await _ensureTlsIdentity();
      final ctx = identity.createSecurityContext();
      // Do NOT pass requestClientCertificate: true because Dart's
      // SecureServerSocket lacks onBadCertificate and BoringSSL rejects
      // self-signed client certs before app code runs (Dart SDK #52609).
      // Instead, server identity is pinned via TLS cert SHA-256 and client
      // identity is cryptographically verified per-message via channel-bound
      // RSA-SHA256 signatures tied to this server's TLS certificate fingerprint.
      _serverSocket = await SecureServerSocket.bind(
        InternetAddress.anyIPv4,
        listenPort,
        ctx,
        shared: true,
      );
      _isListening = true;
      _serverSocket!.listen(_handleIncomingClient, onError: (e) {
        _statusController.add('Server socket error: $e');
      });
      _statusController.add('Listening (TLS) on port ${_serverSocket!.port}');
    } catch (e) {
      AppLogger.error('security', 'Failed to bind TLS server socket', e);
      _statusController.add('Failed to bind TLS server socket: $e');
    }
  }

  /// Stop the TCP sync server listener.
  Future<void> stop() async {
    _isListening = false;
    await _serverSocket?.close();
    _serverSocket = null;
  }

  /// Generate a temporary CSPRNG 6-digit confirmation PIN for pairing.
  String generatePairingPin({Duration validity = const Duration(minutes: 5)}) {
    final rng = Random.secure();
    final pin = (100000 + rng.nextInt(900000)).toString();
    _activePairingPin = pin;
    _pairingPinExpiry = DateTime.now().add(validity);
    _failedPairingAttempts = 0;
    return pin;
  }

  /// Cancel any active pairing PIN.
  void cancelPairingPin() {
    _activePairingPin = null;
    _pairingPinExpiry = null;
    _failedPairingAttempts = 0;
  }

  /// Connect to a remote peer over TLS to initiate pairing with a 6-digit PIN code.
  Future<PairResult> pairWithPeer({
    required String host,
    required int port,
    required String pin,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    Socket? socket;
    try {
      final identity = await _ensureTlsIdentity();
      final localDeviceId = await _deviceRepo.getLocalDeviceId();
      final localDeviceName = await _deviceRepo.getLocalDeviceName();

      AppLogger.info('pairing', 'Initiating TLS pairing to $host:$port');
      final conn = await _connectSecure(
        host: host,
        port: port,
        timeout: timeout,
      );
      socket = conn.socket;
      final serverCertFingerprint = conn.peerFingerprint;
      if (serverCertFingerprint == null || serverCertFingerprint.isEmpty) {
        return const PairResult(
          success: false,
          error: 'Peer did not present a valid TLS certificate',
        );
      }

      final requestMsg = SyncMessage.pairRequest(
        senderId: localDeviceId,
        deviceName: localDeviceName,
        pairingCode: pin,
        fingerprint: identity.fingerprint,
        port: actualPort ?? 43884,
      );
      requestMsg.payload['cert_pem'] = identity.certPem;

      _sendMsg(
        socket,
        _signMessage(
          requestMsg,
          serverFingerprint: serverCertFingerprint,
          identity: identity,
        ),
      );

      final lineStream = utf8.decoder.bind(socket).transform(const LineSplitter());
      await for (final line in lineStream.timeout(timeout)) {
        if (line.trim().isEmpty) continue;
        final response = SyncMessage.fromJson(line);

        if (response.type == SyncMessageType.pairAccept) {
          final peerName = response.payload['name'] as String? ?? 'SyncTask Peer';
          final peerPort = response.payload['port'] as int? ?? port;
          final serverCertPem = response.payload['cert_pem'] as String?;
          if (serverCertPem == null || serverCertPem.isEmpty) {
            return const PairResult(
              success: false,
              error: 'Peer did not provide its X.509 certificate for mutual auth',
            );
          }
          final certFp = TlsIdentity.fingerprintOfDer(
            TlsIdentity.pemToDer(serverCertPem),
          );
          if (!_constantTimeEquals(certFp, serverCertFingerprint)) {
            return const PairResult(
              success: false,
              error: 'Peer certificate mismatch during pairing',
            );
          }

          await identity.savePeerCert(response.senderId, serverCertPem);
          final pairedDevice = Device(
            id: response.senderId,
            name: peerName,
            // Pin the REAL TLS certificate DER fingerprint observed in the handshake
            fingerprint: serverCertFingerprint,
            ipAddress: host,
            port: peerPort,
            pairedAt: DateTime.now(),
            lastSeen: DateTime.now(),
            trusted: true,
          );

          await _deviceRepo.save(pairedDevice);
          AppLogger.info('pairing', 'TLS pairing accepted by $peerName ($host:$peerPort)');
          onDevicePaired?.call(pairedDevice);
          return PairResult(success: true, device: pairedDevice);
        } else if (response.type == SyncMessageType.pairReject) {
          final reason = response.payload['reason'] as String? ?? 'Pairing rejected';
          AppLogger.warning('pairing', 'Pairing rejected by peer: $reason');
          return PairResult(success: false, error: reason);
        } else {
          return PairResult(
            success: false,
            error: 'Unexpected response during pairing: ${response.type}',
          );
        }
      }

      return const PairResult(success: false, error: 'Connection closed without response');
    } on SocketException catch (e) {
      AppLogger.error('pairing', 'SocketException connecting to $host:$port: ${e.message}');
      return PairResult(
        success: false,
        error: 'Cannot connect to $host:$port (${e.message}). Make sure both devices are on the same Wi-Fi and firewall allows port 43884.',
      );
    } on TimeoutException {
      AppLogger.error('pairing', 'Connection to $host:$port timed out');
      return PairResult(
        success: false,
        error: 'Connection to $host:$port timed out. Check your Wi-Fi or firewall settings.',
      );
    } catch (e) {
      AppLogger.error('pairing', 'Error pairing with $host:$port', e);
      return PairResult(success: false, error: e.toString());
    } finally {
      try {
        await socket?.close();
      } catch (_) {}
    }
  }

  /// Remove a revoked/deleted peer's cached X.509 certificate PEM.
  Future<void> removePeerCert(String peerId) async {
    try {
      final identity = await _ensureTlsIdentity();
      await identity.removePeerCert(peerId);
    } catch (_) {}
  }

  /// Perform bidirectional sync with a paired trusted device.
  /// When [updateAddressOnSuccess] is true, the device's stored IP/port are
  /// updated ONLY after pinned TLS + RSA-SHA256 verification succeeds.
  Future<SyncResult> syncWithDevice(
    Device device, {
    bool updateAddressOnSuccess = false,
  }) async {
    if (!device.trusted) {
      return const SyncResult(
        success: false,
        error: 'Device is untrusted or revoked',
      );
    }

    final host = device.ipAddress;
    if (host == null || host.isEmpty) {
      return const SyncResult(
        success: false,
        error: 'Device IP address is unknown',
      );
    }

    Socket? socket;
    try {
      final identity = await _ensureTlsIdentity();
      final localDeviceId = await _deviceRepo.getLocalDeviceId();
      final localDeviceName = await _deviceRepo.getLocalDeviceName();

      final conn = await _connectSecure(
        host: host,
        port: device.port,
        pinnedFingerprint: device.fingerprint,
        timeout: const Duration(seconds: 6),
      );
      socket = conn.socket;

      // 1. Send Hello (signed & bound to server's pinned TLS cert fingerprint)
      _sendMsg(
        socket,
        _signMessage(
          SyncMessage.hello(
            senderId: localDeviceId,
            deviceName: localDeviceName,
          ),
          serverFingerprint: device.fingerprint,
          identity: identity,
        ),
      );

      // Build local version vector
      final localTasks = await _taskRepo.getAll(includeDeleted: true);
      final localVector = <String, String>{};
      for (final t in localTasks) {
        localVector[t.id] = '${t.revision}:${t.deviceId}';
      }

      int changesSentCount = 0;
      int changesReceivedCount = 0;

      final lines = utf8.decoder.bind(socket).transform(const LineSplitter());

      await for (final line in lines.timeout(const Duration(seconds: 10))) {
        if (line.trim().isEmpty) continue;
        final msg = SyncMessage.fromJson(line);

        if (msg.type == SyncMessageType.error) {
          final errCode = msg.payload['code'] as String? ?? 'ERROR';
          final errMsg = msg.payload['message'] as String? ?? '';
          return SyncResult(success: false, error: '$errCode: $errMsg');
        }

        if (msg.type == SyncMessageType.hello) {
          // 2. Peer replied hello; send our signed version vector
          _sendMsg(
            socket,
            _signMessage(
              SyncMessage.versionVector(
                senderId: localDeviceId,
                vector: localVector.map((k, v) => MapEntry(k, 0)), // legacy fallback
              )..payload['vvector'] = localVector,
              serverFingerprint: device.fingerprint,
              identity: identity,
            ),
          );
        } else if (msg.type == SyncMessageType.changes) {
          // 3. Inbound delta from server
          final tasksRaw = msg.payload['tasks'] as List<dynamic>? ?? [];
          final appliedTasks = <Task>[];
          for (final raw in tasksRaw) {
            if (raw is Map<String, dynamic>) {
              final remoteTask = Task.fromMap(raw);
              final applied = await _taskRepo.applyRemoteTask(remoteTask);
              appliedTasks.add(applied);
              changesReceivedCount++;
            }
          }
          if (changesReceivedCount > 0) {
            onTasksReceived?.call();
            onRemoteTasksApplied?.call(appliedTasks);
          }
        } else if (msg.type == SyncMessageType.versionVector) {
          // 4. Server sent its version vector; compute client delta for server
          final remoteVector = _parseVector(msg.payload);

          final currentTasks = await _taskRepo.getAll(includeDeleted: true);
          final clientDelta = <Map<String, dynamic>>[];
          for (final t in currentTasks) {
            if (_shouldSendTask(t, remoteVector)) {
              clientDelta.add(t.toMap());
            }
          }

          changesSentCount = clientDelta.length;
          _sendMsg(
            socket,
            _signMessage(
              SyncMessage.changes(
                senderId: localDeviceId,
                tasks: clientDelta,
              ),
              serverFingerprint: device.fingerprint,
              identity: identity,
            ),
          );
        } else if (msg.type == SyncMessageType.ack) {
          // 5. Server acknowledged our changes; sync complete!
          break;
        }
      }

      // Mark local change log entries as synced
      await _taskRepo.markChangesSynced();
      await _deviceRepo.updateLastSeen(
        device.id,
        ipAddress: updateAddressOnSuccess ? host : null,
        port: updateAddressOnSuccess ? device.port : null,
      );

      return SyncResult(
        success: true,
        changesSent: changesSentCount,
        changesReceived: changesReceivedCount,
      );
    } catch (e) {
      return SyncResult(success: false, error: e.toString());
    } finally {
      try {
        await socket?.close();
      } catch (_) {}
    }
  }

  /// Broadcast copied text to all trusted paired devices over local network.
  /// Flushes the socket and waits briefly for peer ACK so payloads are not truncated on close.
  Future<int> broadcastClipboardText(String text, String hash) async {
    lastClipboardErrorCode = null;
    final trusted = await _deviceRepo.getTrustedDevices();
    final localDeviceId = await _deviceRepo.getLocalDeviceId();
    final targets = trusted
        .where((d) => d.ipAddress != null && d.ipAddress!.isNotEmpty)
        .toList();
    if (targets.isEmpty) {
      lastClipboardErrorCode = 'NO_PEERS';
      return 0;
    }

    final msg = SyncMessage.clipboardText(
      senderId: localDeviceId,
      text: text,
      hash: hash,
    );
    final results = await Future.wait(
      targets.map((device) => _sendClipboardMessageWithAck(device, msg)),
    );
    final deliveredCount = results.where((r) => r.ok).length;
    if (deliveredCount == 0) {
      lastClipboardErrorCode =
          results.map((r) => r.errorCode).firstWhere((c) => c != null, orElse: () => 'UNREACHABLE');
    }
    AppLogger.info(
      'clipboard',
      'Broadcast text (${text.length} chars) to $deliveredCount/${targets.length} trusted peer(s)'
      '${deliveredCount == 0 && lastClipboardErrorCode != null ? " [$lastClipboardErrorCode]" : ""}',
    );
    return deliveredCount;
  }

  /// Broadcast copied image bytes to all trusted paired devices over local network.
  Future<int> broadcastClipboardImage(
    Uint8List bytes,
    String mimeType,
    String hash,
  ) async {
    lastClipboardErrorCode = null;
    if (bytes.isEmpty || bytes.length > maxClipboardImageBytes) {
      lastClipboardErrorCode = 'INVALID_IMAGE';
      AppLogger.warning(
        'clipboard',
        'Skipped clipboard image broadcast: invalid size (${bytes.length} bytes)',
      );
      return 0;
    }

    final trusted = await _deviceRepo.getTrustedDevices();
    final localDeviceId = await _deviceRepo.getLocalDeviceId();
    final targets = trusted
        .where((d) => d.ipAddress != null && d.ipAddress!.isNotEmpty)
        .toList();
    if (targets.isEmpty) {
      lastClipboardErrorCode = 'NO_PEERS';
      return 0;
    }

    final msg = SyncMessage.clipboardImage(
      senderId: localDeviceId,
      dataBase64: base64Encode(bytes),
      mimeType: mimeType,
      hash: hash,
      byteSize: bytes.length,
    );
    final results = await Future.wait(
      targets.map(
        (device) => _sendClipboardMessageWithAck(
          device,
          msg,
          ackTimeout: const Duration(seconds: 25),
        ),
      ),
    );
    final deliveredCount = results.where((r) => r.ok).length;
    if (deliveredCount == 0) {
      lastClipboardErrorCode =
          results.map((r) => r.errorCode).firstWhere((c) => c != null, orElse: () => 'UNREACHABLE');
    }
    AppLogger.info(
      'clipboard',
      'Broadcast image ($mimeType, ${bytes.length} bytes) to $deliveredCount/${targets.length} trusted peer(s)'
      '${deliveredCount == 0 && lastClipboardErrorCode != null ? " [$lastClipboardErrorCode]" : ""}',
    );
    return deliveredCount;
  }

  Future<({bool ok, String? errorCode})> _sendClipboardMessageWithAck(
    Device device,
    SyncMessage msg, {
    Duration ackTimeout = const Duration(seconds: 10),
  }) async {
    Socket? socket;
    StreamSubscription<String>? sub;
    try {
      final identity = await _ensureTlsIdentity();
      final conn = await _connectSecure(
        host: device.ipAddress!,
        port: device.port,
        pinnedFingerprint: device.fingerprint,
        timeout: const Duration(seconds: 6),
      );
      socket = conn.socket;
      final ackCompleter = Completer<({bool ok, String? errorCode})>();
      final lines = utf8.decoder.bind(socket).transform(const LineSplitter());
      sub = lines.listen(
        (line) {
          if (line.trim().isEmpty || ackCompleter.isCompleted) return;
          try {
            final reply = SyncMessage.fromJson(line);
            if (reply.type == SyncMessageType.ack) {
              final count = reply.payload['count'] as int? ?? 1;
              if (count > 0) {
                ackCompleter.complete((ok: true, errorCode: null));
              } else {
                ackCompleter.complete((ok: false, errorCode: 'REJECTED'));
              }
            } else if (reply.type == SyncMessageType.error) {
              final code = reply.payload['code'] as String? ?? 'PEER_ERROR';
              AppLogger.warning(
                'clipboard',
                'Peer ${device.name} rejected clipboard (${msg.type}): $code',
              );
              ackCompleter.complete((ok: false, errorCode: code));
            }
          } catch (e) {
            if (!ackCompleter.isCompleted) {
              ackCompleter.complete((ok: false, errorCode: 'MALFORMED_REPLY'));
            }
          }
        },
        onError: (Object e) {
          if (!ackCompleter.isCompleted) {
            AppLogger.warning(
              'clipboard',
              'Socket error sending ${msg.type} to ${device.name} (${e.runtimeType})',
            );
            ackCompleter.complete((ok: false, errorCode: 'SOCKET_ERROR'));
          }
        },
        onDone: () {
          if (!ackCompleter.isCompleted) {
            ackCompleter.complete((ok: false, errorCode: 'CONNECTION_CLOSED'));
          }
        },
      );

      final signedMsg = _signMessage(
        msg,
        serverFingerprint: device.fingerprint,
        identity: identity,
      );
      socket.write('${signedMsg.toJson()}\n');
      await socket.flush();

      return await ackCompleter.future.timeout(
        ackTimeout,
        onTimeout: () {
          AppLogger.warning(
            'clipboard',
            'Timed out waiting for clipboard ACK from ${device.name}',
          );
          return (ok: false, errorCode: 'TIMEOUT');
        },
      );
    } on HandshakeException catch (e) {
      AppLogger.warning(
        'clipboard',
        'TLS handshake failed sending clipboard to ${device.name}: ${e.message}',
      );
      return (ok: false, errorCode: 'TLS_MISMATCH');
    } on SocketException catch (e) {
      AppLogger.warning(
        'clipboard',
        'Cannot reach ${device.name} (${device.ipAddress}:${device.port}) for clipboard: ${e.message}',
      );
      return (ok: false, errorCode: 'UNREACHABLE');
    } on TimeoutException {
      AppLogger.warning(
        'clipboard',
        'Connection timed out sending clipboard to ${device.name}',
      );
      return (ok: false, errorCode: 'TIMEOUT');
    } catch (e) {
      AppLogger.warning(
        'clipboard',
        'Failed to send clipboard to ${device.name} (${e.runtimeType})',
      );
      return (ok: false, errorCode: 'SEND_FAILED');
    } finally {
      await sub?.cancel();
      try {
        await socket?.close();
      } catch (_) {}
    }
  }

  /// Handle incoming client connection to the TLS server.
  void _handleIncomingClient(Socket socket) {
    final lines = utf8.decoder.bind(socket).transform(const LineSplitter());
    StreamSubscription<String>? sub;

    sub = lines.listen((line) async {
      if (line.trim().isEmpty) return;

      try {
        final msg = SyncMessage.fromJson(line);

        // Handle Pairing Request (over TLS with PIN + proof-of-possession signature)
        if (msg.type == SyncMessageType.pairRequest) {
          await _handlePairRequest(socket, msg);
          return;
        }

        // For all other messages, verify device trust AND channel-bound RSA-SHA256 signature
        final serverIdentity = await _ensureTlsIdentity();
        Device? sender = await _deviceRepo.getById(msg.senderId);
        final quickShareToken = msg.payload['quick_share_token'] as String?;
        final isQuickShare =
            quickShareToken != null && validateQuickShareToken(quickShareToken);

        bool isTrustedWithValidSig = false;
        if (sender != null && sender.trusted && sender.fingerprint.isNotEmpty) {
          final peerCertPem = await serverIdentity.loadPeerCert(sender.id);
          if (peerCertPem != null && peerCertPem.isNotEmpty) {
            isTrustedWithValidSig = _verifySignedMessage(
              msg: msg,
              peerCertPem: peerCertPem,
              expectedPeerFingerprint: sender.fingerprint,
              serverIdentity: serverIdentity,
              peerIdForCache: sender.id,
            );
          }
        }

        if (!isTrustedWithValidSig || sender == null) {
          if (isQuickShare &&
              (msg.type == SyncMessageType.fileMeta ||
                  msg.type == SyncMessageType.fileChunk)) {
            sender = Device(
              id: msg.senderId,
              name: (msg.payload['sender_name'] as String?) ??
                  'Quick Share Sender',
              fingerprint: 'quickshare-${msg.senderId}',
              pairedAt: DateTime.now(),
              trusted: false,
              lastSeen: DateTime.now(),
              ipAddress: socket.remoteAddress.address,
              port: socket.remotePort,
            );
          } else {
            AppLogger.warning(
              'security',
              'Rejected unauthenticated/invalid-signature TLS peer (${socket.remoteAddress.address})',
            );
            _sendMsg(socket, SyncMessage.error(
              senderId: await _deviceRepo.getLocalDeviceId(),
              code: 'AUTH_FAILED',
              message: 'Device is not paired, revoked, or failed mutual authentication',
            ));
            await socket.flush();
            await socket.close();
            return;
          }
        }

        // Replay attack check AFTER authentication so unauthenticated peers cannot evict cache
        if (_processedMessageIds.contains(msg.id)) {
          return;
        }
        _processedMessageIds.add(msg.id);
        if (_processedMessageIds.length > 2000) {
          _processedMessageIds.remove(_processedMessageIds.first);
        }

        if (sender.trusted) {
          // Update peer network info ONLY after TLS + RSA-SHA256 verification
          var cleanRemoteIp = socket.remoteAddress.address;
          if (cleanRemoteIp.startsWith('::ffff:')) {
            cleanRemoteIp = cleanRemoteIp.substring(7);
          }
          await _deviceRepo.updateLastSeen(
            sender.id,
            ipAddress: cleanRemoteIp,
          );
        }

        if (msg.type == SyncMessageType.hello) {
          final localDeviceId = await _deviceRepo.getLocalDeviceId();
          final localDeviceName = await _deviceRepo.getLocalDeviceName();
          _sendMsg(socket, SyncMessage.hello(
            senderId: localDeviceId,
            deviceName: localDeviceName,
          ));
        } else if (msg.type == SyncMessageType.versionVector) {
          await _handleInboundVersionVector(socket, msg);
        } else if (msg.type == SyncMessageType.changes) {
          await _handleInboundChanges(socket, msg);
        } else if (msg.type == SyncMessageType.clipboardText) {
          final text = msg.payload['text'] as String?;
          final hash = msg.payload['hash'] as String?;
          final localId = await _deviceRepo.getLocalDeviceId();
          final accepts = onClipboardReceived != null &&
              (canAcceptClipboard?.call() ?? true);
          if (!accepts) {
            _sendMsg(socket, SyncMessage.error(
              senderId: localId,
              code: 'CLIPBOARD_DISABLED',
              message: 'Universal Clipboard is disabled or paused on this device',
            ));
            await socket.flush();
            return;
          }
          final isValidHash = text != null &&
              text.isNotEmpty &&
              (hash == null ||
                  hash.isEmpty ||
                  sha256.convert(utf8.encode(text)).toString() == hash);
          if (!isValidHash) {
            _sendMsg(socket, SyncMessage.error(
              senderId: localId,
              code: 'HASH_MISMATCH',
              message: 'Clipboard text checksum mismatch',
            ));
            await socket.flush();
            return;
          }
          final applied = onClipboardReceived!.call(text, msg.senderId);
          if (!applied) {
            _sendMsg(socket, SyncMessage.error(
              senderId: localId,
              code: 'CLIPBOARD_DISABLED',
              message: 'Universal Clipboard is disabled or paused on this device',
            ));
            await socket.flush();
            return;
          }
          AppLogger.info(
            'clipboard',
            'Received text (${text.length} chars) from ${sender.name}',
          );
          _sendMsg(socket, SyncMessage.ack(
            senderId: localId,
            count: 1,
          ));
          await socket.flush();
        } else if (msg.type == SyncMessageType.clipboardImage) {
          final dataBase64 = msg.payload['data'] as String?;
          final mimeType = (msg.payload['mime_type'] as String?) ?? 'image/png';
          final hash = msg.payload['hash'] as String? ?? '';
          final localId = await _deviceRepo.getLocalDeviceId();
          final acceptsImages = onClipboardImageReceived != null &&
              (canAcceptClipboardImages?.call() ?? true);
          if (!acceptsImages) {
            _sendMsg(socket, SyncMessage.error(
              senderId: localId,
              code: 'CLIPBOARD_DISABLED',
              message: 'Clipboard image sync is disabled or paused on this device',
            ));
            await socket.flush();
            return;
          }
          if (dataBase64 == null ||
              dataBase64.isEmpty ||
              dataBase64.length > ((maxClipboardImageBytes * 4) ~/ 3) + 16) {
            _sendMsg(socket, SyncMessage.error(
              senderId: localId,
              code: 'INVALID_IMAGE',
              message: 'Clipboard image missing or exceeds max size',
            ));
            await socket.flush();
            return;
          }
          final bytes = Uint8List.fromList(base64Decode(dataBase64));
          if (bytes.isEmpty || bytes.length > maxClipboardImageBytes) {
            _sendMsg(socket, SyncMessage.error(
              senderId: localId,
              code: 'INVALID_IMAGE',
              message: 'Clipboard image exceeds max size',
            ));
            await socket.flush();
            return;
          }
          final computedHash = sha256.convert(bytes).toString();
          if (hash.isNotEmpty && computedHash != hash) {
            _sendMsg(socket, SyncMessage.error(
              senderId: localId,
              code: 'HASH_MISMATCH',
              message: 'Clipboard image checksum mismatch',
            ));
            await socket.flush();
            return;
          }
          final applied = onClipboardImageReceived!.call(
            bytes,
            mimeType,
            computedHash,
            msg.senderId,
          );
          if (!applied) {
            _sendMsg(socket, SyncMessage.error(
              senderId: localId,
              code: 'CLIPBOARD_DISABLED',
              message: 'Clipboard image sync is disabled or paused on this device',
            ));
            await socket.flush();
            return;
          }
          AppLogger.info(
            'clipboard',
            'Received image ($mimeType, ${bytes.length} bytes) from ${sender.name}',
          );
          _sendMsg(socket, SyncMessage.ack(
            senderId: localId,
            count: 1,
          ));
          await socket.flush();
        } else if (msg.type == SyncMessageType.ack) {
          await _taskRepo.markChangesSynced();
        } else if (msg.type == SyncMessageType.fileMeta) {
          await _handleInboundFileMeta(socket, msg, sender);
        } else if (msg.type == SyncMessageType.fileChunk) {
          await _handleInboundFileChunk(socket, msg);
        }
      } catch (e) {
        AppLogger.warning('sync', 'Inbound frame error (${e.runtimeType})');
        // Discard errors on malformed messages and close
        try {
          await socket.close();
        } catch (_) {}
      }
    }, onError: (Object e) {
      AppLogger.warning('sync', 'Inbound socket error (${e.runtimeType})');
      try {
        socket.close();
      } catch (_) {}
    }, onDone: () {
      sub?.cancel();
    });
  }

  Future<void> _handlePairRequest(
    Socket socket,
    SyncMessage msg,
  ) async {
    final identity = await _ensureTlsIdentity();
    final localDeviceId = await _deviceRepo.getLocalDeviceId();
    final localDeviceName = await _deviceRepo.getLocalDeviceName();

    final pin = msg.payload['pairing_code'] as String? ?? '';
    final peerName = msg.payload['name'] as String? ?? 'SyncTask Peer';
    final peerCertPem = msg.payload['cert_pem'] as String?;
    final declaredFp = msg.payload['fingerprint'] as String? ?? '';

    final now = DateTime.now();
    final isPinValid = _activePairingPin != null &&
        _pairingPinExpiry != null &&
        now.isBefore(_pairingPinExpiry!) &&
        pin.isNotEmpty &&
        _constantTimeEquals(pin, _activePairingPin!);

    if (!isPinValid) {
      _failedPairingAttempts++;
      if (_failedPairingAttempts >= maxPairingAttempts) {
        cancelPairingPin();
        AppLogger.warning(
          'security',
          'Pairing PIN invalidated after $maxPairingAttempts failed attempts from ${socket.remoteAddress.address}',
        );
      } else {
        AppLogger.warning(
          'pairing',
          'Inbound pair request rejected (invalid/expired PIN, attempt $_failedPairingAttempts/$maxPairingAttempts) from ${socket.remoteAddress.address}',
        );
      }
      _sendMsg(socket, SyncMessage.pairReject(
        senderId: localDeviceId,
        reason: 'Invalid or expired pairing code',
      ));
      await socket.flush();
      await socket.close();
      return;
    }

    if (peerCertPem == null || peerCertPem.isEmpty || declaredFp.isEmpty) {
      _sendMsg(socket, SyncMessage.pairReject(
        senderId: localDeviceId,
        reason: 'Client X.509 certificate required',
      ));
      await socket.flush();
      await socket.close();
      return;
    }

    String peerCertFingerprint;
    try {
      peerCertFingerprint = TlsIdentity.fingerprintOfDer(
        TlsIdentity.pemToDer(peerCertPem),
      );
      TlsIdentity.rsaPublicKeyFromCertPem(peerCertPem);
    } catch (_) {
      _sendMsg(socket, SyncMessage.pairReject(
        senderId: localDeviceId,
        reason: 'Invalid client X.509 certificate or weak key',
      ));
      await socket.flush();
      await socket.close();
      return;
    }

    if (!_constantTimeEquals(peerCertFingerprint, declaredFp) ||
        !_verifySignedMessage(
          msg: msg,
          peerCertPem: peerCertPem,
          expectedPeerFingerprint: peerCertFingerprint,
          serverIdentity: identity,
        )) {
      _sendMsg(socket, SyncMessage.pairReject(
        senderId: localDeviceId,
        reason: 'Invalid client proof-of-possession signature',
      ));
      await socket.flush();
      await socket.close();
      return;
    }

    // Clean remote IP (remove ::ffff: IPv6 prefix if present)
    var peerIp = socket.remoteAddress.address;
    if (peerIp.startsWith('::ffff:')) {
      peerIp = peerIp.substring(7);
    }
    final peerPort = msg.payload['port'] as int? ??
        (msg.payload['listen_port'] as int?) ??
        43884;

    // Persist peer certificate & save trusted device with pinned SHA-256 fingerprint
    await identity.savePeerCert(msg.senderId, peerCertPem);
    final newDevice = Device(
      id: msg.senderId,
      name: peerName,
      fingerprint: peerCertFingerprint,
      ipAddress: peerIp,
      port: peerPort,
      pairedAt: now,
      lastSeen: now,
      trusted: true,
    );

    await _deviceRepo.save(newDevice);
    cancelPairingPin(); // Invalidate PIN after successful pair

    final acceptMsg = SyncMessage.pairAccept(
      senderId: localDeviceId,
      deviceName: localDeviceName,
      fingerprint: identity.fingerprint,
      port: actualPort ?? 43884,
    );
    acceptMsg.payload['cert_pem'] = identity.certPem;
    _sendMsg(socket, acceptMsg);
    await socket.flush();

    AppLogger.info('pairing', 'Accepted TLS pairing from $peerName ($peerIp:$peerPort).');
    onDevicePaired?.call(newDevice);
  }

  Future<void> _handleInboundVersionVector(Socket socket, SyncMessage msg) async {
    final localDeviceId = await _deviceRepo.getLocalDeviceId();
    final remoteVector = _parseVector(msg.payload);

    final localTasks = await _taskRepo.getAll(includeDeleted: true);
    final localVector = <String, String>{};
    final tasksToSend = <Map<String, dynamic>>[];

    for (final t in localTasks) {
      localVector[t.id] = '${t.revision}:${t.deviceId}';
      if (_shouldSendTask(t, remoteVector)) {
        tasksToSend.add(t.toMap());
      }
    }

    // 1. Send delta changes to client
    _sendMsg(socket, SyncMessage.changes(
      senderId: localDeviceId,
      tasks: tasksToSend,
    ));

    // 2. Send our version vector back to client
    _sendMsg(socket, SyncMessage.versionVector(
      senderId: localDeviceId,
      vector: localVector.map((k, v) => MapEntry(k, 0)),
    )..payload['vvector'] = localVector);
  }

  Map<String, String> _parseVector(Map<String, dynamic> payload) {
    if (payload['vvector'] is Map) {
      final raw = payload['vvector'] as Map;
      return raw.map((k, v) => MapEntry(k.toString(), v.toString()));
    }
    if (payload['vector'] is Map) {
      final raw = payload['vector'] as Map;
      return raw.map((k, v) => MapEntry(k.toString(), v.toString()));
    }
    return {};
  }

  bool _shouldSendTask(Task t, Map<String, String> remoteVector) {
    final remoteVal = remoteVector[t.id];
    if (remoteVal == null) return true; // Remote missing task

    final parts = remoteVal.split(':');
    final remoteRev = int.tryParse(parts[0]) ?? 0;
    final remoteDev = parts.length > 1 ? parts.sublist(1).join(':') : '';

    if (t.revision > remoteRev) return true;
    if (t.revision == remoteRev && t.deviceId != remoteDev) return true; // Concurrent edit
    return false;
  }

  Future<void> _handleInboundChanges(Socket socket, SyncMessage msg) async {
    final localDeviceId = await _deviceRepo.getLocalDeviceId();
    final tasksRaw = msg.payload['tasks'] as List<dynamic>? ?? [];

    final appliedTasks = <Task>[];
    for (final raw in tasksRaw) {
      if (raw is Map<String, dynamic>) {
        final remoteTask = Task.fromMap(raw);
        final applied = await _taskRepo.applyRemoteTask(remoteTask);
        appliedTasks.add(applied);
      }
    }

    // Mark changes synced
    await _taskRepo.markChangesSynced();
    if (tasksRaw.isNotEmpty) {
      onTasksReceived?.call();
      onRemoteTasksApplied?.call(appliedTasks);
    }

    // Send Ack to conclude the transaction
    _sendMsg(socket, SyncMessage.ack(
      senderId: localDeviceId,
      count: tasksRaw.length,
    ));
  }

  void _sendMsg(Socket socket, SyncMessage msg) {
    try {
      socket.write('${msg.toJson()}\n');
    } catch (_) {}
  }

  Future<void> _handleInboundFileMeta(Socket socket, SyncMessage msg, Device sender) async {
    final transferId = msg.payload['transfer_id'] as String? ?? '';
    if (!_safeTransferId.hasMatch(transferId)) {
      AppLogger.warning('security', 'Rejected invalid transfer_id from ${sender.name}');
      _sendMsg(socket, SyncMessage.fileAck(
        senderId: await _deviceRepo.getLocalDeviceId(),
        transferId: 'invalid',
        success: false,
        error: 'Invalid transfer_id',
      ));
      return;
    }
    try {
      final fileName = sanitizeFileName(msg.payload['file_name'] as String);
      final fileSize = msg.payload['file_size'] as int;
      final checksum = msg.payload['checksum'] as String;
      final totalChunks = msg.payload['total_chunks'] as int;

      if (fileSize < 0 ||
          fileSize > maxTransferFileBytes ||
          totalChunks < 1 ||
          totalChunks > maxTransferChunks) {
        _sendMsg(socket, SyncMessage.fileAck(
          senderId: await _deviceRepo.getLocalDeviceId(),
          transferId: transferId,
          success: false,
          error: 'File size or chunk count out of allowed bounds',
        ));
        return;
      }

      AppLogger.info('media', 'Inbound file transfer started: $transferId ($fileSize bytes, $totalChunks chunks) from ${sender.name}');

      final tempDir = Directory.systemTemp;
      final tempFile = File(path.join(tempDir.path, 'synctask_$transferId.tmp'));
      if (tempFile.existsSync()) {
        try { tempFile.deleteSync(); } catch (_) {}
      }
      final sink = tempFile.openWrite(mode: FileMode.write);

      final state = _InboundFileState(
        transferId: transferId,
        fileName: fileName,
        fileSize: fileSize,
        checksum: checksum,
        totalChunks: totalChunks,
        senderId: msg.senderId,
        senderName: sender.name,
        tempFile: tempFile,
        sink: sink,
      );
      _inboundTransfers[transferId] = state;
      onFileTransferStarted?.call(transferId, fileName, fileSize, msg.senderId, sender.name);
    } catch (e, st) {
      AppLogger.error('media', 'Failed to initialize inbound file transfer $transferId: $e', e, st);
      _sendMsg(socket, SyncMessage.fileAck(
        senderId: await _deviceRepo.getLocalDeviceId(),
        transferId: transferId,
        success: false,
        error: 'Failed to initialize file transfer: $e',
      ));
    }
  }

  Future<void> _handleInboundFileChunk(Socket socket, SyncMessage msg) async {
    final transferId = msg.payload['transfer_id'] as String? ?? '';
    final chunkIndex = msg.payload['chunk_index'] as int? ?? 0;
    final totalChunks = msg.payload['total_chunks'] as int? ?? 1;
    final dataBase64 = msg.payload['data'] as String? ?? '';

    final state = _inboundTransfers[transferId];
    if (state == null) {
      AppLogger.warning('media', 'Received chunk for uninitialized transfer $transferId');
      return;
    }
    if (state.senderId != msg.senderId) {
      AppLogger.warning('security', 'Rejected chunk sender mismatch on transfer $transferId');
      return;
    }

    try {
      final chunkBytes = base64Decode(dataBase64);
      state.sink.add(chunkBytes);
      state.bytesReceived += chunkBytes.length;
      state.receivedChunks++;

      onFileTransferProgress?.call(transferId, state.bytesReceived, state.fileSize);

      if (chunkIndex >= totalChunks - 1 || state.receivedChunks >= totalChunks) {
        await state.sink.flush();
        await state.sink.close();

        final fileBytes = await state.tempFile.readAsBytes();
        final calculatedHash = sha256.convert(fileBytes).toString();

        if (calculatedHash.toLowerCase() == state.checksum.toLowerCase()) {
          final saveDir = await getMediaSaveDirectory();
          final safeName = sanitizeFileName(state.fileName);
          String destPath = path.join(saveDir.path, safeName);

          if (File(destPath).existsSync()) {
            final ext = path.extension(safeName);
            final base = path.basenameWithoutExtension(safeName);
            final ts = DateTime.now().millisecondsSinceEpoch;
            destPath = path.join(saveDir.path, '${base}_$ts$ext');
          }

          final savedFile = await state.tempFile.copy(destPath);
          try { state.tempFile.deleteSync(); } catch (_) {}

          _inboundTransfers.remove(transferId);
          AppLogger.info('media', 'Inbound file $transferId received and verified successfully');

          _sendMsg(socket, SyncMessage.fileAck(
            senderId: await _deviceRepo.getLocalDeviceId(),
            transferId: transferId,
            success: true,
          ));

          onFileTransferCompleted?.call(transferId, savedFile, state.senderId, state.senderName);
        } else {
          AppLogger.error('media', 'Checksum mismatch for transfer $transferId');
          _inboundTransfers.remove(transferId);
          try { state.tempFile.deleteSync(); } catch (_) {}
          _sendMsg(socket, SyncMessage.fileAck(
            senderId: await _deviceRepo.getLocalDeviceId(),
            transferId: transferId,
            success: false,
            error: 'SHA-256 checksum mismatch',
          ));
          onFileTransferFailed?.call(transferId, 'Checksum mismatch');
        }
      }
    } catch (e, st) {
      AppLogger.error('media', 'Error processing chunk for transfer $transferId: $e', e, st);
      try { await state.sink.close(); } catch (_) {}
      try { state.tempFile.deleteSync(); } catch (_) {}
      _inboundTransfers.remove(transferId);

      _sendMsg(socket, SyncMessage.fileAck(
        senderId: await _deviceRepo.getLocalDeviceId(),
        transferId: transferId,
        success: false,
        error: e.toString(),
      ));
      onFileTransferFailed?.call(transferId, e.toString());
    }
  }

  Future<bool> sendFileToPeer({
    required Device device,
    required File file,
    required String transferId,
    Function(int bytesSent, int totalBytes)? onProgress,
  }) async {
    final fileName = path.basename(file.path);
    final fileBytes = await file.readAsBytes();
    final fileSize = fileBytes.length;
    final checksum = sha256.convert(fileBytes).toString();

    final localDeviceId = await _deviceRepo.getLocalDeviceId();
    final localDeviceName = await _deviceRepo.getLocalDeviceName();

    const chunkSize = 64 * 1024;
    final totalChunks = (fileSize / chunkSize).ceil().clamp(1, 999999);

    final host = device.ipAddress;
    if (host == null || host.isEmpty) {
      AppLogger.warning('media', 'Cannot send file: Peer ${device.name} IP is unknown');
      return false;
    }

    AppLogger.info('media', 'Connecting to ${device.name} ($host:${device.port}) to send file ($fileSize bytes, $totalChunks chunks)');

    SecureSocket? socket;
    try {
      final identity = await _ensureTlsIdentity();
      final conn = await _connectSecure(
        host: host,
        port: device.port,
        pinnedFingerprint: device.fingerprint,
        timeout: const Duration(seconds: 8),
      );
      socket = conn.socket;

      final lines = utf8.decoder.bind(socket).transform(const LineSplitter());
      final completer = Completer<bool>();

      final sub = lines.listen((line) {
        if (line.trim().isEmpty) return;
        try {
          final msg = SyncMessage.fromJson(line);
          if (msg.type == SyncMessageType.fileAck) {
            final success = msg.payload['success'] as bool? ?? false;
            final error = msg.payload['error'] as String?;
            if (success) {
              AppLogger.info('media', 'Peer accepted and completed file transfer $transferId');
            } else {
              AppLogger.warning('media', 'Peer rejected file transfer $transferId: $error');
            }
            if (!completer.isCompleted) {
              completer.complete(success);
            }
          } else if (msg.type == SyncMessageType.error) {
            final errCode = msg.payload['code'] as String? ?? 'ERROR';
            final errMsg = msg.payload['message'] as String? ?? '';
            AppLogger.error('media', 'Peer returned error for transfer $transferId: $errCode - $errMsg');
            if (!completer.isCompleted) {
              completer.complete(false);
            }
          }
        } catch (_) {}
      }, onError: (err) {
        AppLogger.error('media', 'Socket stream error during file transfer: $err');
        if (!completer.isCompleted) completer.complete(false);
      }, onDone: () {
        if (!completer.isCompleted) completer.complete(false);
      });

      _sendMsg(
        socket,
        _signMessage(
          SyncMessage.hello(
            senderId: localDeviceId,
            deviceName: localDeviceName,
          ),
          serverFingerprint: device.fingerprint,
          identity: identity,
        ),
      );

      _sendMsg(
        socket,
        _signMessage(
          SyncMessage.fileMeta(
            senderId: localDeviceId,
            transferId: transferId,
            fileName: fileName,
            fileSize: fileSize,
            fileType: path.extension(fileName),
            checksum: checksum,
            totalChunks: totalChunks,
          ),
          serverFingerprint: device.fingerprint,
          identity: identity,
        ),
      );

      await socket.flush();

      int bytesSent = 0;
      for (int i = 0; i < totalChunks; i++) {
        if (completer.isCompleted) {
          // Aborted early by peer rejection/error
          break;
        }

        final start = i * chunkSize;
        final end = (start + chunkSize).clamp(0, fileSize);
        final chunk = fileBytes.sublist(start, end);
        final base64Chunk = base64Encode(chunk);

        _sendMsg(
          socket,
          _signMessage(
            SyncMessage.fileChunk(
              senderId: localDeviceId,
              transferId: transferId,
              chunkIndex: i,
              totalChunks: totalChunks,
              dataBase64: base64Chunk,
            ),
            serverFingerprint: device.fingerprint,
            identity: identity,
          ),
        );

        bytesSent += chunk.length;
        onProgress?.call(bytesSent, fileSize);

        if (i % 4 == 0) {
          await socket.flush();
          await Future.delayed(const Duration(milliseconds: 10));
        }
      }

      await socket.flush();

      final success = await completer.future.timeout(
        const Duration(seconds: 45),
        onTimeout: () {
          AppLogger.warning('media', 'File transfer $transferId timed out waiting for peer acknowledgement');
          return false;
        },
      );

      await sub.cancel();
      return success;
    } catch (e) {
      AppLogger.error('media', 'File transfer $transferId failed: $e');
      return false;
    } finally {
      try {
        await socket?.close();
      } catch (_) {}
    }
  }

  Future<bool> sendFileViaQuickShare({
    required String host,
    required int port,
    required String token,
    required String targetDeviceName,
    required File file,
    required String transferId,
    Function(int bytesSent, int totalBytes)? onProgress,
  }) async {
    final fileName = path.basename(file.path);
    final fileBytes = await file.readAsBytes();
    final fileSize = fileBytes.length;
    final checksum = sha256.convert(fileBytes).toString();

    final localDeviceId = await _deviceRepo.getLocalDeviceId();
    final localDeviceName = await _deviceRepo.getLocalDeviceName();

    const chunkSize = 64 * 1024;
    final totalChunks = (fileSize / chunkSize).ceil().clamp(1, 999999);

    AppLogger.info('media', 'Connecting to $targetDeviceName ($host:$port) via Quick Share ($fileSize bytes, $totalChunks chunks)');

    Socket socket;
    try {
      final conn = await _connectSecure(
        host: host,
        port: port,
        timeout: const Duration(seconds: 8),
      );
      socket = conn.socket;
    } catch (e) {
      AppLogger.error('media', 'Failed to connect to Quick Share receiver $host:$port: $e');
      return false;
    }

    try {
      final lines = utf8.decoder.bind(socket).transform(const LineSplitter());
      final completer = Completer<bool>();

      final sub = lines.listen((line) {
        if (line.trim().isEmpty) return;
        try {
          final msg = SyncMessage.fromJson(line);
          if (msg.type == SyncMessageType.fileAck) {
            final success = msg.payload['success'] as bool? ?? false;
            final error = msg.payload['error'] as String?;
            if (success) {
              AppLogger.info('media', 'Quick Share accepted and completed file transfer $transferId');
            } else {
              AppLogger.warning('media', 'Quick Share rejected file transfer $transferId: $error');
            }
            if (!completer.isCompleted) {
              completer.complete(success);
            }
          } else if (msg.type == SyncMessageType.error) {
            final errCode = msg.payload['code'] as String? ?? 'ERROR';
            final errMsg = msg.payload['message'] as String? ?? '';
            AppLogger.error('media', 'Quick Share receiver returned error: $errCode - $errMsg');
            if (!completer.isCompleted) {
              completer.complete(false);
            }
          }
        } catch (_) {}
      }, onError: (err) {
        AppLogger.error('media', 'Socket stream error during Quick Share file transfer: $err');
        if (!completer.isCompleted) completer.complete(false);
      }, onDone: () {
        if (!completer.isCompleted) completer.complete(false);
      });

      _sendMsg(socket, SyncMessage.fileMeta(
        senderId: localDeviceId,
        transferId: transferId,
        fileName: fileName,
        fileSize: fileSize,
        fileType: path.extension(fileName),
        checksum: checksum,
        totalChunks: totalChunks,
        quickShareToken: token,
        senderName: localDeviceName,
      ));

      await socket.flush();

      int bytesSent = 0;
      for (int i = 0; i < totalChunks; i++) {
        if (completer.isCompleted) {
          break;
        }

        final start = i * chunkSize;
        final end = (start + chunkSize).clamp(0, fileSize);
        final chunk = fileBytes.sublist(start, end);
        final base64Chunk = base64Encode(chunk);

        _sendMsg(socket, SyncMessage.fileChunk(
          senderId: localDeviceId,
          transferId: transferId,
          chunkIndex: i,
          totalChunks: totalChunks,
          dataBase64: base64Chunk,
          quickShareToken: token,
        ));

        bytesSent += chunk.length;
        onProgress?.call(bytesSent, fileSize);

        if (i % 4 == 0) {
          await socket.flush();
          await Future.delayed(const Duration(milliseconds: 10));
        }
      }

      await socket.flush();

      final success = await completer.future.timeout(
        const Duration(seconds: 45),
        onTimeout: () => false,
      );

      await sub.cancel();
      return success;
    } catch (e) {
      AppLogger.error('media', 'File transfer $transferId failed: $e');
      return false;
    } finally {
      try {
        await socket.close();
      } catch (_) {}
    }
  }

  void dispose() {
    stop();
    _statusController.close();
  }
}

class _InboundFileState {
  final String transferId;
  final String fileName;
  final int fileSize;
  final String checksum;
  final int totalChunks;
  final String senderId;
  final String senderName;
  final File tempFile;
  final IOSink sink;
  int receivedChunks = 0;
  int bytesReceived = 0;

  _InboundFileState({
    required this.transferId,
    required this.fileName,
    required this.fileSize,
    required this.checksum,
    required this.totalChunks,
    required this.senderId,
    required this.senderName,
    required this.tempFile,
    required this.sink,
  });

}
