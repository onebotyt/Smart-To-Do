import 'dart:io';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

Directory? _customSaveDirectory;

void setCustomMediaSaveDirectory(Directory? dir) {
  _customSaveDirectory = dir;
}

Future<Directory> getMediaSaveDirectory() async {
  if (_customSaveDirectory != null) {
    if (!_customSaveDirectory!.existsSync()) {
      _customSaveDirectory!.createSync(recursive: true);
    }
    return _customSaveDirectory!;
  }

  Directory? baseDir;
  try {
    if (Platform.isAndroid) {
      try {
        baseDir = await getExternalStorageDirectory();
      } catch (_) {}
      if (baseDir == null) {
        try {
          baseDir = await getApplicationDocumentsDirectory();
        } catch (_) {}
      }
    } else {
      try {
        baseDir = await getDownloadsDirectory();
      } catch (_) {}
      if (baseDir == null) {
        try {
          baseDir = await getApplicationDocumentsDirectory();
        } catch (_) {}
      }
    }
  } catch (_) {
    baseDir = null;
  }

  baseDir ??= Directory.systemTemp;

  try {
    final syncTaskDir = Directory(path.join(baseDir.path, 'SyncTask'));
    if (!syncTaskDir.existsSync()) {
      syncTaskDir.createSync(recursive: true);
    }
    return syncTaskDir;
  } catch (_) {
    try {
      if (!baseDir.existsSync()) {
        baseDir.createSync(recursive: true);
      }
      return baseDir;
    } catch (_) {
      return Directory.systemTemp;
    }
  }
}

const Set<String> _windowsReservedNames = {
  'CON', 'PRN', 'AUX', 'NUL',
  'COM1', 'COM2', 'COM3', 'COM4', 'COM5', 'COM6', 'COM7', 'COM8', 'COM9',
  'LPT1', 'LPT2', 'LPT3', 'LPT4', 'LPT5', 'LPT6', 'LPT7', 'LPT8', 'LPT9',
};

String sanitizeFileName(String name) {
  var safe = path.basename(name);
  safe = safe.replaceAll(RegExp(r'[\x00-\x1F\\/:*?"<>|]'), '_');
  safe = safe.replaceAll('..', '_');
  safe = safe.trim().replaceAll(RegExp(r'\.+$'), '');
  if (safe.isEmpty || RegExp(r'^[_.\s]+$').hasMatch(safe)) {
    safe = 'file';
  }
  final stem = path.basenameWithoutExtension(safe).toUpperCase();
  if (_windowsReservedNames.contains(stem)) {
    safe = '_$safe';
  }
  if (safe.length > 180) {
    final ext = path.extension(safe);
    final keep = (180 - ext.length).clamp(1, 180);
    safe = '${safe.substring(0, keep)}$ext';
  }
  return safe;
}
