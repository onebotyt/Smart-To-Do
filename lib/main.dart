import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'app/app.dart';
import 'core/control/local_control_server.dart';
import 'core/logger/app_logger.dart';
import 'data/database/app_database.dart';
import 'data/repositories/device_repository.dart';
import 'data/repositories/task_repository.dart';
import 'features/clipboard/clipboard_controller.dart';
import 'features/media_transfer/media_transfer_controller.dart';
import 'features/settings/settings_controller.dart';
import 'features/sync/sync_controller.dart';
import 'features/tasks/task_controller.dart';
import 'platform/native_media_service.dart';
import 'platform/window_service.dart';

Future<void> main([List<String> args = const []]) async {
  WidgetsFlutterBinding.ensureInitialized();
  await AppLogger.init();

  if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }

  PlatformWindowService.init();

  final isBubbleArg =
      args.contains('--floating-bubble') || args.contains('--bubble');
  if (isBubbleArg) {
    PlatformWindowService.currentMode.value = AppWindowMode.bubble;
  }

  final db = await AppDatabase.open();
  final deviceId = await AppDatabase.deviceId(db);
  final repo = TaskRepository(db, deviceId);
  final deviceRepo = DeviceRepository(db);
  final syncController = SyncController(taskRepo: repo, deviceRepo: deviceRepo);
  await syncController.init();
  final clipboardController =
      ClipboardController(syncEngine: syncController.engine);
  await clipboardController.init();
  syncController.onPeerReachable = () {
    clipboardController.retryPendingClipboard();
  };
  final mediaController =
      MediaTransferController(syncEngine: syncController.engine);
  final settings = await SettingsController.load();

  final taskController = TaskController(
    repo,
    settings,
    null,
    () {
      syncController.triggerAutoSync();
    },
  )..refresh();

  final controlServer = LocalControlServer(
    taskRepo: repo,
    taskController: taskController,
    syncController: syncController,
    clipboardController: clipboardController,
  );
  await controlServer.init();

  syncController.engine.onTasksReceived = () {
    taskController.refresh();
  };

  syncController.engine.onRemoteTasksApplied = (tasks) {
    for (final t in tasks) {
      if (t.deleted) continue;
      if (Platform.isWindows) {
        if (t.completed) {
          NativeMediaService.notifyMediaReceived(
            title: 'SyncTask: Task Completed',
            message: '"${t.title}" was marked complete',
          );
        } else {
          NativeMediaService.notifyMediaReceived(
            title: 'SyncTask: New Task from Phone',
            message: t.title,
          );
        }
      }
    }
  };

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: settings),
        ChangeNotifierProvider.value(value: taskController),
        ChangeNotifierProvider.value(value: syncController),
        ChangeNotifierProvider.value(value: clipboardController),
        ChangeNotifierProvider.value(value: mediaController),
        ChangeNotifierProvider.value(value: controlServer),
      ],
      child: const SyncTaskApp(),
    ),
  );
}
