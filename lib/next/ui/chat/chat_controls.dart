import 'package:nipa_harness/nipa_harness.dart';

import '../../ui_data/host_settings.dart';
import '../conversation/chat_commands.dart';
import 'model_switch.dart';

/// What NipaPlay does for `/model`, `/effort` and `/restart`: the model
/// menu's way of choosing, and the store's restart (`store.apply`).
ChatControls chatControls(
        {NextHostSettings? settings, Future<JsonMap> Function()? restart}) =>
    ChatControls(
      model: settings == null ? null : (input) => modelCommand(settings, input),
      effort:
          settings == null ? null : (input) => effortCommand(settings, input),
      restart: restart == null ? null : () => restartCommand(restart),
    );

/// The address a model is reached at, by its host (and port).
String _hostOf(String? url) {
  final uri = Uri.tryParse(url ?? '');
  if (uri == null || uri.host.isEmpty) return '未知';
  return uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
}

String _effortShown(String? effort) => effort == null
    ? '未设置'
    : effort.isEmpty
        ? '关（off）'
        : '${effortLabel(effort)}（$effort）';

/// `/model`: what answers now. Never the key.
String modelReport(UiModelSetup setup) {
  final session = setup.sessionChoice;
  final lines = ['**模型**'];
  switch (setup.source) {
    case UiModelSource.codex:
      lines
        ..add('- 来源：这台电脑的 Codex 配置')
        ..add('- 模型：${setup.inUse ?? '未知'}');
    case UiModelSource.chatgpt:
      lines
        ..add('- 来源：ChatGPT 账号')
        ..add('- 模型：${setup.inUse ?? '未知'}');
    case UiModelSource.nipaplay:
      final running = setup.inUse ?? setup.model;
      lines
        ..add('- 提供方：${setup.provider ?? '未知'}')
        ..add('- 模型：${running ?? '未知'}')
        ..add('- 地址：${_hostOf(setup.baseUrl)}')
        ..add(
            '- 推理强度：${_effortShown(session == null ? setup.reasoning : session.reasoning)}');
      if (session == null &&
          setup.inUse != null &&
          setup.model != null &&
          setup.inUse != setup.model) {
        lines.add('- 已选 ${setup.model}，下一轮对话生效');
      }
  }
  if (session != null) {
    lines.add('- 本对话选用：${session.label ?? session.model ?? '未知'}'
        '${session.providerLabel == null ? '' : '（${session.providerLabel}）'}');
  }
  if (setup.nextTurnChoice case final next?) {
    lines.add('- 下一句改用：${next.label ?? next.model ?? '未知'}');
  }
  if (setup.problem case final problem?) lines.add('- 问题：$problem');
  lines.add('\n用 `/model <名称>` 切换；可选的模型在输入框旁的模型菜单里。');
  return lines.join('\n');
}

/// `/model [名称]`: shows the model, or takes the one configured here by
/// that name (its ID or the name it is shown by) the way the model menu
/// would. Where several services have it, the one in use wins; otherwise
/// the person picks in the menu.
Future<ChatCommandResult> modelCommand(
    NextHostSettings host, String input) async {
  final name = input.trim();
  final setup = await host.model();
  if (name.isEmpty) return ChatCommandResult(modelReport(setup));
  bool named(UiModelChoice c) => c.model == name || c.label == name;
  String? trim(String? url) => url?.replaceFirst(RegExp(r'/$'), '');
  bool inUse(UiModelChoice c) =>
      setup.source == UiModelSource.nipaplay &&
      c.catalog == null &&
      c.provider == setup.provider &&
      trim(c.baseUrl) == trim(setup.baseUrl) &&
      (c.api ?? UiModelApi.responses) == setup.api;
  if (setup.sessionChoice case final session? when named(session)) {
    return ChatCommandResult('本对话已经在用 $name。');
  }
  if (setup.sessionChoice == null &&
      setup.source == UiModelSource.nipaplay &&
      setup.model == name) {
    return ChatCommandResult('已经在用 $name。');
  }
  bool fits(UiModelChoice c) =>
      setup.runtime != UiAgentRuntimeKind.codex || c.api != UiModelApi.chat;
  // Where to look, nearest first; the first place that has it decides.
  final services = host is NextModelServices
      ? await (host as NextModelServices).services()
      : const <UiModelService>[];
  final places = <Future<List<UiModelChoice>> Function()>[
    // Used before: their keys are kept.
    () async => [
          for (final c in setup.recent)
            if (named(c))
              inUse(c) ? currentChoice(setup, model: c.model) : choiceOf(c)
        ],
    // The services set up here, by their default models.
    () async => [
          for (final s in services)
            if (s.hasKey && named(s.choice))
              s.current && setup.source == UiModelSource.nipaplay
                  ? currentChoice(setup, model: s.choice.model)
                  : choiceOf(s.choice)
        ],
    // What the provider in use and the runtime's catalog list.
    () async {
      final listed = await host.providerModels();
      return [
        for (final c in listed.choices)
          if (named(c))
            c.catalog != null
                ? c
                : inUse(c)
                    ? currentChoice(setup, model: c.model)
                    : choiceOf(c)
      ];
    },
    // What each service lists.
    () async {
      final found = <UiModelChoice>[];
      for (final s in services.where((s) => s.hasKey)) {
        final UiModelCandidates listed;
        try {
          listed = await (host as NextModelServices).modelsOf(s.choice);
        } catch (_) {
          continue;
        }
        for (final c in listed.choices.where(named)) {
          found.add(s.current && setup.source == UiModelSource.nipaplay
              ? currentChoice(setup, model: c.model)
              : choiceOf(c.withReasoning(c.reasoning ?? s.choice.reasoning)));
        }
      }
      return found;
    },
  ];
  for (final place in places) {
    final List<UiModelChoice> found;
    try {
      found = [
        for (final c in await place())
          if (fits(c)) c
      ];
    } catch (_) {
      continue;
    }
    if (found.isEmpty) continue;
    String service(UiModelChoice c) => c.catalog != null
        ? 'catalog:${c.catalog!.name}:${c.provider}'
        : '${c.provider}|${trim(c.baseUrl)}|${(c.api ?? UiModelApi.responses).name}';
    final byService = <String, UiModelChoice>{
      for (final c in found.reversed) service(c): c
    };
    final choice = byService.length == 1
        ? byService.values.single
        : found.where(inUse).firstOrNull;
    if (choice == null) {
      return ChatCommandResult.failed([
        '有几个模型服务都提供 $name：',
        for (final c in byService.values)
          '- ${c.providerLabel ?? c.provider ?? '未知'} · ${_hostOf(c.baseUrl)}',
        '请在输入框旁的模型菜单里选。',
      ].join('\n'));
    }
    await applyModelChoice(host, choice);
    final where = choice.catalog != null
        ? '（运行器目录${choice.providerLabel == null ? '' : ' · ${choice.providerLabel}'}）'
        : '（${choice.provider ?? '未知'} · ${_hostOf(choice.baseUrl)}）';
    return ChatCommandResult(choice.catalog != null
        ? '本对话改用 ${choice.label ?? choice.model}$where，下一轮对话生效；进行中的回合不受影响。'
        : '已切换到 ${choice.model}$where，下一轮对话生效；进行中的回合不受影响。');
  }
  return ChatCommandResult.failed(
      '没有找到已配置的模型 $name。用 `/model` 看当前模型；新的模型服务在“设置 › 梨花”里添加。');
}

/// `/effort [取值]`: how hard she thinks, shown or set the way the model
/// menu sets it. The values are what the runner takes for this model:
/// off, low, medium and high for a model set up here on DeepSeek Harness;
/// a runtime catalog's model lists its own.
Future<ChatCommandResult> effortCommand(
    NextHostSettings host, String input) async {
  final setup = await host.model();
  final session = setup.sessionChoice;
  final levels = session != null
      ? session.reasoningLevels
      : setup.runtime == UiAgentRuntimeKind.dsh &&
              setup.source == UiModelSource.nipaplay
          ? const ['off', 'low', 'medium', 'high']
          : const <String>[];
  final current = session != null ? session.reasoning : setup.reasoning;
  final wanted = input.trim().toLowerCase();
  if (wanted.isEmpty) {
    return ChatCommandResult([
      '推理强度：${_effortShown(current)}',
      levels.isEmpty
          ? '当前模型来源不能在这里调整推理强度。'
          : '可选：${levels.join('、')}。用 `/effort <取值>` 设置。',
    ].join('\n'));
  }
  if (levels.isEmpty) {
    return const ChatCommandResult.failed('当前模型来源不能在这里调整推理强度。');
  }
  if (!levels.contains(wanted)) {
    return ChatCommandResult.failed('这个模型不支持“$wanted”。可选：${levels.join('、')}。');
  }
  if (session != null) {
    await applyModelChoice(host, session.withReasoning(wanted));
  } else {
    await host.setModel(
        currentChoice(setup, reasoning: wanted == 'off' ? '' : wanted));
  }
  return ChatCommandResult(
      '推理强度已设为${_effortShown(wanted == 'off' ? '' : wanted)}，下一轮对话生效。');
}

/// `/restart`: the store's restart (`store.apply`), which ends the turns
/// under way and the helpers; what it came to, in so many words.
Future<ChatCommandResult> restartCommand(
    Future<JsonMap> Function() apply) async {
  final JsonMap result;
  try {
    result = await apply();
  } on Failure catch (failure) {
    return ChatCommandResult.failed('没有重启：${failure.message}');
  }
  switch (result['status']) {
    case 'restarted':
      return ChatCommandResult([
        '已重启梨花的运行器，扩展的改动随之生效。',
        '重启结束了当时进行中的回合和后台帮手；保存的对话、跟进和定时任务都保留，'
            '正投递到被结束回合里的跟进可能也被中断。',
        if (result['eventError'] case final String error)
          '跟进事件 store.applied 没能发布：$error',
      ].join('\n'));
    case 'notRun':
      return ChatCommandResult.failed('没有重启：${result['reason'] ?? '未知原因'}');
    default:
      return ChatCommandResult.failed('重启失败：${result['error'] ?? '未知原因'}');
  }
}
