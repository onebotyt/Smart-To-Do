import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:synctask/features/sync/transport/sync_engine.dart';
import 'package:synctask/platform/clipboard_service.dart';

class ClipboardController extends ChangeNotifier {
  static const String prefEnabledKey = 'pref_clipboard_sync_enabled';
  static const String prefPausedKey = 'pref_clipboard_sync_paused';
  static const String prefImagesEnabledKey = 'pref_clipboard_images_enabled';

  final ClipboardService _clipboardService;
  final SyncEngine _syncEngine;

  bool _isEnabled = false;
  bool _isPaused = false;
  bool _imagesEnabled = true;
  DateTime? _lastSyncedAt;
  String? _lastContentType;
  String? _lastError;
  int _syncCount = 0;

  // Rolling cache of recent hashes to prevent echo loops and duplicates
  final Set<String> _recentHashes = {};

  StreamSubscription<String>? _localCopySub;
  StreamSubscription<ClipboardImagePayload>? _localImageCopySub;

  ClipboardController({
    required SyncEngine syncEngine,
    ClipboardService? clipboardService,
  })  : _syncEngine = syncEngine,
        _clipboardService = clipboardService ?? PlatformClipboardService() {
    _syncEngine.onClipboardReceived = _handleRemoteClipboard;
    _syncEngine.onClipboardImageReceived = _handleRemoteClipboardImage;
  }

  bool get isEnabled => _isEnabled;
  bool get isPaused => _isPaused;
  bool get imagesEnabled => _imagesEnabled;
  DateTime? get lastSyncedAt => _lastSyncedAt;
  String? get lastContentType => _lastContentType;
  String? get lastError => _lastError;
  int get syncCount => _syncCount;
  ClipboardService get clipboardService => _clipboardService;

  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    _isEnabled = prefs.getBool(prefEnabledKey) ?? false;
    _isPaused = prefs.getBool(prefPausedKey) ?? false;
    _imagesEnabled = prefs.getBool(prefImagesEnabledKey) ?? true;

    if (_isEnabled && !_isPaused) {
      _startListening();
    }
    notifyListeners();
  }

  Future<void> setEnabled(bool enabled) async {
    _isEnabled = enabled;
    _lastError = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(prefEnabledKey, enabled);

    if (_isEnabled && !_isPaused) {
      _startListening();
    } else {
      _stopListening();
    }
    notifyListeners();
  }

  Future<void> setPaused(bool paused) async {
    _isPaused = paused;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(prefPausedKey, paused);

    if (_isEnabled && !_isPaused) {
      _startListening();
    } else {
      _stopListening();
    }
    notifyListeners();
  }

  Future<void> setImagesEnabled(bool enabled) async {
    _imagesEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(prefImagesEnabledKey, enabled);
    notifyListeners();
  }

  /// Triggers an immediate clipboard poll (e.g. when returning to the app on Android 10+).
  Future<void> checkClipboardOnResume() async {
    if (!_isEnabled || _isPaused) return;
    await _clipboardService.checkNow();
  }

  /// Manually reads and broadcasts the current clipboard text or image to paired peers.
  Future<bool> sendCurrentClipboardNow() async {
    if (!_isEnabled || _isPaused) return false;
    _lastError = null;

    if (_imagesEnabled) {
      final image = await _clipboardService.readImage();
      if (image != null && image.bytes.isNotEmpty) {
        final hash = _computeBytesHash(image.bytes);
        final delivered = await _syncEngine.broadcastClipboardImage(
          image.bytes,
          image.mimeType,
          hash,
        );
        if (delivered > 0) {
          _recordHash(hash);
          _lastSyncedAt = DateTime.now();
          _lastContentType = 'image';
          _syncCount++;
          notifyListeners();
          return true;
        }
        _lastError = 'No paired peer accepted the clipboard image';
        notifyListeners();
        return false;
      }
    }

    final text = await _clipboardService.readText();
    if (text != null && text.trim().isNotEmpty) {
      final hash = _computeHash(text);
      final delivered = await _syncEngine.broadcastClipboardText(text, hash);
      if (delivered > 0) {
        _recordHash(hash);
        _lastSyncedAt = DateTime.now();
        _lastContentType = 'text';
        _syncCount++;
        notifyListeners();
        return true;
      }
      _lastError = 'No paired peer accepted the clipboard text';
      notifyListeners();
      return false;
    }

    _lastError = 'Clipboard is empty';
    notifyListeners();
    return false;
  }

  void _startListening() {
    _clipboardService.startListening();
    _localCopySub?.cancel();
    _localImageCopySub?.cancel();
    _localCopySub = _clipboardService.onLocalCopy.listen(_handleLocalCopy);
    _localImageCopySub =
        _clipboardService.onLocalImageCopy.listen(_handleLocalImageCopy);
  }

  void _stopListening() {
    _localCopySub?.cancel();
    _localCopySub = null;
    _localImageCopySub?.cancel();
    _localImageCopySub = null;
    _clipboardService.stopListening();
  }

  void _recordHash(String hash) {
    _recentHashes.add(hash);
    if (_recentHashes.length > 50) {
      _recentHashes.remove(_recentHashes.first);
    }
  }

  String _computeHash(String text) {
    return sha256.convert(utf8.encode(text)).toString();
  }

  String _computeBytesHash(Uint8List bytes) {
    return sha256.convert(bytes).toString();
  }

  Future<void> _handleLocalCopy(String text) async {
    if (!_isEnabled || _isPaused || text.trim().isEmpty) return;

    final hash = _computeHash(text);
    if (_recentHashes.contains(hash)) {
      return;
    }

    final delivered = await _syncEngine.broadcastClipboardText(text, hash);
    if (delivered > 0) {
      // Only cache hash after successful delivery so failed sends can retry
      _recordHash(hash);
      _lastError = null;
      _lastSyncedAt = DateTime.now();
      _lastContentType = 'text';
      _syncCount++;
      notifyListeners();
    } else {
      _lastError = 'Waiting for a reachable paired device';
      notifyListeners();
    }
  }

  Future<void> _handleLocalImageCopy(ClipboardImagePayload image) async {
    if (!_isEnabled || _isPaused || !_imagesEnabled || image.bytes.isEmpty) {
      return;
    }

    if (image.bytes.length > SyncEngine.maxClipboardImageBytes) {
      _lastError = 'Clipboard image exceeds 10 MB limit';
      notifyListeners();
      return;
    }

    final hash = _computeBytesHash(image.bytes);
    if (_recentHashes.contains(hash)) {
      return;
    }

    final delivered = await _syncEngine.broadcastClipboardImage(
      image.bytes,
      image.mimeType,
      hash,
    );
    if (delivered > 0) {
      _recordHash(hash);
      _lastError = null;
      _lastSyncedAt = DateTime.now();
      _lastContentType = 'image';
      _syncCount++;
      notifyListeners();
    } else {
      _lastError = 'Waiting for a reachable paired device';
      notifyListeners();
    }
  }

  Future<void> _handleRemoteClipboard(String text, String senderId) async {
    if (!_isEnabled || _isPaused || text.trim().isEmpty) return;

    final hash = _computeHash(text);
    if (_recentHashes.contains(hash)) {
      return;
    }

    _recordHash(hash);
    await _clipboardService.writeText(text);

    _lastError = null;
    _lastSyncedAt = DateTime.now();
    _lastContentType = 'text';
    _syncCount++;
    notifyListeners();
  }

  Future<void> _handleRemoteClipboardImage(
    Uint8List bytes,
    String mimeType,
    String hash,
    String senderId,
  ) async {
    if (!_isEnabled || _isPaused || !_imagesEnabled || bytes.isEmpty) return;

    final effectiveHash = hash.isNotEmpty ? hash : _computeBytesHash(bytes);
    if (_recentHashes.contains(effectiveHash)) {
      return;
    }

    _recordHash(effectiveHash);
    await _clipboardService.writeImage(bytes, mimeType: mimeType);

    _lastError = null;
    _lastSyncedAt = DateTime.now();
    _lastContentType = 'image';
    _syncCount++;
    notifyListeners();
  }

  @override
  void dispose() {
    if (_syncEngine.onClipboardReceived == _handleRemoteClipboard) {
      _syncEngine.onClipboardReceived = null;
    }
    if (_syncEngine.onClipboardImageReceived == _handleRemoteClipboardImage) {
      _syncEngine.onClipboardImageReceived = null;
    }
    _stopListening();
    _clipboardService.dispose();
    super.dispose();
  }
}
