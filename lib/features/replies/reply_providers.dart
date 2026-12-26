import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../app/sending_providers.dart';
import '../../app/settings_providers.dart';
import 'campaign_replies.dart';

final replyStopsProvider = Provider((ref) => ReplyStops(
      db: ref.watch(databaseProvider),
      campaigns: ref.watch(campaignRepositoryProvider),
      messages: ref.watch(messagesServiceProvider),
      region: () async => (await ref.read(settingsRepositoryProvider).load()).defaultRegion,
    ));

/// Kept between reloads: it remembers the conversations it has read.
final _campaignRepliesReader = Provider<CampaignReplies?>((ref) {
  final messages = ref.watch(messagesServiceProvider);
  return messages == null
      ? null
      : CampaignReplies(campaigns: ref.watch(campaignRepositoryProvider), messages: messages);
});

/// Campaigns people answered, latest reply first. Empty where this app can't
/// read texts (iPhone, or while another app handles them).
final campaignRepliesProvider = FutureProvider<List<RepliedCampaign>>((ref) async {
  final reader = ref.watch(_campaignRepliesReader);
  if (reader == null) return const [];
  ref.watch(dataVersionProvider);
  final normalizer = ref.watch(phoneNormalizerProvider);
  final conversations = await ref.watch(conversationsProvider.future);
  if (conversations.isEmpty) return const [];
  return reader.load(conversations, normalizer);
});
