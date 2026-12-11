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
    padding: const EdgeInsets.symmetric(vertical: 10),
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
                style: const TextStyle(
                  fontSize: 12,
                  color: Palette.muted,
                  height: 1.4,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 16),
        CupertinoSwitch(
          value: draft[key]!,
          activeTrackColor: Palette.control,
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
      title: Text(widget.firstRun ? '按你的习惯使用拾片' : '设置'),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.firstRun)
                const Padding(
                  padding: EdgeInsets.only(bottom: 10),
                  child: Text(
                    '选好常用的操作方式，之后可在侧栏“设置”中随时修改。',
                    style: TextStyle(fontSize: 13, color: Palette.muted),
                  ),
                ),
              option('autoAdvance', '标记后自动前进', '在全部照片中标记后，进入下一张未决定的照片。'),
              option('preloadAdjacent', '预读相邻照片', '提前准备前后各一张照片，让连续翻片更顺畅。'),
              option('keepDetailCache', '短暂保留原图细节', '最多保留十秒以减少重复载入，会使用额外内存。'),
              option('syncComparison', '对比时同步缩放', '两张照片一起缩放和拖动，关闭后可分别查看。'),
              option('showHints', '显示照片操作提示', '鼠标移到照片上时，提示按住空格查看原图细节。'),
              option(
                'openSelectedFolder',
                '整理后打开已选 RAW',
                '本次整理成功完成后，打开已选 RAW 文件夹。',
              ),
              if (widget.controller.loadError != null)
                Text(
                  widget.controller.loadError!,
                  style: const TextStyle(fontSize: 12, color: Palette.muted),
                ),
              if (error != null)
                Text(
                  error!,
                  style: const TextStyle(fontSize: 12, color: Palette.red),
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
