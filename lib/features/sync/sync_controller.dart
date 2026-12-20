import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:synctask/core/logger/app_logger.dart';
import 'package:synctask/data/models/device.dart';
import 'package:synctask/data/repositories/device_repository.dart';
import 'package:synctask/data/repositories/task_repository.dart';
import 'package:synctask/features/sync/discovery/lan_discovery.dart';
import 'package:synctask/features/sync/transport/sync_engine.dart';

class SyncController extends ChangeNotifier {
  final DeviceRepository _deviceRepo;
  final SyncEngine _engine;
  final LanDiscovery _discovery;

  List<Device> _devices = [];
  List<DiscoveredPeer> _discoveredPeers = [];
  bool _isSyncing = false;
  String? _statusMessage;
  String? _activePairingPin;
  String _localDeviceId = '';
  String _localDeviceName = '';

  /// Callback invoked after a trusted peer completes a verified sync/reconnect.
  VoidCallback? onPeerReachable;

  StreamSubscription? _discoverySub;
  Timer? _debounceTimer;
  Timer? _periodicSyncTimer;
  bool _disposed = false;

  SyncController({
    required TaskRepository taskRepo,
    required DeviceRepository deviceRepo,
    SyncEngine? engine,
    LanDiscovery? discovery,
  })  : _deviceRepo = deviceRepo,
        _engine = engine ??
            SyncEngine(
              taskRepo: taskRepo,
              deviceRepo: deviceRepo,
            ),
        _discovery = discovery ?? LanDiscovery();

  List<Device> get devices => _devices;
  List<Device> get trustedDevices => _devices.where((d) => d.trusted).toList();
  List<DiscoveredPeer> get discoveredPeers => _discoveredPeers;
  bool get isSyncing => _isSyncing;
  String? get statusMessage => _statusMessage;
  String? get activePairingPin => _activePairingPin;
  String get localDeviceId => _localDeviceId;
  String get localDeviceName => _localDeviceName;
  SyncEngine get engine => _engine;

  /// Check if a specific device is reachable on the local network or was seen recently.
  bool isDeviceOnline(Device device) {
    if (!device.trusted) return false;
    if (_discoveredPeers.any((p) => p.id == device.id)) return true;
    if (device.lastSeen != null) {
      final diff = DateTime.now().difference(device.lastSeen!);
      if (diff.inSeconds <= 90) return true;
    }
    return false;
  }

  /// Whether any trusted paired peer is online and connected.
  bool get hasConnectedDevice => _devices.any(isDeviceOnline);

  /// Count of online connected paired peers.
  int get connectedDeviceCount => _devices.where(isDeviceOnline).length;

  /// Name of primary connected peer, if any.
  String? get connectedDeviceName {
    final online = _devices.where(isDeviceOnline).firstOrNull;
    return online?.name;
  }

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  Future<void> init() async {
    _localDeviceId = await _deviceRepo.getLocalDeviceId();
    _localDeviceName = await _deviceRepo.getLocalDeviceName();

    await _engine.start();
    await _discovery.start(
      localDeviceId: _localDeviceId,
      localDeviceName: _localDeviceName,
      localTcpPort: _engine.actualPort ?? 43884,
    );

    _discoverySub = _discovery.peersStream.listen((peers) {
      _discoveredPeers = peers;
      // Do NOT blindly overwrite trusted device IP/port in SQLite from unauthenticated UDP beacons.
      // Instead, if a known peer appears at a new address, probe it via pinned TLS + RSA-SHA256
      // and update SQLite ONLY after cryptographic verification succeeds.
      for (final peer in peers) {
        final match = _devices.where((d) => d.id == peer.id && d.trusted).firstOrNull;
        if (match != null &&
            (match.ipAddress != peer.ipAddress || match.port != peer.port)) {
          _probeUpdatedPeerAddress(match, peer.ipAddress, peer.port);
        }
      }
      final hasKnownOnline = peers.any((p) => _devices.any((d) => d.id == p.id && d.trusted));
      if (hasKnownOnline && !_isSyncing) {
        triggerAutoSync();
      }
      _safeNotify();
    });

    await refreshDevices();

    // Instantly react when a device is paired (either incoming or outgoing)
    _engine.onDevicePaired = (device) async {
      if (_disposed) return;
      AppLogger.info('sync', 'Device paired callback received for ${device.name} (${device.ipAddress}:${device.port})');
      await refreshDevices();
      if (_disposed) return;
      await syncDevice(device);
    };

    // Fast periodic background sync every 8 seconds with paired peers
    _periodicSyncTimer = Timer.periodic(const Duration(seconds: 8), (_) async {
      await refreshDevices();
      if (!_isSyncing && _devices.any((d) => d.trusted && d.ipAddress != null)) {
        syncAll(silent: true);
      }
    });
  }

  final Map<String, DateTime> _lastAddressProbe = {};

  Future<void> _probeUpdatedPeerAddress(
    Device trustedDevice,
    String candidateIp,
    int candidatePort,
  ) async {
    final key = '${trustedDevice.id}@$candidateIp:$candidatePort';
    final last = _lastAddressProbe[key];
    if (last != null && DateTime.now().difference(last).inSeconds < 10) {
      return;
    }
    _lastAddressProbe[key] = DateTime.now();

    final candidate = trustedDevice.copyWith(
      ipAddress: candidateIp,
      port: candidatePort,
    );
    final res = await _engine.syncWithDevice(
      candidate,
      updateAddressOnSuccess: true,
    );
    if (res.success && !_disposed) {
      AppLogger.info(
        'sync',
        'Verified new LAN address for ${trustedDevice.name} via pinned TLS ($candidateIp:$candidatePort)',
      );
      await refreshDevices();
      onPeerReachable?.call();
    }
  }

  Future<void> refreshDevices() async {
    if (_disposed) return;
    _devices = await _deviceRepo.getAll();
    _safeNotify();
  }

  String startPairingMode() {
    _activePairingPin = _engine.generatePairingPin();
    _safeNotify();
    return _activePairingPin!;
  }

  void cancelPairingMode() {
    _engine.cancelPairingPin();
    _activePairingPin = null;
    _safeNotify();
  }

  Future<PairResult> pairWithPeer({
    required String host,
    required int port,
    required String pin,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    _isSyncing = true;
    _statusMessage = 'Pairing with $host...';
    _safeNotify();

    try {
      final res = await _engine.pairWithPeer(
        host: host,
        port: port,
        pin: pin,
        timeout: timeout,
      );

      if (res.success) {
        _statusMessage = 'Paired with ${res.device?.name ?? "peer"}!';
        await refreshDevices();
        // Immediately sync after pairing
        if (!_disposed && res.device != null) {
          await syncDevice(res.device!);
        }
      } else {
        _statusMessage = 'Pairing failed: ${res.error}';
      }
      return res;
    } finally {
      _isSyncing = false;
      _safeNotify();
    }
  }

  Future<SyncResult> syncDevice(Device device) async {
    if (_disposed) {
      return const SyncResult(success: false, error: 'Controller disposed');
    }
    _isSyncing = true;
    _statusMessage = 'Syncing with ${device.name}...';
    _safeNotify();

    try {
      final res = await _engine.syncWithDevice(device);
      if (res.success) {
        _statusMessage =
            'Synced with ${device.name}: sent ${res.changesSent}, received ${res.changesReceived}';
      } else {
        _statusMessage = 'Sync error with ${device.name}: ${res.error}';
      }
      await refreshDevices();
      return res;
    } finally {
      _isSyncing = false;
      _safeNotify();
    }
  }

  void triggerAutoSync() {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(const Duration(milliseconds: 300), () {
      if (!_isSyncing) {
        syncAll(silent: true);
      }
    });
  }

  Future<void> syncAll({bool silent = false}) async {
    final trusted = _devices.where((d) => d.trusted && d.ipAddress != null).toList();
    if (trusted.isEmpty) {
      if (!silent) {
        _statusMessage = 'No trusted devices with known IP to sync';
        _safeNotify();
      }
      return;
    }

    if (!silent) {
      _isSyncing = true;
      _safeNotify();
    }

    int totalSent = 0;
    int totalReceived = 0;
    int successCount = 0;

    final results = await Future.wait(
      trusted.map((dev) => _engine.syncWithDevice(dev)),
    );
    for (final res in results) {
      if (res.success) {
        successCount++;
        totalSent += res.changesSent;
        totalReceived += res.changesReceived;
      }
    }

    if (!silent || (totalSent > 0 || totalReceived > 0)) {
      _statusMessage =
          'Sync completed ($successCount/${trusted.length} peers): $totalSent sent, $totalReceived received';
    }
    if (successCount > 0 && !_disposed) {
      onPeerReachable?.call();
    }
    _isSyncing = false;
    await refreshDevices();
  }

  Future<void> setDeviceTrust(String deviceId, bool trusted) async {
    await _deviceRepo.setTrust(deviceId, trusted);
    await refreshDevices();
  }

  Future<void> removeDevice(String deviceId) async {
    await _engine.removePeerCert(deviceId);
    await _deviceRepo.delete(deviceId);
    await refreshDevices();
  }

  Future<void> updateLocalDeviceName(String name) async {
    if (name.trim().isEmpty) return;
    await _deviceRepo.setLocalDeviceName(name.trim());
    _localDeviceName = name.trim();
    _discovery.broadcastBeacon();
    _safeNotify();
  }

  @override
  void dispose() {
    _disposed = true;
    _engine.onDevicePaired = null;
    _debounceTimer?.cancel();
    _periodicSyncTimer?.cancel();
    _discoverySub?.cancel();
    _discovery.dispose();
    _engine.dispose();
    super.dispose();
  }
}
