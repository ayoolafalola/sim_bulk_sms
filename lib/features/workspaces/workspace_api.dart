import '../../platform/contacts_plus/contacts_plus_api.dart';
import '../../platform/contacts_plus/contacts_plus_auth.dart';
import '../backup/backup_sync.dart' show SyncRecord;

/// An organisation's shared Messages++ workspace (PRODUCT_SPEC §14.3.14), as
/// this member sees it.
class Workspace {
  const Workspace({
    required this.id,
    required this.name,
    required this.access,
    this.logoUrl,
    this.enabled = false,
    this.premium = false,
    this.units = const [],
    this.approval = false,
    this.phones = 0,
    this.unread = 0,
  });

  final String id, name;

  /// admin, communications, membership or lead.
  final String access;
  final String? logoUrl;
  final bool enabled, premium, approval;

  /// The units a unit lead leads.
  final List<String> units;
  final int phones, unread;

  bool get isAdmin => access == 'admin';
  bool get canCampaign => const {'admin', 'communications', 'lead'}.contains(access);
  bool get canGroups => const {'admin', 'communications', 'membership'}.contains(access);
  bool get canTemplates => const {'admin', 'communications', 'lead'}.contains(access);
  bool get canInbox => canCampaign;

  Workspace copyWith({bool? enabled, bool? approval}) => Workspace(
        id: id,
        name: name,
        access: access,
        logoUrl: logoUrl,
        enabled: enabled ?? this.enabled,
        premium: premium,
        units: units,
        approval: approval ?? this.approval,
        phones: phones,
        unread: unread,
      );

  static Workspace fromJson(Map<dynamic, dynamic> j) => Workspace(
        id: '${j['id']}',
        name: '${j['name'] ?? ''}',
        access: '${j['access'] ?? 'membership'}',
        logoUrl: j['logo_url'] as String?,
        enabled: j['enabled'] == true,
        premium: j['premium'] == true,
        units: [for (final u in (j['units'] as List? ?? const [])) '$u'],
        approval: j['approval'] == true,
        phones: (j['phones'] as num?)?.toInt() ?? 0,
        unread: (j['unread'] as num?)?.toInt() ?? 0,
      );
}

/// Someone a campaign can be for: a name and how they are reached, never a number.
class WorkspacePerson {
  const WorkspacePerson({required this.id, required this.name, this.member = false, this.channel});
  final String id, name;
  final bool member;
  final String? channel;
}

class WorkspaceOption {
  const WorkspaceOption(this.id, this.name);
  final String id, name;
}

class PeoplePage {
  const PeoplePage({required this.people, this.nextPage, this.units = const [], this.types = const []});
  final List<WorkspacePerson> people;
  final int? nextPage;
  final List<WorkspaceOption> units, types;
}

/// Talks to Contacts++ for the shared workspaces. Abstract for tests.
abstract interface class WorkspaceTransport {
  Future<List<Workspace>> list();
  Future<Workspace?> configure(String org, {bool? enabled, bool? approval});
  Future<({List<SyncRecord> records, int cursor, bool hasMore, Map<String, String?> by})> pull(String org, int since);
  Future<int> push(String org, List<SyncRecord> records);
  Future<PeoplePage> people(String org, {String search = '', int page = 1});
  Future<({int members, int list})> audienceCount(String org, Map<String, dynamic> audience);
  Future<Map<String, dynamic>> send(String org, String plan);
  Future<Map<String, dynamic>> approve(String org, String plan);
  Future<Map<String, dynamic>?> report(String org, String plan);
  Future<void> retry(String org, String plan);
  Future<Map<String, dynamic>> inbox(String org, {String? before});
  Future<Map<String, dynamic>> thread(String org, String thread);
  Future<void> reply(String org, String thread, String body);
  Future<Map<String, dynamic>> activity(String org, {String? before});
}

class ContactsWorkspaceTransport implements WorkspaceTransport {
  ContactsWorkspaceTransport(this._auth);
  final ContactsPlusAuth _auth;

  Future<String> _token() async =>
      await _auth.accessToken() ?? (throw const ContactsPlusException('Sign in to Contacts++ first.', statusCode: 401));

  String _base(String org) => '/messages-plus/workspaces/$org';

  Future<Map<String, dynamic>> _get(String path) async =>
      ((await _auth.api.get(path, token: await _token()))['data'] as Map).cast<String, dynamic>();

  Future<Map<String, dynamic>> _post(String path, Map<String, dynamic> body) async =>
      ((await _auth.api.post(path, body, token: await _token()))['data'] as Map).cast<String, dynamic>();

  String _q(Map<String, String?> q) {
    final kept = {
      for (final e in q.entries)
        if (e.value != null && e.value!.isNotEmpty) e.key: e.value!
    };
    return kept.isEmpty ? '' : '?${Uri(queryParameters: kept).query}';
  }

  @override
  Future<List<Workspace>> list() async => [
        for (final w in ((await _get('/messages-plus/workspaces'))['workspaces'] as List).cast<Map>())
          Workspace.fromJson(w)
      ];

  @override
  Future<Workspace?> configure(String org, {bool? enabled, bool? approval}) async {
    final data = ((await _auth.api.put(
        _base(org), {if (enabled != null) 'enabled': enabled, if (approval != null) 'approval': approval},
        token: await _token()))['data'] as Map)['workspace'];
    return data is Map && data.isNotEmpty ? Workspace.fromJson(data) : null;
  }

  @override
  Future<({List<SyncRecord> records, int cursor, bool hasMore, Map<String, String?> by})> pull(
      String org, int since) async {
    final data = await _get('${_base(org)}/sync?since=$since');
    final raw = (data['records'] as List).cast<Map>();
    return (
      records: [for (final r in raw) SyncRecord.fromJson(r)],
      cursor: (data['cursor'] as num).toInt(),
      hasMore: data['has_more'] == true,
      by: {for (final r in raw) '${r['kind']}/${r['key']}': r['updated_by'] as String?},
    );
  }

  @override
  Future<int> push(String org, List<SyncRecord> records) async => ((await _post('${_base(org)}/sync', {
        'records': [for (final r in records) r.toJson()]
      }))['cursor'] as num)
          .toInt();

  @override
  Future<PeoplePage> people(String org, {String search = '', int page = 1}) async {
    final d = await _get('${_base(org)}/people${_q({'search': search.trim(), 'page': page > 1 ? '$page' : null})}');
    List<WorkspaceOption> options(Object? list) =>
        [for (final o in (list as List? ?? const []).cast<Map>()) WorkspaceOption('${o['id']}', '${o['name'] ?? ''}')];
    return PeoplePage(
      people: [
        for (final p in (d['people'] as List? ?? const []).cast<Map>())
          WorkspacePerson(
              id: '${p['id']}',
              name: '${p['name'] ?? ''}',
              member: p['member'] == true,
              channel: p['channel'] as String?),
      ],
      nextPage: (d['next_page'] as num?)?.toInt(),
      units: options(d['units']),
      types: options(d['types']),
    );
  }

  @override
  Future<({int members, int list})> audienceCount(String org, Map<String, dynamic> audience) async {
    final d = await _post('${_base(org)}/audience-count', {'audience': audience});
    return (members: (d['members'] as num?)?.toInt() ?? 0, list: (d['list'] as num?)?.toInt() ?? 0);
  }

  @override
  Future<Map<String, dynamic>> send(String org, String plan) => _post('${_base(org)}/campaigns/$plan/send', const {});

  @override
  Future<Map<String, dynamic>> approve(String org, String plan) =>
      _post('${_base(org)}/campaigns/$plan/approve', const {});

  @override
  Future<Map<String, dynamic>?> report(String org, String plan) async =>
      ((await _get('${_base(org)}/campaigns/$plan/report'))['report'] as Map?)?.cast<String, dynamic>();

  @override
  Future<void> retry(String org, String plan) => _post('${_base(org)}/campaigns/$plan/retry', const {});

  @override
  Future<Map<String, dynamic>> inbox(String org, {String? before}) =>
      _get('${_base(org)}/inbox${_q({'before': before})}');

  @override
  Future<Map<String, dynamic>> thread(String org, String thread) => _get('${_base(org)}/inbox/$thread');

  @override
  Future<void> reply(String org, String thread, String body) => _post('${_base(org)}/inbox/$thread', {'body': body});

  @override
  Future<Map<String, dynamic>> activity(String org, {String? before}) =>
      _get('${_base(org)}/activity${_q({'before': before})}');
}
