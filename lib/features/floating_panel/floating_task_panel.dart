import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:synctask/data/models/task.dart';
import 'package:synctask/features/clipboard/clipboard_controller.dart';
import 'package:synctask/features/sync/sync_controller.dart';
import 'package:synctask/features/tasks/task_controller.dart';

import '../../platform/window_service.dart';
import '../settings/settings_controller.dart';

enum _PanelFilter { pending, all, done }

class FloatingTaskPanel extends StatefulWidget {
  final VoidCallback? onClose;
  final VoidCallback? onExpand;
  final double? width;
  final double? height;

  const FloatingTaskPanel({
    super.key,
    this.onClose,
    this.onExpand,
    this.width,
    this.height,
  });

  @override
  State<FloatingTaskPanel> createState() => _FloatingTaskPanelState();
}

class _FloatingTaskPanelState extends State<FloatingTaskPanel> {
  final TextEditingController _inputController = TextEditingController();
  final FocusNode _focusNode = FocusNode();
  int _selectedPriority = 1; // Normal
  _PanelFilter _filter = _PanelFilter.pending;

  @override
  void dispose() {
    _inputController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  Future<void> _submitTask() async {
    final title = _inputController.text.trim();
    if (title.isEmpty) return;

    final controller = context.read<TaskController>();
    await controller.create(
      title: title,
      priority: _selectedPriority,
    );

    _inputController.clear();
    _focusNode.requestFocus();
  }

  Future<void> _sendClipboard(BuildContext context) async {
    final clipCtrl = context.read<ClipboardController?>();
    if (clipCtrl == null) return;
    if (!clipCtrl.isEnabled || clipCtrl.isPaused) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Enable Universal Clipboard in Settings first'),
          duration: Duration(seconds: 2),
        ),
      );
      return;
    }
    final ok = await clipCtrl.sendCurrentClipboardNow();
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            ok
                ? 'Clipboard (${clipCtrl.lastContentType ?? "item"}) sent!'
                : (clipCtrl.lastError ?? 'Could not send clipboard'),
          ),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final taskController = context.watch<TaskController>();
    final syncController = context.watch<SyncController>();
    final settings = context.watch<SettingsController?>();
    ClipboardController? clipController;
    try {
      clipController = context.watch<ClipboardController?>();
    } catch (_) {
      clipController = null;
    }

    final allTasks = taskController.tasks;
    final pendingCount = allTasks.where((t) => !t.completed).length;
    final doneCount = allTasks.where((t) => t.completed).length;

    final filteredTasks = switch (_filter) {
      _PanelFilter.pending => allTasks.where((t) => !t.completed).toList(),
      _PanelFilter.done => allTasks.where((t) => t.completed).toList(),
      _PanelFilter.all => allTasks,
    };

    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final isConnected = syncController.hasConnectedDevice;

    return Material(
      color: Colors.transparent,
      child: Container(
        width: widget.width ?? double.infinity,
        height: widget.height ?? double.infinity,
        decoration: BoxDecoration(
          color: theme.colorScheme.surface,
          borderRadius: BorderRadius.circular(18),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: isDark ? 0.45 : 0.2),
              blurRadius: 22,
              offset: const Offset(0, 10),
            ),
          ],
          border: Border.all(
            color: theme.colorScheme.outlineVariant.withValues(alpha: 0.65),
            width: 1,
          ),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(18),
          child: Column(
            children: [
              // Draggable Header
              GestureDetector(
                onPanStart: (_) {
                  if (Platform.isWindows) {
                    PlatformWindowService.startDragging();
                  }
                },
                child: Container(
                  padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.7),
                    border: Border(
                      bottom: BorderSide(
                        color: theme.colorScheme.outlineVariant.withValues(alpha: 0.4),
                      ),
                    ),
                  ),
                  child: Row(
                    children: [
                      ClipOval(
                        child: Image.asset(
                          'assets/logo_ai.png',
                          width: 24,
                          height: 24,
                          fit: BoxFit.cover,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        'SyncTask',
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.2,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: const Color(0xFF185ABD).withValues(alpha: isDark ? 0.28 : 0.12),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          '$pendingCount',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                            color: isDark ? const Color(0xFF60A5FA) : const Color(0xFF185ABD),
                          ),
                        ),
                      ),
                      const Spacer(),
                      // Sync button
                      if (syncController.isSyncing)
                        const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 10),
                          child: SizedBox(
                            width: 15,
                            height: 15,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        )
                      else
                        IconButton(
                          icon: const Icon(Icons.sync_rounded, size: 18),
                          tooltip: 'Sync devices',
                          visualDensity: VisualDensity.compact,
                          onPressed: () async {
                            await syncController.syncAll();
                            if (context.mounted) {
                              taskController.refresh();
                            }
                          },
                        ),
                      // Quick Clipboard Send button
                      if (clipController != null)
                        IconButton(
                          icon: Icon(
                            Icons.content_paste_go_outlined,
                            size: 17,
                            color: clipController.isEnabled && !clipController.isPaused
                                ? theme.colorScheme.primary
                                : theme.colorScheme.outline,
                          ),
                          tooltip: 'Send clipboard (text / image)',
                          visualDensity: VisualDensity.compact,
                          onPressed: () => _sendClipboard(context),
                        ),
                      // Pin on top toggle
                      if (settings != null && Platform.isWindows)
                        IconButton(
                          icon: Icon(
                            settings.isAlwaysOnTop
                                ? Icons.push_pin_rounded
                                : Icons.push_pin_outlined,
                            size: 16,
                            color: settings.isAlwaysOnTop
                                ? theme.colorScheme.primary
                                : null,
                          ),
                          tooltip: settings.isAlwaysOnTop
                              ? 'Pinned on top'
                              : 'Pin on top',
                          visualDensity: VisualDensity.compact,
                          onPressed: () =>
                              settings.setAlwaysOnTop(!settings.isAlwaysOnTop),
                        ),
                      // Expand button
                      if (widget.onExpand != null)
                        IconButton(
                          icon: const Icon(Icons.open_in_full_rounded, size: 16),
                          tooltip: 'Open full app',
                          visualDensity: VisualDensity.compact,
                          onPressed: widget.onExpand,
                        ),
                      // Options Menu
                      PopupMenuButton<String>(
                        tooltip: 'Options',
                        icon: const Icon(Icons.more_vert_rounded, size: 18),
                        padding: EdgeInsets.zero,
                        onSelected: (val) async {
                          if (val == 'open_app') {
                            if (widget.onExpand != null) {
                              widget.onExpand!();
                            } else if (Platform.isWindows) {
                              PlatformWindowService.setWindowMode(AppWindowMode.normal);
                            }
                          } else if (val == 'sync_now') {
                            await syncController.syncAll();
                            if (context.mounted) taskController.refresh();
                          } else if (val == 'send_clip') {
                            if (context.mounted) await _sendClipboard(context);
                          } else if (val == 'toggle_pin' && settings != null) {
                            await settings.setAlwaysOnTop(!settings.isAlwaysOnTop);
                          } else if (val == 'close_bubble') {
                            if (Platform.isWindows) {
                              PlatformWindowService.setWindowMode(AppWindowMode.normal);
                            } else {
                              settings?.setFloatingBubbleEnabled(false);
                              widget.onClose?.call();
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text('Floating bubble hidden. Re-enable anytime in Settings.'),
                                  duration: Duration(seconds: 3),
                                ),
                              );
                            }
                          } else if (val == 'exit_app') {
                            PlatformWindowService.exitApp();
                          }
                        },
                        itemBuilder: (ctx) => [
                          const PopupMenuItem(
                            value: 'open_app',
                            child: Row(
                              children: [
                                Icon(Icons.open_in_full_rounded, size: 18),
                                SizedBox(width: 8),
                                Text('Open Full App'),
                              ],
                            ),
                          ),
                          const PopupMenuItem(
                            value: 'sync_now',
                            child: Row(
                              children: [
                                Icon(Icons.sync_rounded, size: 18),
                                SizedBox(width: 8),
                                Text('Sync Devices'),
                              ],
                            ),
                          ),
                          if (clipController != null)
                            const PopupMenuItem(
                              value: 'send_clip',
                              child: Row(
                                children: [
                                  Icon(Icons.content_paste_go_outlined, size: 18),
                                  SizedBox(width: 8),
                                  Text('Send Clipboard Now'),
                                ],
                              ),
                            ),
                          if (settings != null && Platform.isWindows)
                            PopupMenuItem(
                              value: 'toggle_pin',
                              child: Row(
                                children: [
                                  Icon(
                                    settings.isAlwaysOnTop
                                        ? Icons.push_pin_rounded
                                        : Icons.push_pin_outlined,
                                    size: 18,
                                  ),
                                  const SizedBox(width: 8),
                                  Text(settings.isAlwaysOnTop
                                      ? 'Unpin Window'
                                      : 'Pin Always on Top'),
                                ],
                              ),
                            ),
                          const PopupMenuDivider(),
                          const PopupMenuItem(
                            value: 'close_bubble',
                            child: Row(
                              children: [
                                Icon(Icons.visibility_off_outlined, size: 18, color: Colors.orange),
                                SizedBox(width: 8),
                                Text('Hide Floating Bubble'),
                              ],
                            ),
                          ),
                          if (Platform.isWindows)
                            const PopupMenuItem(
                              value: 'exit_app',
                              child: Row(
                                children: [
                                  Icon(Icons.power_settings_new_rounded, size: 18, color: Colors.redAccent),
                                  SizedBox(width: 8),
                                  Text('Exit SyncTask', style: TextStyle(color: Colors.redAccent)),
                                ],
                              ),
                            ),
                        ],
                      ),
                      if (widget.onClose != null)
                        IconButton(
                          icon: const Icon(Icons.close_rounded, size: 18),
                          tooltip: 'Collapse to bubble',
                          visualDensity: VisualDensity.compact,
                          onPressed: widget.onClose,
                        ),
                    ],
                  ),
                ),
              ),

              // Quick Input Box
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 10, 10, 6),
                child: Container(
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.45),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
                    ),
                  ),
                  child: Row(
                    children: [
                      PopupMenuButton<int>(
                        tooltip: 'Priority',
                        initialValue: _selectedPriority,
                        onSelected: (p) => setState(() => _selectedPriority = p),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                          child: Icon(
                            Icons.flag_rounded,
                            size: 18,
                            color: _priorityColor(_selectedPriority),
                          ),
                        ),
                        itemBuilder: (ctx) => const [
                          PopupMenuItem(value: 2, child: Text('High Priority (Red)')),
                          PopupMenuItem(value: 1, child: Text('Normal Priority (Amber)')),
                          PopupMenuItem(value: 0, child: Text('Low Priority (Green)')),
                        ],
                      ),
                      Expanded(
                        child: TextField(
                          controller: _inputController,
                          focusNode: _focusNode,
                          textInputAction: TextInputAction.done,
                          onSubmitted: (_) => _submitTask(),
                          style: const TextStyle(fontSize: 13.5),
                          decoration: const InputDecoration(
                            hintText: 'Add quick task...',
                            isDense: true,
                            contentPadding: EdgeInsets.symmetric(horizontal: 4, vertical: 10),
                            border: InputBorder.none,
                          ),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(
                          Icons.add_circle_rounded,
                          color: Color(0xFF185ABD),
                          size: 24,
                        ),
                        tooltip: 'Add task',
                        visualDensity: VisualDensity.compact,
                        onPressed: _submitTask,
                      ),
                    ],
                  ),
                ),
              ),

              // Filter chips row
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                child: Row(
                  children: [
                    _buildFilterChip(
                      label: 'Pending ($pendingCount)',
                      selected: _filter == _PanelFilter.pending,
                      onTap: () => setState(() => _filter = _PanelFilter.pending),
                      theme: theme,
                    ),
                    const SizedBox(width: 6),
                    _buildFilterChip(
                      label: 'All (${allTasks.length})',
                      selected: _filter == _PanelFilter.all,
                      onTap: () => setState(() => _filter = _PanelFilter.all),
                      theme: theme,
                    ),
                    const SizedBox(width: 6),
                    _buildFilterChip(
                      label: 'Done ($doneCount)',
                      selected: _filter == _PanelFilter.done,
                      onTap: () => setState(() => _filter = _PanelFilter.done),
                      theme: theme,
                    ),
                  ],
                ),
              ),
              const Divider(height: 6),

              // Task Checklist
              Expanded(
                child: filteredTasks.isEmpty
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              _filter == _PanelFilter.pending
                                  ? Icons.check_circle_outline_rounded
                                  : Icons.inbox_outlined,
                              size: 36,
                              color: theme.colorScheme.outline.withValues(alpha: 0.6),
                            ),
                            const SizedBox(height: 8),
                            Text(
                              _filter == _PanelFilter.pending
                                  ? 'All caught up!'
                                  : (_filter == _PanelFilter.done
                                      ? 'No completed tasks yet'
                                      : 'No tasks yet'),
                              style: TextStyle(
                                color: theme.colorScheme.outline,
                                fontSize: 13,
                              ),
                            ),
                          ],
                        ),
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 6),
                        itemCount: filteredTasks.length,
                        itemBuilder: (context, index) {
                          final task = filteredTasks[index];
                          return _buildTaskRow(context, taskController, task, theme);
                        },
                      ),
              ),

              // Status Footer
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.45),
                  border: Border(
                    top: BorderSide(
                      color: theme.colorScheme.outlineVariant.withValues(alpha: 0.4),
                    ),
                  ),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: isConnected
                            ? const Color(0xFF22C55E)
                            : theme.colorScheme.outline,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        syncController.isSyncing
                            ? 'Syncing devices...'
                            : (isConnected
                                ? 'Connected to ${syncController.connectedDeviceName ?? "peer"}'
                                : 'Offline • Local SQLite'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    if (clipController != null && clipController.isEnabled)
                      Icon(
                        clipController.isPaused
                            ? Icons.content_paste_off_outlined
                            : Icons.content_paste_go_outlined,
                        size: 13,
                        color: clipController.isPaused
                            ? theme.colorScheme.outline
                            : theme.colorScheme.primary,
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFilterChip({
    required String label,
    required bool selected,
    required VoidCallback onTap,
    required ThemeData theme,
  }) {
    return ChoiceChip(
      label: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: selected ? FontWeight.w700 : FontWeight.normal,
        ),
      ),
      selected: selected,
      showCheckmark: false,
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 0),
      selectedColor: theme.colorScheme.primaryContainer,
      side: BorderSide(
        color: selected
            ? theme.colorScheme.primary.withValues(alpha: 0.6)
            : theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
      ),
      onSelected: (_) => onTap(),
    );
  }

  Widget _buildTaskRow(
    BuildContext context,
    TaskController controller,
    Task task,
    ThemeData theme,
  ) {
    final overdue = !task.completed && task.dueAt != null && _isOverdue(task.dueAt!);
    final pColor = _priorityColor(task.priority);

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 2),
      decoration: BoxDecoration(
        color: task.completed
            ? Colors.transparent
            : theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.28),
        borderRadius: BorderRadius.circular(10),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () => controller.toggleComplete(task),
        child: Row(
          children: [
            // Priority accent bar
            Container(
              width: 3.5,
              height: 36,
              decoration: BoxDecoration(
                color: task.completed ? pColor.withValues(alpha: 0.3) : pColor,
                borderRadius: const BorderRadius.horizontal(left: Radius.circular(10)),
              ),
            ),
            Checkbox(
              value: task.completed,
              visualDensity: VisualDensity.compact,
              onChanged: (_) => controller.toggleComplete(task),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    task.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: task.completed ? FontWeight.normal : FontWeight.w500,
                      decoration: task.completed ? TextDecoration.lineThrough : null,
                      color: task.completed ? theme.colorScheme.outline : null,
                    ),
                  ),
                  if (task.category.isNotEmpty || task.dueAt != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Row(
                        children: [
                          if (task.category.isNotEmpty) ...[
                            Text(
                              task.category,
                              style: TextStyle(
                                fontSize: 10,
                                color: theme.colorScheme.primary.withValues(alpha: 0.8),
                              ),
                            ),
                            if (task.dueAt != null)
                              Text(
                                ' • ',
                                style: TextStyle(fontSize: 10, color: theme.colorScheme.outline),
                              ),
                          ],
                          if (task.dueAt != null)
                            Text(
                              _formatDueDate(task.dueAt!),
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: overdue ? FontWeight.bold : FontWeight.normal,
                                color: overdue ? Colors.redAccent : theme.colorScheme.outline,
                              ),
                            ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
            IconButton(
              icon: Icon(
                Icons.delete_outline_rounded,
                size: 16,
                color: theme.colorScheme.outline,
              ),
              visualDensity: VisualDensity.compact,
              tooltip: 'Delete task',
              onPressed: () async {
                final deleted = task;
                await controller.remove(task);
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text('Deleted "${deleted.title}"'),
                      duration: const Duration(seconds: 3),
                      action: SnackBarAction(
                        label: 'Undo',
                        onPressed: () => controller.create(
                          title: deleted.title,
                          notes: deleted.notes,
                          dueAt: deleted.dueAt,
                          priority: deleted.priority,
                          category: deleted.category,
                          recurrence: deleted.recurrence,
                        ),
                      ),
                    ),
                  );
                }
              },
            ),
          ],
        ),
      ),
    );
  }

  Color _priorityColor(int priority) {
    switch (priority) {
      case 2:
        return const Color(0xFFEF4444);
      case 1:
        return const Color(0xFFF59E0B);
      case 0:
      default:
        return const Color(0xFF22C55E);
    }
  }

  String _formatDueDate(int dueMs) {
    final date = DateTime.fromMillisecondsSinceEpoch(dueMs);
    final now = DateTime.now();
    if (date.year == now.year && date.month == now.month && date.day == now.day) {
      return 'Today';
    }
    return '${date.month}/${date.day}';
  }

  bool _isOverdue(int dueMs) {
    return dueMs < DateTime.now().millisecondsSinceEpoch;
  }
}
