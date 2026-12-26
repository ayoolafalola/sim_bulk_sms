import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../app/sending_providers.dart';
import '../account/account_controller.dart';
import '../replies/reply_providers.dart';
import '../workspaces/workspace_api.dart';
import '../workspaces/workspace_store.dart';
import 'inbound_forwarder.dart';
import 'organization_links.dart';

final organizationLinksProvider = Provider((ref) => OrganizationLinks(
      db: ref.watch(databaseProvider),
      transport: ContactsOrgLinksTransport(ref.watch(contactsPlusAuthProvider)),
    ));

/// Bumped when links or workspaces change, so their screens reload from the phone.
final orgVersionProvider = StateProvider<int>((ref) => 0);

/// This phone's organisation links as stored (shown before they refresh).
final orgLinksProvider = FutureProvider<List<OrgLink>>((ref) {
  ref.watch(orgVersionProvider);
  return ref.watch(organizationLinksProvider).cached();
});

final inboundForwarderProvider = Provider((ref) => InboundForwarder(
      db: ref.watch(databaseProvider),
      links: ref.watch(organizationLinksProvider),
      messages: ref.watch(messagesServiceProvider),
      region: () async => (await ref.read(settingsRepositoryProvider).load()).defaultRegion,
      sims: () async {
        try {
          return await ref.read(smsServiceProvider).getAvailableSubscriptions();
        } catch (_) {
          return const [];
        }
      },
    ));

final workspaceStoreProvider = Provider((ref) => WorkspaceStore(ref.watch(databaseProvider)));

final workspaceTransportProvider =
    Provider<WorkspaceTransport>((ref) => ContactsWorkspaceTransport(ref.watch(contactsPlusAuthProvider)));

final workspaceSyncProvider = Provider(
    (ref) => WorkspaceSync(store: ref.watch(workspaceStoreProvider), transport: ref.watch(workspaceTransportProvider)));

/// The workspaces this member manages, as stored. Empty: no Workspaces area.
final workspacesProvider = FutureProvider<List<Workspace>>((ref) {
  ref.watch(orgVersionProvider);
  return ref.watch(workspaceStoreProvider).workspaces();
});

final workspaceRecordsProvider = FutureProvider.family<List<WorkspaceRecord>, ({String org, String kind})>((ref, k) {
  ref.watch(orgVersionProvider);
  return ref.watch(workspaceStoreProvider).records(k.org, k.kind);
});

final organizationsControllerProvider = Provider((ref) => OrganizationsController(ref));

/// Background work for organisations, while the app runs: keeps links and
/// the shareable numbers current (at least daily, and on a push), shares
/// replies, and keeps workspaces in step.
class OrganizationsController {
  OrganizationsController(this._ref);
  final Ref _ref;
  bool _busy = false;

  bool get _signedIn => _ref.read(accountProvider).valueOrNull != null;

  void _changed() => _ref.read(orgVersionProvider.notifier).state++;

  /// On open, return and every few minutes. [refreshLinks]: an
  /// `organization_link` push or a reply that might be shareable now.
  Future<void> run({bool refreshLinks = false}) async {
    if (_busy) return;
    if (!_signedIn) return _applyStops();
    _busy = true;
    try {
      final links = _ref.read(organizationLinksProvider);
      try {
        refreshLinks ? await links.refresh() : await links.refreshIfStale();
        _changed();
      } catch (_) {/* the stored list still filters */}
      await shareReplies();
    } finally {
      _busy = false;
    }
  }

  /// A text arrived (or the queue has some waiting): share what may be shared.
  Future<void> shareReplies() async {
    await _applyStops();
    if (!_signedIn) return;
    try {
      await _ref.read(inboundForwarderProvider).share();
    } catch (_) {/* the phone's messages can't be read, or Contacts++ reached, now: next time */}
  }

  /// Someone replied STOP to a campaign: this phone's campaigns leave them out.
  Future<void> _applyStops() async {
    try {
      if (await _ref.read(replyStopsProvider).apply() > 0) _ref.read(dataVersionProvider.notifier).state++;
    } catch (_) {/* the phone's messages can't be read now: next time */}
  }

  /// Refreshes the workspace list, then syncs [org] (or every one).
  Future<void> syncWorkspaces({String? org}) async {
    if (!_signedIn) return;
    final sync = _ref.read(workspaceSyncProvider);
    try {
      final list = await sync.refreshList();
      _changed();
      for (final w in list) {
        if (w.enabled && (org == null || w.id == org)) await sync.sync(w.id);
      }
    } catch (_) {
      // Shown from the phone until the next try.
    } finally {
      _changed();
    }
  }
}
