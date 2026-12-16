/// Schema v14: organisations (PRODUCT_SPEC §14.3.13–14 on the server).
///
/// - `org_links`: this phone's links to organisations that send their texts
///   from it, and `org_shareable`: the numbers whose replies it may share.
/// - `org_inbound_queue`: replies waiting to reach the organisation's shared
///   inbox (kept while offline, retried).
/// - `workspaces`, `workspace_records`, `workspace_cache`: the shared
///   workspaces this member manages. Kept apart from the member's own
///   campaigns, groups and contacts: nothing here touches them.
/// - `relay_links.organization_id`: which organisation a relayed text is for,
///   so pausing or unlinking stops its texts on this phone too.
const schemaV14 = <String>[
  '''CREATE TABLE org_links(
    id TEXT PRIMARY KEY,
    organization_id TEXT NOT NULL,
    organization_name TEXT NOT NULL,
    asked_by TEXT,
    sim TEXT,
    daily_limit INTEGER NOT NULL DEFAULT 200,
    confirmed INTEGER NOT NULL DEFAULT 0,
    paused INTEGER NOT NULL DEFAULT 0,
    share_all INTEGER NOT NULL DEFAULT 0,
    sent_today INTEGER NOT NULL DEFAULT 0,
    position INTEGER NOT NULL DEFAULT 0)''',
  '''CREATE TABLE org_shareable(
    organization_id TEXT NOT NULL,
    phone TEXT NOT NULL,
    PRIMARY KEY(organization_id, phone))''',
  '''CREATE TABLE org_inbound_queue(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    organization_id TEXT NOT NULL,
    sender TEXT NOT NULL,
    body TEXT NOT NULL,
    received_at TEXT NOT NULL,
    country_iso TEXT,
    attempts INTEGER NOT NULL DEFAULT 0,
    UNIQUE(organization_id, sender, received_at))''',
  'ALTER TABLE relay_links ADD COLUMN organization_id TEXT',
  'CREATE INDEX idx_relay_links_org ON relay_links(organization_id)',
  '''CREATE TABLE workspaces(
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    logo_url TEXT,
    enabled INTEGER NOT NULL DEFAULT 0,
    premium INTEGER NOT NULL DEFAULT 0,
    access TEXT NOT NULL,
    units TEXT,
    approval INTEGER NOT NULL DEFAULT 0,
    phones INTEGER NOT NULL DEFAULT 0,
    unread INTEGER NOT NULL DEFAULT 0,
    cursor INTEGER NOT NULL DEFAULT 0,
    position INTEGER NOT NULL DEFAULT 0)''',
  // data: the server's copy; local_data / local_deleted: a change made here
  // that hasn't reached the server yet (shown at once, undone if refused).
  '''CREATE TABLE workspace_records(
    organization_id TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    kind TEXT NOT NULL,
    record_key TEXT NOT NULL,
    data TEXT,
    deleted INTEGER NOT NULL DEFAULT 0,
    seq INTEGER NOT NULL DEFAULT 0,
    updated_at TEXT,
    updated_by TEXT,
    local_data TEXT,
    local_deleted INTEGER NOT NULL DEFAULT 0,
    pending INTEGER NOT NULL DEFAULT 0,
    error TEXT,
    PRIMARY KEY(organization_id, kind, record_key))''',
  // The first page of the inbox and activity, shown before they refresh.
  '''CREATE TABLE workspace_cache(
    organization_id TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    name TEXT NOT NULL,
    json TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    PRIMARY KEY(organization_id, name))''',
];
