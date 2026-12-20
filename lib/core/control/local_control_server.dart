import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:synctask/core/logger/app_logger.dart';
import 'package:synctask/data/models/task.dart';
import 'package:synctask/data/repositories/task_repository.dart';
import 'package:synctask/features/clipboard/clipboard_controller.dart';
import 'package:synctask/features/sync/sync_controller.dart';
import 'package:synctask/features/sync/transport/sync_engine.dart';
import 'package:synctask/features/tasks/task_controller.dart';

/// Authenticated localhost-only HTTP/JSON control API for external local AI apps.
///
/// Binds strictly to `127.0.0.1` (never `0.0.0.0`), requires a 256-bit Bearer
/// token on every endpoint except `GET /v1/health`, and writes connection metadata
/// to `<AppSupport>/SyncTask/control_api.json` for zero-config local discovery.
class LocalControlServer extends ChangeNotifier {
  static const int defaultPort = 43885;
  static const int apiVersion = 1;
  static const int maxRequestBodyBytes = 15 * 1024 * 1024; // 15 MB (10 MB img base64)
  static const String prefEnabledKey = 'pref_control_api_enabled';
  static const String prefTokenKey = 'pref_control_api_token';
  static const String prefPortKey = 'pref_control_api_port';

  final TaskRepository _taskRepo;
  final TaskController _taskController;
  final SyncController _syncController;
  final ClipboardController _clipboardController;
  final Directory? _customMetadataDir;

  HttpServer? _server;
  bool _enabled = true;
  int _configuredPort;
  String _token = '';
  String? _metadataFilePath;
  String? _lastError;

  LocalControlServer({
    required TaskRepository taskRepo,
    required TaskController taskController,
    required SyncController syncController,
    required ClipboardController clipboardController,
    int port = defaultPort,
    Directory? metadataDir,
  })  : _taskRepo = taskRepo,
        _taskController = taskController,
        _syncController = syncController,
        _clipboardController = clipboardController,
        _configuredPort = port,
        _customMetadataDir = metadataDir;

  bool get isRunning => _server != null;
  bool get isEnabled => _enabled;
  int? get activePort => _server?.port;
  int get configuredPort => _configuredPort;
  String get host => '127.0.0.1';
  String get token => _token;
  String? get metadataFilePath => _metadataFilePath;
  String? get lastError => _lastError;
  String get baseUrl => 'http://$host:${activePort ?? _configuredPort}';

  static String generateSecureToken() {
    final rng = Random.secure();
    final bytes = List<int>.generate(32, (_) => rng.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  /// Constant-time string comparison to avoid timing leaks on token checks.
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

  Future<void> init({bool autoStart = true}) async {
    final prefs = await SharedPreferences.getInstance();
    _enabled = prefs.getBool(prefEnabledKey) ?? true;
    if (_configuredPort == defaultPort) {
      _configuredPort = prefs.getInt(prefPortKey) ?? defaultPort;
    }
    var storedToken = prefs.getString(prefTokenKey) ?? '';
    if (storedToken.length < 32) {
      storedToken = generateSecureToken();
      await prefs.setString(prefTokenKey, storedToken);
    }
    _token = storedToken;

    if (autoStart && _enabled) {
      await start();
    } else {
      notifyListeners();
    }
  }

  Future<void> setEnabled(bool enabled) async {
    _enabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(prefEnabledKey, enabled);
    if (enabled) {
      await start();
    } else {
      await stop();
    }
    notifyListeners();
  }

  Future<String> regenerateToken() async {
    _token = generateSecureToken();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(prefTokenKey, _token);
    if (_server != null) {
      await _writeMetadataFile();
    }
    AppLogger.info('control_api', 'Rotated local control API bearer token');
    notifyListeners();
    return _token;
  }

  Future<bool> start() async {
    if (_server != null) return true;
    _lastError = null;
    if (_token.isEmpty) {
      _token = generateSecureToken();
    }
    try {
      _server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        _configuredPort,
      );
      _server!.listen(
        _handleRequest,
        onError: (Object err) {
          AppLogger.error('control_api', 'Server stream error', err);
        },
      );
      await _writeMetadataFile();
      AppLogger.info(
        'control_api',
        'Local control API listening on http://$host:${_server!.port}',
      );
      notifyListeners();
      return true;
    } catch (e) {
      _lastError = 'Failed to bind $host:$_configuredPort: $e';
      AppLogger.error('control_api', _lastError!, e);
      notifyListeners();
      return false;
    }
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    if (server != null) {
      try {
        await server.close(force: true);
      } catch (_) {}
    }
    await _removeMetadataFile();
    notifyListeners();
  }

  Future<Directory> _resolveMetadataDir() async {
    if (_customMetadataDir != null) {
      if (!_customMetadataDir.existsSync()) {
        _customMetadataDir.createSync(recursive: true);
      }
      return _customMetadataDir;
    }
    final base = await getApplicationSupportDirectory();
    final dir = Directory(path.join(base.path, 'SyncTask'));
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    return dir;
  }

  Future<void> _writeMetadataFile() async {
    try {
      final dir = await _resolveMetadataDir();
      final file = File(path.join(dir.path, 'control_api.json'));
      final meta = {
        'host': host,
        'port': _server?.port ?? _configuredPort,
        'token': _token,
        'pid': pid,
        'version': apiVersion,
        'updatedAt': DateTime.now().toUtc().toIso8601String(),
      };
      await file.writeAsString(const JsonEncoder.withIndent('  ').convert(meta),
          flush: true);
      _metadataFilePath = file.path;
    } catch (e) {
      AppLogger.warning('control_api', 'Could not write control_api.json: $e');
    }
  }

  Future<void> _removeMetadataFile() async {
    final p = _metadataFilePath;
    if (p == null) return;
    try {
      final file = File(p);
      if (file.existsSync()) await file.delete();
    } catch (_) {}
  }

  bool _isAuthorized(HttpRequest req) {
    final authHeader = req.headers.value(HttpHeaders.authorizationHeader);
    if (authHeader != null && authHeader.toLowerCase().startsWith('bearer ')) {
      final candidate = authHeader.substring(7).trim();
      return _constantTimeEquals(candidate, _token);
    }
    final xToken = req.headers.value('x-synctask-token');
    if (xToken != null && xToken.isNotEmpty) {
      return _constantTimeEquals(xToken.trim(), _token);
    }
    return false;
  }

  Future<void> _sendJson(
    HttpResponse res,
    int statusCode,
    Map<String, dynamic> body,
  ) async {
    res.statusCode = statusCode;
    res.headers.contentType = ContentType.json;
    res.headers.set('Cache-Control', 'no-store');
    res.write(jsonEncode(body));
    await res.close();
  }

  Future<Map<String, dynamic>?> _readJsonBody(HttpRequest req) async {
    final contentLength = req.contentLength;
    if (contentLength > maxRequestBodyBytes) {
      throw const _BodyTooLargeException();
    }
    final chunks = <int>[];
    await for (final chunk in req) {
      chunks.addAll(chunk);
      if (chunks.length > maxRequestBodyBytes) {
        throw const _BodyTooLargeException();
      }
    }
    if (chunks.isEmpty) return <String, dynamic>{};
    final text = utf8.decode(chunks);
    if (text.trim().isEmpty) return <String, dynamic>{};
    final decoded = jsonDecode(text);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Request body must be a JSON object');
    }
    return decoded;
  }

  Future<void> _handleRequest(HttpRequest req) async {
    final res = req.response;
    final method = req.method.toUpperCase();
    final segments = req.uri.pathSegments;

    try {
      // Unauthenticated health probe (zero data exposed)
      if (method == 'GET' &&
          segments.length == 2 &&
          segments[0] == 'v1' &&
          segments[1] == 'health') {
        await _sendJson(res, HttpStatus.ok, {
          'ok': true,
          'service': 'synctask',
          'version': apiVersion,
        });
        return;
      }

      if (segments.isEmpty || segments[0] != 'v1') {
        await _sendJson(res, HttpStatus.notFound, {
          'ok': false,
          'code': 'NOT_FOUND',
          'error': 'Unknown route',
        });
        return;
      }

      if (!_isAuthorized(req)) {
        await _sendJson(res, HttpStatus.unauthorized, {
          'ok': false,
          'code': 'UNAUTHORIZED',
          'error': 'Missing or invalid Bearer token',
        });
        return;
      }

      final route = segments.sublist(1);

      // GET /v1/status
      if (method == 'GET' && route.length == 1 && route[0] == 'status') {
        final all = await _taskRepo.getAll();
        final pending = all.where((t) => !t.completed).length;
        final completed = all.length - pending;
        await _sendJson(res, HttpStatus.ok, {
          'ok': true,
          'data': {
            'deviceId': _syncController.localDeviceId,
            'deviceName': _syncController.localDeviceName,
            'tasks': {
              'total': all.length,
              'pending': pending,
              'completed': completed,
            },
            'sync': {
              'isSyncing': _syncController.isSyncing,
              'connectedPeers': _syncController.connectedDeviceCount,
              'trustedPeers': _syncController.trustedDevices.length,
              'statusMessage': _syncController.statusMessage,
            },
            'clipboard': {
              'enabled': _clipboardController.isEnabled,
              'paused': _clipboardController.isPaused,
              'imagesEnabled': _clipboardController.imagesEnabled,
              'syncCount': _clipboardController.syncCount,
              'lastContentType': _clipboardController.lastContentType,
              'lastSyncedAt':
                  _clipboardController.lastSyncedAt?.toUtc().toIso8601String(),
              'lastError': _clipboardController.lastError,
            },
          },
        });
        return;
      }

      // Tasks routes
      if (route.isNotEmpty && route[0] == 'tasks') {
        await _handleTasksRoute(req, method, route.sublist(1));
        return;
      }

      // GET /v1/conflicts
      if (method == 'GET' && route.length == 1 && route[0] == 'conflicts') {
        final taskId = req.uri.queryParameters['taskId'];
        final conflicts = await _taskRepo.getConflicts(taskId: taskId);
        await _sendJson(res, HttpStatus.ok, {
          'ok': true,
          'data': conflicts
              .map((c) => {
                    'id': c.id,
                    'taskId': c.taskId,
                    'field': c.field,
                    'localValue': c.localValue,
                    'remoteValue': c.remoteValue,
                    'resolvedValue': c.resolvedValue,
                    'createdAt': c.createdAt,
                  })
              .toList(),
        });
        return;
      }

      // GET /v1/devices
      if (method == 'GET' && route.length == 1 && route[0] == 'devices') {
        await _syncController.refreshDevices();
        final devices = _syncController.devices
            .map((d) => {
                  'id': d.id,
                  'name': d.name,
                  'ipAddress': d.ipAddress,
                  'port': d.port,
                  'trusted': d.trusted,
                  'online': _syncController.isDeviceOnline(d),
                  'pairedAt': d.pairedAt.toUtc().toIso8601String(),
                  'lastSeen': d.lastSeen?.toUtc().toIso8601String(),
                })
            .toList();
        await _sendJson(res, HttpStatus.ok, {'ok': true, 'data': devices});
        return;
      }

      // POST /v1/sync
      if (method == 'POST' && route.length == 1 && route[0] == 'sync') {
        final body = await _readJsonBody(req) ?? {};
        final deviceId = body['deviceId'] as String?;
        if (deviceId != null && deviceId.isNotEmpty) {
          final target =
              _syncController.devices.where((d) => d.id == deviceId).firstOrNull;
          if (target == null) {
            await _sendJson(res, HttpStatus.notFound, {
              'ok': false,
              'code': 'DEVICE_NOT_FOUND',
              'error': 'Paired device not found',
            });
            return;
          }
          final result = await _syncController.syncDevice(target);
          await _taskController.refresh();
          await _sendJson(res, HttpStatus.ok, {
            'ok': result.success,
            'data': {
              'deviceId': target.id,
              'changesSent': result.changesSent,
              'changesReceived': result.changesReceived,
              'error': result.error,
            },
          });
          return;
        }
        await _syncController.syncAll();
        await _taskController.refresh();
        await _sendJson(res, HttpStatus.ok, {
          'ok': true,
          'data': {
            'statusMessage': _syncController.statusMessage,
            'connectedPeers': _syncController.connectedDeviceCount,
          },
        });
        return;
      }

      // Clipboard routes
      if (route.isNotEmpty && route[0] == 'clipboard') {
        await _handleClipboardRoute(req, method, route.sublist(1));
        return;
      }

      await _sendJson(res, HttpStatus.notFound, {
        'ok': false,
        'code': 'NOT_FOUND',
        'error': 'Unknown endpoint',
      });
    } on _BodyTooLargeException {
      await _sendJson(res, HttpStatus.requestEntityTooLarge, {
        'ok': false,
        'code': 'PAYLOAD_TOO_LARGE',
        'error': 'Request body exceeds 15 MB limit',
      });
    } on FormatException catch (e) {
      await _sendJson(res, HttpStatus.badRequest, {
        'ok': false,
        'code': 'BAD_REQUEST',
        'error': e.message,
      });
    } catch (e) {
      AppLogger.error('control_api', 'Request failed ($method)', e);
      await _sendJson(res, HttpStatus.internalServerError, {
        'ok': false,
        'code': 'INTERNAL_ERROR',
        'error': 'Internal server error',
      });
    }
  }

  Future<void> _handleTasksRoute(
    HttpRequest req,
    String method,
    List<String> sub,
  ) async {
    final res = req.response;

    // GET /v1/tasks
    if (method == 'GET' && sub.isEmpty) {
      final qp = req.uri.queryParameters;
      final q = qp['q'] ?? '';
      final category = qp['category'];
      final completedStr = qp['completed']?.toLowerCase();
      bool? onlyCompleted;
      if (completedStr == 'true') onlyCompleted = true;
      if (completedStr == 'false') onlyCompleted = false;

      var tasks = await _taskRepo.list(
        includeCompleted: true,
        onlyCompleted: onlyCompleted,
        category: category,
        query: q,
      );

      final priorityStr = qp['priority'];
      if (priorityStr != null) {
        final p = int.tryParse(priorityStr);
        if (p != null) {
          tasks = tasks.where((t) => t.priority == p).toList();
        }
      }

      final limitStr = qp['limit'];
      if (limitStr != null) {
        final limit = int.tryParse(limitStr);
        if (limit != null && limit >= 0 && limit < tasks.length) {
          tasks = tasks.sublist(0, limit);
        }
      }

      await _sendJson(res, HttpStatus.ok, {
        'ok': true,
        'data': tasks.map(_taskToJson).toList(),
      });
      return;
    }

    // POST /v1/tasks
    if (method == 'POST' && sub.isEmpty) {
      final body = await _readJsonBody(req) ?? {};
      final title = (body['title'] as String? ?? '').trim();
      if (title.isEmpty) {
        await _sendJson(res, HttpStatus.badRequest, {
          'ok': false,
          'code': 'VALIDATION_ERROR',
          'error': '"title" is required',
        });
        return;
      }

      final priorityRaw = body['priority'];
      final priority =
          priorityRaw is int ? priorityRaw.clamp(0, 2) : 1;
      final recurrence = _parseRecurrence(body['recurrence'] as String?);
      final dueAt = _parseDueAt(body['dueAt']);

      final created = await _taskRepo.create(
        title: title,
        notes: body['notes'] as String? ?? '',
        dueAt: dueAt,
        priority: priority,
        category: body['category'] as String? ?? '',
        recurrence: recurrence,
      );
      await _taskController.refresh();
      _taskController.onTasksMutated?.call();

      await _sendJson(res, HttpStatus.created, {
        'ok': true,
        'data': _taskToJson(created),
      });
      return;
    }

    if (sub.isEmpty) {
      await _sendJson(res, HttpStatus.methodNotAllowed, {
        'ok': false,
        'code': 'METHOD_NOT_ALLOWED',
        'error': 'Unsupported method for /v1/tasks',
      });
      return;
    }

    final id = sub[0];

    // POST /v1/tasks/:id/complete
    if (method == 'POST' && sub.length == 2 && sub[1] == 'complete') {
      final existing = await _taskRepo.getById(id);
      if (existing == null || existing.deleted) {
        await _sendJson(res, HttpStatus.notFound, {
          'ok': false,
          'code': 'TASK_NOT_FOUND',
          'error': 'Task not found',
        });
        return;
      }
      final body = await _readJsonBody(req) ?? {};
      final Task updated;
      if (body.containsKey('completed') && body['completed'] is bool) {
        final desired = body['completed'] as bool;
        if (desired == existing.completed) {
          updated = existing;
        } else {
          updated = await _taskRepo.toggleComplete(existing);
        }
      } else {
        updated = await _taskRepo.toggleComplete(existing);
      }
      await _taskController.refresh();
      _taskController.onTasksMutated?.call();
      await _sendJson(res, HttpStatus.ok, {
        'ok': true,
        'data': _taskToJson(updated),
      });
      return;
    }

    if (sub.length != 1) {
      await _sendJson(res, HttpStatus.notFound, {
        'ok': false,
        'code': 'NOT_FOUND',
        'error': 'Unknown tasks endpoint',
      });
      return;
    }

    // GET /v1/tasks/:id
    if (method == 'GET') {
      final task = await _taskRepo.getById(id);
      if (task == null || task.deleted) {
        await _sendJson(res, HttpStatus.notFound, {
          'ok': false,
          'code': 'TASK_NOT_FOUND',
          'error': 'Task not found',
        });
        return;
      }
      await _sendJson(res, HttpStatus.ok, {
        'ok': true,
        'data': _taskToJson(task),
      });
      return;
    }

    // PATCH /v1/tasks/:id
    if (method == 'PATCH' || method == 'PUT') {
      final existing = await _taskRepo.getById(id);
      if (existing == null || existing.deleted) {
        await _sendJson(res, HttpStatus.notFound, {
          'ok': false,
          'code': 'TASK_NOT_FOUND',
          'error': 'Task not found',
        });
        return;
      }
      final body = await _readJsonBody(req) ?? {};
      final nextTitle = body.containsKey('title')
          ? (body['title'] as String? ?? '').trim()
          : existing.title;
      if (nextTitle.isEmpty) {
        await _sendJson(res, HttpStatus.badRequest, {
          'ok': false,
          'code': 'VALIDATION_ERROR',
          'error': '"title" cannot be empty',
        });
        return;
      }
      final nextPriority = body.containsKey('priority') && body['priority'] is int
          ? (body['priority'] as int).clamp(0, 2)
          : existing.priority;
      final nextRecurrence = body.containsKey('recurrence')
          ? _parseRecurrence(body['recurrence'] as String?)
          : existing.recurrence;
      final clearDue = body.containsKey('dueAt') && body['dueAt'] == null;
      final nextDue = body.containsKey('dueAt') && !clearDue
          ? _parseDueAt(body['dueAt'])
          : existing.dueAt;

      final updated = await _taskRepo.update(
        existing.copyWith(
          title: nextTitle,
          notes: body.containsKey('notes')
              ? (body['notes'] as String? ?? '')
              : existing.notes,
          dueAt: nextDue,
          clearDueAt: clearDue,
          priority: nextPriority,
          category: body.containsKey('category')
              ? (body['category'] as String? ?? '').trim()
              : existing.category,
          completed: body.containsKey('completed') && body['completed'] is bool
              ? body['completed'] as bool
              : existing.completed,
          recurrence: nextRecurrence,
        ),
      );
      await _taskController.refresh();
      _taskController.onTasksMutated?.call();
      await _sendJson(res, HttpStatus.ok, {
        'ok': true,
        'data': _taskToJson(updated),
      });
      return;
    }

    // DELETE /v1/tasks/:id
    if (method == 'DELETE') {
      final existing = await _taskRepo.getById(id);
      if (existing == null || existing.deleted) {
        await _sendJson(res, HttpStatus.notFound, {
          'ok': false,
          'code': 'TASK_NOT_FOUND',
          'error': 'Task not found',
        });
        return;
      }
      await _taskRepo.delete(id);
      await _taskController.refresh();
      _taskController.onTasksMutated?.call();
      await _sendJson(res, HttpStatus.ok, {
        'ok': true,
        'data': {'id': id, 'deleted': true},
      });
      return;
    }

    await _sendJson(res, HttpStatus.methodNotAllowed, {
      'ok': false,
      'code': 'METHOD_NOT_ALLOWED',
      'error': 'Unsupported method for /v1/tasks/:id',
    });
  }

  Future<void> _handleClipboardRoute(
    HttpRequest req,
    String method,
    List<String> sub,
  ) async {
    final res = req.response;

    // GET /v1/clipboard
    if (method == 'GET' && sub.isEmpty) {
      final meta = {
        'enabled': _clipboardController.isEnabled,
        'paused': _clipboardController.isPaused,
        'imagesEnabled': _clipboardController.imagesEnabled,
        'syncCount': _clipboardController.syncCount,
        'lastContentType': _clipboardController.lastContentType,
        'lastError': _clipboardController.lastError,
      };
      final image = await _clipboardController.clipboardService.readImage();
      if (image != null && image.bytes.isNotEmpty) {
        await _sendJson(res, HttpStatus.ok, {
          'ok': true,
          'data': {
            ...meta,
            'type': 'image',
            'mimeType': image.mimeType,
            'byteSize': image.bytes.length,
            'hash': sha256.convert(image.bytes).toString(),
            'dataBase64': base64Encode(image.bytes),
          },
        });
        return;
      }
      final text = await _clipboardController.clipboardService.readText();
      if (text != null && text.isNotEmpty) {
        await _sendJson(res, HttpStatus.ok, {
          'ok': true,
          'data': {
            ...meta,
            'type': 'text',
            'text': text,
          },
        });
        return;
      }
      await _sendJson(res, HttpStatus.ok, {
        'ok': true,
        'data': {...meta, 'type': 'empty'},
      });
      return;
    }

    // POST /v1/clipboard/text
    if (method == 'POST' && sub.length == 1 && sub[0] == 'text') {
      final body = await _readJsonBody(req) ?? {};
      final text = body['text'] as String?;
      if (text == null || text.isEmpty) {
        await _sendJson(res, HttpStatus.badRequest, {
          'ok': false,
          'code': 'VALIDATION_ERROR',
          'error': '"text" is required',
        });
        return;
      }
      await _clipboardController.clipboardService.writeText(text);
      final shouldBroadcast = body['broadcast'] != false;
      var delivered = 0;
      if (shouldBroadcast) {
        final hash = sha256.convert(utf8.encode(text)).toString();
        delivered =
            await _syncController.engine.broadcastClipboardText(text, hash);
      }
      await _sendJson(res, HttpStatus.ok, {
        'ok': true,
        'data': {
          'written': true,
          'broadcast': shouldBroadcast,
          'deliveredPeers': delivered,
        },
      });
      return;
    }

    // POST /v1/clipboard/image
    if (method == 'POST' && sub.length == 1 && sub[0] == 'image') {
      final body = await _readJsonBody(req) ?? {};
      final dataBase64 = body['dataBase64'] as String?;
      final mimeType = (body['mimeType'] as String?) ?? 'image/png';
      if (dataBase64 == null || dataBase64.isEmpty) {
        await _sendJson(res, HttpStatus.badRequest, {
          'ok': false,
          'code': 'VALIDATION_ERROR',
          'error': '"dataBase64" is required',
        });
        return;
      }
      final bytes = Uint8List.fromList(base64Decode(dataBase64));
      if (bytes.isEmpty || bytes.length > SyncEngine.maxClipboardImageBytes) {
        await _sendJson(res, HttpStatus.badRequest, {
          'ok': false,
          'code': 'INVALID_IMAGE_SIZE',
          'error': 'Image must be between 1 byte and 10 MB',
        });
        return;
      }
      await _clipboardController.clipboardService
          .writeImage(bytes, mimeType: mimeType);
      final shouldBroadcast = body['broadcast'] != false;
      var delivered = 0;
      if (shouldBroadcast) {
        final hash = sha256.convert(bytes).toString();
        delivered = await _syncController.engine
            .broadcastClipboardImage(bytes, mimeType, hash);
      }
      await _sendJson(res, HttpStatus.ok, {
        'ok': true,
        'data': {
          'written': true,
          'byteSize': bytes.length,
          'mimeType': mimeType,
          'broadcast': shouldBroadcast,
          'deliveredPeers': delivered,
        },
      });
      return;
    }

    // POST /v1/clipboard/send
    if (method == 'POST' && sub.length == 1 && sub[0] == 'send') {
      final ok = await _clipboardController.sendCurrentClipboardNow();
      await _sendJson(res, HttpStatus.ok, {
        'ok': ok,
        'data': {
          'contentType': _clipboardController.lastContentType,
          'error': _clipboardController.lastError,
        },
      });
      return;
    }

    // PATCH /v1/clipboard/settings
    if ((method == 'PATCH' || method == 'PUT') &&
        sub.length == 1 &&
        sub[0] == 'settings') {
      final body = await _readJsonBody(req) ?? {};
      if (body.containsKey('enabled') && body['enabled'] is bool) {
        await _clipboardController.setEnabled(body['enabled'] as bool);
      }
      if (body.containsKey('paused') && body['paused'] is bool) {
        await _clipboardController.setPaused(body['paused'] as bool);
      }
      if (body.containsKey('imagesEnabled') && body['imagesEnabled'] is bool) {
        await _clipboardController
            .setImagesEnabled(body['imagesEnabled'] as bool);
      }
      await _sendJson(res, HttpStatus.ok, {
        'ok': true,
        'data': {
          'enabled': _clipboardController.isEnabled,
          'paused': _clipboardController.isPaused,
          'imagesEnabled': _clipboardController.imagesEnabled,
        },
      });
      return;
    }

    await _sendJson(res, HttpStatus.notFound, {
      'ok': false,
      'code': 'NOT_FOUND',
      'error': 'Unknown clipboard endpoint',
    });
  }

  Map<String, dynamic> _taskToJson(Task t) => {
        'id': t.id,
        'title': t.title,
        'notes': t.notes,
        'dueAt': t.dueAt,
        'priority': t.priority,
        'category': t.category,
        'completed': t.completed,
        'recurrence': t.recurrence.name,
        'createdAt': t.createdAt,
        'updatedAt': t.updatedAt,
        'revision': t.revision,
        'deviceId': t.deviceId,
      };

  Recurrence _parseRecurrence(String? raw) {
    if (raw == null || raw.isEmpty) return Recurrence.none;
    switch (raw.toLowerCase()) {
      case 'daily':
        return Recurrence.daily;
      case 'weekly':
        return Recurrence.weekly;
      default:
        return Recurrence.none;
    }
  }

  int? _parseDueAt(Object? raw) {
    if (raw == null) return null;
    if (raw is int) return raw;
    if (raw is String && raw.trim().isNotEmpty) {
      final dt = DateTime.tryParse(raw.trim());
      if (dt != null) return dt.toUtc().millisecondsSinceEpoch;
      return int.tryParse(raw.trim());
    }
    return null;
  }

  @override
  void dispose() {
    unawaited(stop());
    super.dispose();
  }
}

class _BodyTooLargeException implements Exception {
  const _BodyTooLargeException();
}
