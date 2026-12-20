import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;

import 'native_media_service.dart';

/// Represents an image read from or written to the system clipboard.
class ClipboardImagePayload {
  final Uint8List bytes;
  final String mimeType;

  const ClipboardImagePayload({
    required this.bytes,
    this.mimeType = 'image/png',
  });
}

abstract class ClipboardService {
  Stream<String> get onLocalCopy;
  Stream<ClipboardImagePayload> get onLocalImageCopy;
  Future<void> writeText(String text);
  Future<String?> readText();
  Future<void> writeImage(Uint8List bytes, {String mimeType = 'image/png'});
  Future<ClipboardImagePayload?> readImage();
  Future<void> checkNow();
  void startListening({Duration pollInterval = const Duration(seconds: 1)});
  void stopListening();
  void dispose();
}

class PlatformClipboardService implements ClipboardService {
  final StreamController<String> _copyController =
      StreamController<String>.broadcast();
  final StreamController<ClipboardImagePayload> _imageCopyController =
      StreamController<ClipboardImagePayload>.broadcast();
  Timer? _pollTimer;
  String? _lastSeenText;
  String? _lastSeenImageHash;
  bool _isListening = false;
  bool _isPolling = false;
  bool _seeded = false;
  int _tickCount = 0;

  @override
  Stream<String> get onLocalCopy => _copyController.stream;

  @override
  Stream<ClipboardImagePayload> get onLocalImageCopy =>
      _imageCopyController.stream;

  @override
  Future<String?> readText() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      return data?.text;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> writeText(String text) async {
    _lastSeenText = text;
    _lastSeenImageHash = null;
    try {
      await Clipboard.setData(ClipboardData(text: text));
    } catch (_) {}
  }

  @override
  Future<ClipboardImagePayload?> readImage() async {
    try {
      final filePath = await NativeMediaService.getClipboardImage();
      if (filePath == null || filePath.isEmpty) return null;
      final file = File(filePath);
      if (!file.existsSync()) return null;
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) return null;
      return ClipboardImagePayload(
        bytes: bytes,
        mimeType: _mimeFromPath(filePath),
      );
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> writeImage(
    Uint8List bytes, {
    String mimeType = 'image/png',
  }) async {
    final hash = sha256.convert(bytes).toString();
    _lastSeenImageHash = hash;
    _lastSeenText = null;
    try {
      final ext = _extFromMime(mimeType);
      final target = File(
        path.join(Directory.systemTemp.path, 'synctask_clip_recv$ext'),
      );
      await target.writeAsBytes(bytes, flush: true);
      await NativeMediaService.setClipboardImage(
        filePath: target.path,
        mimeType: mimeType,
      );
    } catch (_) {}
  }

  Future<void> _seedInitial() async {
    if (_seeded) return;
    final text = await readText();
    final image = await readImage();
    _lastSeenText = text;
    if (image != null && image.bytes.isNotEmpty) {
      _lastSeenImageHash = sha256.convert(image.bytes).toString();
    }
    _seeded = true;
  }

  @override
  Future<void> checkNow() async {
    if (_isPolling) return;
    _isPolling = true;
    try {
      _seeded = true;
      await _pollText();
      await _pollImage();
    } finally {
      _isPolling = false;
    }
  }

  Future<void> _pollText() async {
    final current = await readText();
    if (current != null && current.isNotEmpty && current != _lastSeenText) {
      _lastSeenText = current;
      _lastSeenImageHash = null;
      if (!_copyController.isClosed) {
        _copyController.add(current);
      }
    }
  }

  Future<void> _pollImage() async {
    final image = await readImage();
    if (image == null || image.bytes.isEmpty) {
      _lastSeenImageHash = null;
      return;
    }
    final hash = sha256.convert(image.bytes).toString();
    if (hash != _lastSeenImageHash) {
      _lastSeenImageHash = hash;
      _lastSeenText = null;
      if (!_imageCopyController.isClosed) {
        _imageCopyController.add(image);
      }
    }
  }

  @override
  void startListening({Duration pollInterval = const Duration(seconds: 1)}) {
    if (_isListening) return;
    _isListening = true;
    _seeded = false;
    _tickCount = 0;

    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(pollInterval, (_) async {
      if (_isPolling) return;
      _isPolling = true;
      try {
        if (!_seeded) {
          await _seedInitial();
          return;
        }
        await _pollText();
        // Check images every 2nd tick to keep CPU usage light
        _tickCount++;
        if (_tickCount % 2 == 0) {
          await _pollImage();
        }
      } finally {
        _isPolling = false;
      }
    });
  }

  @override
  void stopListening() {
    _isListening = false;
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  @override
  void dispose() {
    stopListening();
    _copyController.close();
    _imageCopyController.close();
  }

  static String _mimeFromPath(String filePath) {
    final ext = path.extension(filePath).toLowerCase();
    switch (ext) {
      case '.jpg':
      case '.jpeg':
        return 'image/jpeg';
      case '.webp':
        return 'image/webp';
      case '.gif':
        return 'image/gif';
      case '.bmp':
        return 'image/bmp';
      default:
        return 'image/png';
    }
  }

  static String _extFromMime(String mimeType) {
    final lower = mimeType.toLowerCase();
    if (lower.contains('jpeg') || lower.contains('jpg')) return '.jpg';
    if (lower.contains('webp')) return '.webp';
    if (lower.contains('gif')) return '.gif';
    if (lower.contains('bmp')) return '.bmp';
    return '.png';
  }
}
