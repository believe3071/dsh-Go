import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/hosts_state.dart';
import '../../state/token_prices.dart';
import '../../state/usage_state.dart';
import '../common/app_dialog.dart';
import '../common/brief_notice.dart';

TokenPricing? watchTokenPrice(WidgetRef ref, TurnTrace turn) => _watchPrice(ref, measuredTokenRoute([turn]));

TokenPricing? _watchPrice(WidgetRef ref, ({String provider, String model})? route) {
  if (route == null) return null;
  final key = (host: ref.watch(activeHostProvider), provider: route.provider, model: route.model);
  return ref.watch(tokenPriceProvider(key)).asData?.value;
}

/// Let the user edit the rate actually used by the estimate even after a
/// model change. Until there is a complete route, offer the selected model.
({TokenPricing? pricing, ModelSelection? editable}) watchSessionPrice(
  WidgetRef ref,
  Iterable<TurnTrace> turns,
  SessionUsage usage,
  ModelSelection? selected,
) {
  final route = measuredTokenRoute(turns, session: usage);
  return (
    pricing: _watchPrice(ref, route),
    editable: route == null ? selected : ModelSelection(provider: route.provider, model: route.model),
  );
}

class TokenPriceButton extends ConsumerWidget {
  const TokenPriceButton({super.key, required this.model});

  final ModelSelection model;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final key = (host: ref.watch(activeHostProvider), provider: model.provider, model: model.model);
    final price = ref.watch(tokenPriceProvider(key));
    return TextButton(
      onPressed: price.isLoading ? null : () => _edit(context, ref, key, price.asData?.value),
      child: Text(context.l10n.activityTokenPricing),
    );
  }

  Future<void> _edit(BuildContext context, WidgetRef ref, TokenPriceKey route, TokenPricing? initial) async {
    final l10n = context.l10n;
    var currency = initial?.currency ?? 'CNY';
    final form = GlobalKey<FormState>();
    final amounts = [initial?.inputPerMillion, initial?.cacheHitPerMillion, initial?.outputPerMillion];
    final labels = [l10n.activityTokenPriceMiss, l10n.activityCacheHit, l10n.activityOutput];
    double? parse(String? raw) => double.tryParse((raw ?? '').trim().replaceAll(',', '.'));
    final choice = await showAppDialog<({TokenPricing? price})>(
      context: context,
      builder: (dialog) => AlertDialog(
        scrollable: true,
        title: Text(l10n.activityTokenPricing),
        content: Form(
          key: form,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('${route.provider}/${route.model}'),
              const SizedBox(height: 8),
              Text(l10n.activityTokenPricingHint, style: Theme.of(context).textTheme.bodySmall),
              const SizedBox(height: 12),
              StatefulBuilder(
                builder: (_, update) => SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(value: 'CNY', label: Text('CNY')),
                    ButtonSegment(value: 'USD', label: Text('USD')),
                  ],
                  selected: {currency},
                  onSelectionChanged: (value) => update(() => currency = value.single),
                ),
              ),
              for (var i = 0; i < amounts.length; i++)
                TextFormField(
                  initialValue: amounts[i]?.toString(),
                  decoration: InputDecoration(labelText: labels[i]),
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  validator: (raw) {
                    final n = parse(raw);
                    return n != null && n.isFinite && n >= 0 ? null : l10n.activityTokenPriceInvalid;
                  },
                  onSaved: (raw) => amounts[i] = parse(raw),
                ),
            ],
          ),
        ),
        actions: [
          if (initial != null)
            TextButton(onPressed: () => Navigator.pop(dialog, (price: null)), child: Text(l10n.commonClear)),
          TextButton(onPressed: () => Navigator.pop(dialog), child: Text(l10n.commonCancel)),
          TextButton(
            onPressed: () {
              if (!form.currentState!.validate()) return;
              form.currentState!.save();
              final price = TokenPricing(
                currency: currency,
                inputPerMillion: amounts[0]!,
                cacheHitPerMillion: amounts[1]!,
                outputPerMillion: amounts[2]!,
              );
              Navigator.pop(dialog, (price: price));
            },
            child: Text(l10n.commonSave),
          ),
        ],
      ),
    );
    if (choice == null || !context.mounted || ref.read(activeHostProvider) != route.host) return;
    final saved = await saveTokenPrice(route, choice.price);
    if (!context.mounted) return;
    if (saved) {
      ref.invalidate(tokenPriceProvider(route));
    } else {
      showBriefNotice(context, l10n.commonSaveFailedRetry);
    }
  }
}
