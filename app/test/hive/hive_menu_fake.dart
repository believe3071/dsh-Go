import 'dart:async';

import 'package:dsh_app/state/hive_model_menu.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;

/// Every agent's menu as [read] gives it, by how often that agent was asked (0 first).
Override fakeHiveMenus(Future<HiveModelMenu?> Function(HiveMenuTarget target, int asked) read) =>
    hiveModelMenuProvider.overrideWith2((target) => _FakeMenu(target, read));

class _FakeMenu extends HiveModelMenuController {
  _FakeMenu(super.target, this.read);

  final Future<HiveModelMenu?> Function(HiveMenuTarget target, int asked) read;
  int _asked = 0;

  // Set from outside [build]: a failure stays one, as the real menu does not retry by itself.
  @override
  Future<HiveModelMenu?> build() {
    unawaited(_read(0));
    return Completer<HiveModelMenu?>().future;
  }

  Future<void> _read(int asked) async {
    final next = await AsyncValue.guard(() => read(target, asked));
    if (ref.mounted) state = next;
  }

  @override
  Future<void> refresh() async {
    state = const AsyncLoading();
    await _read(++_asked);
  }
}

AgentOption level(String id, String label) => AgentOption(id: id, label: label);

/// Codex as it answers: each model with levels of its own, one with none.
final codexMenu = HiveModelMenu(
  models: [
    AgentOption(
      id: 'gpt-5.4',
      label: 'GPT-5.4',
      description: '主力推理',
      efforts: [level('low', 'Low'), level('high', 'High'), level('xhigh', 'XHigh')],
    ),
    AgentOption(
      id: 'gpt-5.4-mini',
      label: 'GPT-5.4 Mini',
      description: '快速轻量',
      efforts: [level('low', 'Low'), level('high', 'High')],
    ),
    const AgentOption(id: 'gpt-5.4-image', label: 'GPT-5.4 Image', description: '只画图', efforts: []),
  ],
);

/// An agent with several providers' models.
final manyModels = HiveModelMenu(
  models: [
    for (final (id, name, models) in [
      ('deepseek', 'DeepSeek', ['V4 Pro', 'V4 Flash', 'V4 Lite']),
      ('openai', 'OpenAI', ['GPT-5.4', 'GPT-5.4 Mini', 'GPT-5.4 Nano', 'GPT-5.3 Codex']),
      ('moonshot', '月之暗面', ['Kimi K3', 'Kimi K3 Turbo', 'Kimi K2.5']),
      ('zhipu', '智谱', ['GLM-5', 'GLM-5 Air', 'GLM-4.7']),
    ])
      for (final model in models)
        AgentOption(id: '$id/${model.toLowerCase().replaceAll(' ', '-')}', label: model, group: id, groupName: name),
  ],
  efforts: [level('low', 'Low'), level('medium', 'Medium'), level('high', 'High')],
);
