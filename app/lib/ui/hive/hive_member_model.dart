// The model of a Hive member: what it can be, the sheet it is picked in, and the key that
// shows it on the line of somebody about to join.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../state/agent_settings_state.dart';
import '../../state/hive_model_menu.dart';
import '../../state/hive_state.dart';
import '../../state/hosts_state.dart' show activeHostProvider;
import '../../state/models_state.dart';
import '../chat/agent/agent_model_sheet.dart' show agentShortModel;
import '../chat/model_sheet.dart' show ModelCardEntry, ModelCardGrid, effortLabel, shortModelName;
import '../common/app_sheet.dart';
import '../common/fluid_bits.dart';
import '../common/search_capsule.dart';
import '../common/sheet_title_bar.dart';
import '../common/smooth_size.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import '../workspace/text_prompt.dart';
import 'hive_bits.dart';

/// Short human-readable label for a configured or live seat model id.
String hiveShortModelLabel(String? model) {
  if (model == null || model.trim().isEmpty) return '';
  // DSH over ACP names a model by a JSON pair of its provider and its id.
  final trimmed = model.trim().replaceFirstMapped(RegExp(r'^\["(.+)",\s*"(.+)"\]$'), (m) => '${m[1]}/${m[2]}');
  if (trimmed.contains('/')) return shortModelName(trimmed.split('/').last);
  return agentShortModel(trimmed) ?? trimmed;
}

String hiveModelAndEffortLabel(String? model, String? effort) => [
  if (hiveShortModelLabel(model) case final label when label.isNotEmpty) label,
  if (effort?.trim() case final id? when id.isNotEmpty) effortLabel(id),
].join(' · ');

/// Whose model it is.
@immutable
class HiveModelPlace {
  const HiveModelPlace({
    required this.device,
    required this.agent,
    required this.agentName,
    this.online = true,
    this.session,
    this.running = (model: null, effort: null),
  });

  final HiveSource device;
  final String agent;
  final String agentName;

  /// False for a seat on a device out of reach: [device] is then only the one that shows it.
  final bool online;

  /// The seat's own open conversation, where that can be asked for its models.
  final String? session;

  /// What a seat nobody chose for runs on right now.
  final ({String? model, String? effort}) running;
}

/// What can be picked there, and what it runs on when nothing is.
@immutable
class HiveModelChoices {
  const HiveModelChoices({
    required this.models,
    required this.efforts,
    required this.modes,
    required this.usual,
    required this.loading,
    required this.error,
    required this.refresh,
  });

  final List<AgentOption> models;
  final List<AgentOption> efforts;
  final List<AgentOption> modes;
  final ({String? model, String? effort}) usual;
  final bool loading;

  /// Why the last reading brought nothing; null while another is on its way.
  final Object? error;

  /// Null where asking again cannot bring anything.
  final Future<void> Function()? refresh;

  AgentOption? find(String? id) => models.where((option) => option.id == id).firstOrNull;

  String label(String? id) => find(id)?.label ?? hiveShortModelLabel(id);

  /// The thinking levels of [model], of the usual one for null.
  List<AgentOption> levels(String? model) => find(model ?? usual.model)?.efforts ?? efforts;
}

/// A host too old for [hiveModelMenuProvider] still answers for a conversation it has open.
class _SeatModels extends AsyncNotifier<AgentSessionCapabilities?> {
  _SeatModels(this.target);

  final (HiveWatch, String) target;

  @override
  Future<AgentSessionCapabilities?> build() async {
    final (watch, session) = target;
    try {
      return await watch.sessionCapabilities(session);
    } on DshException {
      return null;
    }
  }

  Future<void> refresh() async {
    final (watch, session) = target;
    state = const AsyncLoading();
    final next = await AsyncValue.guard(() async {
      final found = await watch.refreshSessionModels(session);
      // An agent that is still starting lists nothing; that is no reason to lose what it had.
      return found.models.isEmpty ? throw StateError('no models') : found;
    });
    if (ref.mounted) state = next;
  }
}

final _seatModelsProvider = AsyncNotifierProvider.autoDispose
    .family<_SeatModels, AgentSessionCapabilities?, (HiveWatch, String)>(_SeatModels.new);

/// Whether the App has the catalog [agent] goes by: native DSH's, for the host it is on. DSH over
/// ACP refuses the ids made from it.
bool _hasCatalog(WidgetRef ref, HiveSource device, String agent) =>
    agent == 'dsh' && device.host == ref.watch(activeHostProvider);

/// What new conversations of [agent] on [device] start on, as far as the App knows.
({String? model, String? effort}) _usualOf(WidgetRef ref, HiveSource device, String agent) {
  final picked = ref.watch(
    agentHostDefaultsProvider((host: device.host, backend: agent)).select((d) => (model: d.model, effort: d.effort)),
  );
  if (picked.model != null) return picked;
  final usual = _hasCatalog(ref, device, agent) ? ref.watch(currentModelCatalogProvider)?.defaultSelection : null;
  return usual == null
      ? picked
      : (model: '${usual.provider}/${usual.model}', effort: picked.effort ?? usual.reasoningEffort);
}

HiveModelChoices watchHiveModelChoices(WidgetRef ref, HiveModelPlace place) {
  final HiveModelPlace(:device, :agent, :running) = place;
  if (!place.online) {
    return HiveModelChoices(
      models: const [],
      efforts: const [],
      modes: const [],
      usual: running,
      loading: false,
      error: null,
      refresh: null,
    );
  }
  final source = hiveModelMenuProvider((host: device.host, agent: agent));
  final menu = ref.watch(source), listed = menu.value;
  final learned = ref.watch(agentHostDefaultsProvider((host: device.host, backend: agent)));
  final usual = running.model != null ? running : _usualOf(ref, device, agent);
  HiveModelChoices of(
    List<AgentOption> models,
    List<AgentOption> efforts, {
    AsyncValue<Object?> state = const AsyncData(null),
    Future<void> Function()? refresh,
  }) => HiveModelChoices(
    models: models,
    efforts: efforts,
    modes: listed?.modes ?? const [],
    usual: usual,
    loading: menu.isLoading || state.isLoading,
    error: menu.isLoading || state.isLoading ? null : state.error,
    refresh: refresh,
  );

  // Null without an error: the host cannot list them, however often it is asked.
  final refresh = listed == null && !menu.hasError ? null : ref.read(source.notifier).refresh;
  if (listed != null && listed.models.isNotEmpty) {
    return of(listed.models, listed.efforts, state: menu, refresh: refresh);
  }
  // Until it answers, or when it cannot: what the seat, DSH or an earlier chat says.
  AsyncValue<Object?> state = menu;
  if ((device.watch, place.session) case (final watch?, final session?)) {
    final seat = _seatModelsProvider((watch, session)), own = ref.watch(seat), caps = own.value;
    if (own.isLoading) state = own;
    if (caps != null && caps.models.isNotEmpty) {
      return of(caps.models, caps.efforts, state: own, refresh: ref.read(seat.notifier).refresh);
    }
  }
  // It answered that there is nothing to pick: what was learned earlier may be another account's.
  if (listed != null) return of(const [], listed.efforts, state: state, refresh: refresh);
  final catalog = _hasCatalog(ref, device, agent)
      ? ref.watch(modelListViewProvider).value ?? ref.watch(modelCatalogProvider).value
      : null;
  if (catalog != null && catalog.models.isNotEmpty) {
    return of(
      [
        for (final group in catalog.groups)
          for (final model in group.models)
            AgentOption(
              id: '${model.provider}/${model.id}',
              label: shortModelName(model.name),
              description: model.description,
              group: group.id,
              groupName: group.name,
              efforts: [for (final e in model.efforts) AgentOption(id: e.id, label: e.name)],
            ),
      ],
      const [],
      state: state,
      refresh: refresh,
    );
  }
  return of(learned.models, learned.efforts, state: state, refresh: refresh);
}

/// What was picked: null is the usual one. [levels] are those of the new pick, null when it is
/// not on the list and nobody could say: a level chosen before then stays, in sight.
typedef HiveModelPick = ({String? model, List<AgentOption>? levels});

/// [effort], unless the model picked does not have it.
String? hiveEffortAfter(HiveModelPick pick, String? effort) =>
    pick.levels == null || pick.levels!.any((level) => level.id == effort) ? effort : null;

/// Null when nothing was picked.
Future<HiveModelPick?> showHiveModelSheet(
  BuildContext context, {
  required HiveModelPlace place,
  required String name,
  required String? current,
}) => showAppSheet<HiveModelPick>(
  context,
  isScrollControlled: true,
  builder: (_) => _HiveModelSheet(place: place, name: name, current: current),
);

class _HiveModelSheet extends ConsumerStatefulWidget {
  const _HiveModelSheet({required this.place, required this.name, required this.current});

  final HiveModelPlace place;
  final String name;
  final String? current;

  @override
  ConsumerState<_HiveModelSheet> createState() => _HiveModelSheetState();
}

class _HiveModelSheetState extends ConsumerState<_HiveModelSheet> {
  /// Up to this many are seen at a glance.
  static const _few = 8;

  /// Cards are laid out a batch at a time, as they scroll in; even, so that pairs stay pairs.
  static const _batch = 20;

  final _search = TextEditingController();

  /// As last built: the list may arrive while a name is being written.
  late HiveModelChoices _choices;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _pick(String? id) {
    Feel.tick();
    if (id == widget.current) return Navigator.of(context).pop();
    final picked = _choices.find(id ?? _choices.usual.model);
    Navigator.of(context).pop((model: id, levels: picked == null ? null : picked.efforts ?? _choices.efforts));
  }

  Future<void> _write() async {
    final l10n = context.l10n, current = widget.current;
    final id = await showTextPrompt(
      context,
      title: l10n.roomMemberModelCustom,
      caption: l10n.roomMemberModelCustomHint,
      initial: current != null && _choices.find(current) == null ? current : '',
      mono: true,
    );
    if (id != null && id.isNotEmpty && mounted) _pick(id);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n, place = widget.place, current = widget.current;
    final choices = _choices = watchHiveModelChoices(ref, place), models = choices.models;
    final many = models.length > _few, query = many ? _search.text.trim().toLowerCase() : '';
    final terms = query.split(RegExp(r'\s+'));
    final groups = <String?, List<AgentOption>>{}, names = <(String?, String)>{}, repeated = <(String?, String)>{};
    for (final option in models) {
      if (!names.add((option.group, option.label))) repeated.add((option.group, option.label));
      final words = '${option.id} ${option.label} ${option.group ?? ''} ${option.groupName ?? ''}'.toLowerCase();
      if (terms.every(words.contains)) (groups[option.group] ??= []).add(option);
    }
    final grouped = models.any((option) => option.group != models.first.group);

    ModelCardEntry<String?> card(AgentOption option) => (
      value: option.id,
      key: ValueKey('member-config-model-${option.id}'),
      name: option.label,
      // Several under one name are told apart by their ids.
      description: repeated.contains((option.group, option.label)) ? option.id : option.description?.trim(),
    );
    const top = ValueKey('member-config-model-current'), usual = ValueKey('member-config-model-default');
    final picked = choices.find(current);
    // The pick is in sight even when it is far down the list, or not on it.
    final apart = current != null && (many || picked == null);
    final listed = current == null ? null : ValueKey('member-config-model-$current');
    // A few of one kind stand with the default, as one grid.
    final together = !many && !grouped;
    Widget grid(List<ModelCardEntry<String?>> entries, Key? selected, {bool fill = false}) => Padding(
      padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, ModelCardGrid.gap),
      child: ModelCardGrid<String?>(entries: entries, selected: selected, onPick: _pick, fillLast: fill),
    );

    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.88),
          // The cards come in under the title, the sheet growing with them.
          child: SmoothSize(
            duration: AppMotion.of(context, AppMotion.standard),
            curve: AppMotion.std,
            alignment: Alignment.topCenter,
            child: Column(
              // A long list keeps its height, or the field would jump as the matches change.
              mainAxisSize: many ? MainAxisSize.max : MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SheetTitleBar(
                  l10n.hiveSeatModelTitle(widget.name),
                  actions: [
                    if (choices.loading && models.isNotEmpty)
                      const SizedBox.square(dimension: 44, child: Center(child: _Busy(size: 18)))
                    else if (choices.refresh case final refresh?
                        when !choices.loading && (choices.error == null || models.isNotEmpty))
                      SheetIconButton(
                        icon: AppIcons.refresh,
                        tooltip: l10n.agentModelsRefresh,
                        onPressed: () => unawaited(refresh()),
                      ),
                  ],
                ),
                if (many)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 4),
                    child: SearchCapsule(
                      key: const ValueKey('hive-model-search'),
                      controller: _search,
                      hint: l10n.engineProviderSearchModels,
                      onChanged: (_) => setState(() {}),
                      onClear: () => setState(_search.clear),
                    ),
                  ),
                Flexible(
                  fit: many ? FlexFit.tight : FlexFit.loose,
                  child: HiveFade(
                    top: many ? 8 : 0,
                    bottom: 18,
                    child: ListView(
                      key: ValueKey(query),
                      shrinkWrap: !many,
                      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                      // Room for the ring round the first cards.
                      padding: EdgeInsets.only(top: many ? 8 : 5, bottom: 22),
                      children: [
                        if (query.isEmpty)
                          grid(
                            [
                              (
                                value: null,
                                key: usual,
                                name: l10n.commonDefault,
                                description: choices.usual.model == null
                                    ? l10n.hiveModelDefaultOwn
                                    : choices.label(choices.usual.model),
                              ),
                              if (apart)
                                (
                                  value: current,
                                  key: top,
                                  name: choices.label(current),
                                  description: picked == null && models.isNotEmpty
                                      ? l10n.hiveModelNotListed
                                      : picked?.groupName,
                                ),
                              if (together) ...models.map(card),
                            ],
                            current == null
                                ? usual
                                : apart
                                ? top
                                : listed,
                            fill: !together || models.isEmpty,
                          ),
                        if (_status(l10n, choices) case final status?)
                          _Status(
                            status,
                            busy: choices.loading,
                            onRetry: models.isEmpty && choices.error != null ? choices.refresh : null,
                          ),
                        if (!together)
                          for (final group in groups.values) ...[
                            if (grouped)
                              SheetSectionLabel(
                                group.first.groupName ?? group.first.group ?? place.agentName,
                                // Its words begin where the cards do.
                                inset: SheetTitleBar.inset - 8,
                              ),
                            for (var i = 0; i < group.length; i += _batch)
                              grid([for (final option in group.skip(i).take(_batch)) card(option)], listed),
                          ],
                        if (query.isNotEmpty && groups.isEmpty) _Status(l10n.engineProviderNoMatchingModels),
                        Center(
                          child: TextButton(
                            key: const ValueKey('hive-model-other'),
                            style: TextButton.styleFrom(
                              foregroundColor: Theme.of(context).colorScheme.onSurfaceVariant,
                              textStyle: Theme.of(context).textTheme.bodySmall,
                            ),
                            onPressed: () => unawaited(_write()),
                            child: Text(l10n.roomMemberModelCustom),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// The device left after the sheet opened.
  bool get _away {
    final host = widget.place.device.host;
    final watch = ref.watch(hiveSourcesProvider).where((device) => device.host == host).firstOrNull?.watch;
    return watch == null || watch.connectionLost;
  }

  /// Why there is nothing to pick, or why the list may be old.
  String? _status(L10n l10n, HiveModelChoices choices) {
    if (choices.models.isNotEmpty) return choices.error == null ? null : l10n.agentModelsRefreshFailed;
    if (!widget.place.online) return l10n.hiveModelsAway;
    if (choices.loading) return l10n.hiveModelsLoading;
    final agent = widget.place.agentName;
    return switch (choices.error) {
      null when choices.refresh != null => l10n.agentModelOwn(agent),
      null => _away ? l10n.hiveModelsAway : l10n.hiveModelsTooOld,
      DshRemoteException(code: 'agent-backends/login-required') => l10n.hiveModelsSignIn(agent),
      DshRemoteException(code: 'agent-backends/not-installed') => l10n.hiveModelsNotInstalled(agent),
      _ => l10n.hiveModelsFailed,
    };
  }
}

class _Status extends StatelessWidget {
  const _Status(this.text, {this.busy = false, this.onRetry});

  final String text;
  final bool busy;
  final Future<void> Function()? onRetry;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(32, 10, 32, 18),
    child: Column(
      spacing: 12,
      children: [
        if (busy) const _Busy(size: 20),
        Semantics(
          liveRegion: true,
          child: Text(
            text,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
          ),
        ),
        if (onRetry case final retry?)
          FilledButton.tonal(
            key: const ValueKey('hive-model-retry'),
            style: FilledButton.styleFrom(
              // The theme's own tone is the sheet's: it would not be seen here.
              backgroundColor: Theme.of(context).colorScheme.primary.withValues(alpha: 0.14),
              foregroundColor: Theme.of(context).colorScheme.primary,
            ),
            onPressed: () => unawaited(retry()),
            child: Text(context.l10n.commonRetry),
          ),
      ],
    ),
  );
}

class _Busy extends StatelessWidget {
  const _Busy({required this.size});

  final double size;

  @override
  Widget build(BuildContext context) => AppMotion.fluid(context)
      ? QuietArc(size: size, color: Theme.of(context).colorScheme.primary)
      : SizedBox.square(dimension: size, child: const CircularProgressIndicator(strokeWidth: 2));
}

/// The model of somebody about to join, under their name. It goes by the ids it knows: asking
/// for the names would start every agent on the list.
class HiveModelKey extends ConsumerWidget {
  const HiveModelKey({
    super.key,
    required this.device,
    required this.agent,
    required this.model,
    required this.effort,
    required this.memberName,
    this.about = '',
    required this.onTap,
  });

  final HiveSource device;
  final String agent;
  final String? model;
  final String? effort;
  final String memberName;

  /// What else is set up, on the same line.
  final String about;
  final VoidCallback onTap;

  static const around = 6.0;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n, theme = Theme.of(context);
    // What nobody chose stands back.
    final ink = model == null ? DshColors.of(context).textTertiary : theme.colorScheme.onSurfaceVariant;
    final shown = model ?? _usualOf(ref, device, agent).model;
    final name = ref
        .watch(agentHostDefaultsProvider((host: device.host, backend: agent)).select((d) => d.models))
        .where((option) => option.id == shown)
        .firstOrNull
        ?.label;
    final label = [
      name ?? (shown == null ? l10n.agentModelDefault : hiveShortModelLabel(shown)),
      if (effort case final id?) effortLabel(id),
    ].join(' · ');
    final tap = feelTap(onTap);
    return Semantics(
      container: true,
      button: true,
      label: [l10n.hiveSeatModelSemantics(memberName, label), if (about.isNotEmpty) about].join(l10n.viewListSeparator),
      onTap: tap,
      excludeSemantics: true,
      child: InkWell(
        onTap: tap,
        borderRadius: AppShape.radiusSm,
        // The whole line, and a finger high: the row around it takes the member off.
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 40),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(around, 10, around, 13),
            child: Row(
              spacing: 4,
              children: [
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelMedium?.copyWith(color: ink, fontWeight: FontWeight.w400),
                  ),
                ),
                Icon(AppIcons.dropdown, size: 11, color: ink.withValues(alpha: 0.78)),
                if (about.isNotEmpty)
                  Flexible(
                    child: Padding(
                      padding: const EdgeInsetsDirectional.only(start: 4),
                      child: Text(
                        about,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
