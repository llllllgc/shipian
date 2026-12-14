import 'dart:io' show Platform;
import '../core/smart_culling.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import '../user_settings.dart';
import 'palette.dart';

class UserSettingsScope extends InheritedNotifier<UserSettingsController> {
  const UserSettingsScope({
    super.key,
    required UserSettingsController? controller,
    required super.child,
  }) : super(notifier: controller);

  static UserSettingsController? controllerOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<UserSettingsScope>()?.notifier;
  static UserPreferences valuesOf(BuildContext context) =>
      controllerOf(context)?.value ?? const UserPreferences();
}

class OpenSettingsIntent extends Intent {
  const OpenSettingsIntent();
}

Future<void> showUserSettings(
  BuildContext context,
  UserSettingsController controller, {
  bool firstRun = false,
}) => showDialog<void>(
  context: context,
  barrierDismissible: !firstRun,
  builder: (_) => _SettingsDialog(controller: controller, firstRun: firstRun),
);

class _SettingsDialog extends StatefulWidget {
  const _SettingsDialog({required this.controller, required this.firstRun});
  final UserSettingsController controller;
  final bool firstRun;
  @override
  State<_SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<_SettingsDialog> {
  late final draft = widget.controller.value.toJson();
  bool screening = false;
  bool saving = false;
  String? error;

  Future<void> save({bool defaults = false}) async {
    setState(() {
      saving = true;
      error = null;
    });
    try {
      await widget.controller.save(
        defaults ? const UserPreferences() : UserPreferences.fromJson(draft),
      );
      if (mounted) Navigator.pop(context);
    } catch (_) {
      if (mounted) setState(() => error = '设置未能保存，请检查本机应用数据目录是否可写后重试。');
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Widget option(String key, String title, String description) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                description,
                style: TextStyle(
                  fontSize: 12,
                  color: context.palette.muted,
                  height: 1.4,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 16),
        CupertinoSwitch(
          key: ValueKey(key),
          value: draft[key] as bool,
          activeTrackColor: context.palette.control,
          thumbColor: context.palette.isDark
              ? context.palette.background
              : Colors.white,
          inactiveThumbColor: Colors.white,
          onChanged: saving
              ? null
              : (value) => setState(() => draft[key] = value),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !saving && !widget.firstRun,
    child: AlertDialog(
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(widget.firstRun ? '按你的习惯使用拾片' : '设置'),
          if (Platform.isMacOS) ...[
            const SizedBox(height: 16),
            CupertinoSlidingSegmentedControl<bool>(
              groupValue: screening,
              children: const {false: Text('通用'), true: Text('智能初筛')},
              onValueChanged: (value) {
                if (!saving && value != null) setState(() => screening = value);
              },
            ),
          ],
        ],
      ),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (screening) ...[
                const Text(
                  '选择需要提醒的情况。关闭的项目不会列入待复核，保存后会立即更新本次结果。',
                  style: TextStyle(fontSize: 13, height: 1.5),
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    const Expanded(
                      child: Text(
                        '检测灵敏度',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    CupertinoSlidingSegmentedControl<String>(
                      groupValue: draft['screeningLevel'] as String,
                      children: {
                        for (final level in Sensitivity.values)
                          level.name: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            child: Text(level.label),
                          ),
                      },
                      onValueChanged: (value) {
                        if (!saving && value != null) {
                          setState(() => draft['screeningLevel'] = value);
                        }
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                const Divider(),
                for (final issue in ScreeningIssue.values)
                  option(issue.key, issue.label, issue.description),
                const Divider(),
                const SizedBox(height: 10),
                Text(
                  ScreeningIssue.values.every(
                        (issue) => draft[issue.key] == false,
                      )
                      ? '所有提醒已关闭，初筛仅对相似照片分组。'
                      : '保守模式只提示明显异常。严格模式会提示更多照片。初筛不会修改手动标记。',
                  style: TextStyle(fontSize: 12, color: context.palette.muted),
                ),
              ] else ...[
                if (widget.firstRun)
                  Padding(
                    padding: EdgeInsets.only(bottom: 10),
                    child: Text(
                      '选好常用的操作方式，之后可在侧栏“设置”中随时修改。',
                      style: TextStyle(
                        fontSize: 13,
                        color: context.palette.muted,
                      ),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.only(bottom: 12, top: 4),
                  child: Row(
                    children: [
                      const Expanded(
                        child: Text(
                          '外观',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      CupertinoSlidingSegmentedControl<String>(
                        groupValue: draft['themeMode'] as String,
                        thumbColor: context.palette.isDark
                            ? const Color(0xFF606064)
                            : Colors.white,
                        backgroundColor: context.palette.sidebar,
                        children: const {
                          'system': Padding(
                            padding: EdgeInsets.symmetric(horizontal: 8),
                            child: Text('跟随系统'),
                          ),
                          'light': Text('浅色'),
                          'dark': Text('深色'),
                        },
                        onValueChanged: (mode) {
                          if (!saving && mode != null) {
                            setState(() => draft['themeMode'] = mode);
                          }
                        },
                      ),
                    ],
                  ),
                ),
                const Divider(),
                option('autoAdvance', '标记后自动前进', '选片和大图中标记后，进入下一张未决定的照片。'),
                option('preloadAdjacent', '预读相邻照片', '提前准备前后各一张照片，让连续翻片更顺畅。'),
                option('keepDetailCache', '短暂保留原图细节', '最多保留十秒以减少重复载入，会使用额外内存。'),
                option('syncComparison', '对比时同步缩放', '两张照片一起缩放和拖动，关闭后可分别查看。'),
                option('showHints', '显示照片操作提示', '鼠标移到照片上时，提示按住空格查看原图细节。'),
                option(
                  'openSelectedFolder',
                  '整理后打开已选 RAW',
                  '本次整理成功完成后，打开已选 RAW 文件夹。',
                ),
              ],
              if (widget.controller.loadError != null)
                Text(
                  widget.controller.loadError!,
                  style: TextStyle(fontSize: 12, color: context.palette.muted),
                ),
              if (error != null)
                Text(
                  error!,
                  style: TextStyle(fontSize: 12, color: context.palette.red),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: saving
              ? null
              : widget.firstRun
              ? () => save(defaults: true)
              : () => Navigator.pop(context),
          child: Text(widget.firstRun ? '使用默认设置' : '取消'),
        ),
        FilledButton(
          onPressed: saving ? null : save,
          child: Text(
            saving
                ? '保存中…'
                : widget.firstRun
                ? '开始使用'
                : '保存',
          ),
        ),
      ],
    ),
  );
}
