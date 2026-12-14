// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// SQLite schema definitions (plan §5).
///
/// Two profiles live in one managed database file:
///
/// * **Portable `spec-0.4`** — upstream FS Specification v0.4 table
///   shapes, kept byte-compatible for interchange. Deliberately free of
///   extra constraints/triggers; the engine + verifier enforce the
///   invariants (plan §5.1). The optional upstream overlay tables
///   (`fs_whiteout`, `fs_origin`) are *recognized on import* (Phase 8)
///   but not created in managed databases.
/// * **Managed `efs_*`** — namespaced extensions for atomic batches,
///   handles/stages, TTL/binary KV, execution lifecycle, events,
///   request receipts, and COW branching (plan §5.2). `STRICT`
///   applies only to these project-owned tables.
///
/// The repository catalog DDL (§5.3) lives in a separate catalog
/// database applied by the Phase 8 repository layer.
///
/// Any change here requires a migration, an old-fixture test, and a plan
/// §5 update (AGENTS.md §9).
library;

/// Portable profile version emitted in `fs_config.schema_version`.
const String portableSchemaVersion = '0.4';

/// Default (and, until qualified otherwise, only) creation chunk size.
const int defaultChunkSize = 4096;

/// Root directory inode number. Root has mode `040755`, `nlink = 1`,
/// and no dentry.
const int rootIno = 1;

/// Root directory mode including type bits (`0040755` octal, decimal).
const int rootMode = 16877;

/// Current managed schema version (`efs_migration.version`).
/// v1: scaffold schema (no COW tables). v2 (Phase 9): adds
/// `efs_branch` + `efs_content_ref`.
const int managedSchemaVersion = 2;

/// `efs_space.profile` value for dense (non-COW) workspaces.
const String profileDense = 'dense';

/// `efs_space.profile` value for COW branch workspaces (Phase 9).
const String profileCow = 'cow';

/// Portable `spec-0.4` DDL, in creation order (parents before children
/// where foreign keys will later reference them).
const List<String> portableDdl = [
  'CREATE TABLE fs_config (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
  '''
CREATE TABLE fs_inode (
  ino INTEGER PRIMARY KEY AUTOINCREMENT,
  mode INTEGER NOT NULL,
  nlink INTEGER NOT NULL DEFAULT 0,
  uid INTEGER NOT NULL DEFAULT 0,
  gid INTEGER NOT NULL DEFAULT 0,
  size INTEGER NOT NULL DEFAULT 0,
  atime INTEGER NOT NULL, mtime INTEGER NOT NULL, ctime INTEGER NOT NULL,
  rdev INTEGER NOT NULL DEFAULT 0,
  atime_nsec INTEGER NOT NULL DEFAULT 0,
  mtime_nsec INTEGER NOT NULL DEFAULT 0,
  ctime_nsec INTEGER NOT NULL DEFAULT 0
)''',
  '''
CREATE TABLE fs_dentry (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name TEXT NOT NULL, parent_ino INTEGER NOT NULL, ino INTEGER NOT NULL,
  UNIQUE (parent_ino, name)
)''',
  'CREATE INDEX idx_fs_dentry_parent ON fs_dentry(parent_ino, name)',
  '''
CREATE TABLE fs_data (
  ino INTEGER NOT NULL, chunk_index INTEGER NOT NULL, data BLOB NOT NULL,
  PRIMARY KEY (ino, chunk_index)
)''',
  'CREATE TABLE fs_symlink (ino INTEGER PRIMARY KEY, target TEXT NOT NULL)',
  '''
CREATE TABLE kv_store (
  key TEXT PRIMARY KEY, value TEXT NOT NULL,
  created_at INTEGER DEFAULT (unixepoch()),
  updated_at INTEGER DEFAULT (unixepoch())
)''',
  'CREATE INDEX idx_kv_store_created_at ON kv_store(created_at)',
  '''
CREATE TABLE tool_calls (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name TEXT NOT NULL, parameters TEXT, result TEXT, error TEXT,
  started_at INTEGER NOT NULL, completed_at INTEGER NOT NULL,
  duration_ms INTEGER NOT NULL
)''',
  'CREATE INDEX idx_tool_calls_name ON tool_calls(name)',
  'CREATE INDEX idx_tool_calls_started_at ON tool_calls(started_at)',
];

/// COW branch DDL (schema v2, plan §5.2/§9): a COW generation's
/// singleton base descriptor plus per-inode inherited byte ranges
/// into the immutable base snapshot artifact.
const List<String> cowDdl = [
  '''
CREATE TABLE efs_branch (
  singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
  base_snapshot_id TEXT NOT NULL, base_digest TEXT NOT NULL
) STRICT''',
  '''
CREATE TABLE efs_content_ref (
  ino INTEGER PRIMARY KEY REFERENCES fs_inode(ino) ON DELETE CASCADE,
  base_ino INTEGER NOT NULL CHECK (base_ino > 0),
  inherit_bytes INTEGER NOT NULL CHECK (inherit_bytes >= 0)
) STRICT''',
];

/// Managed `efs_*` extension DDL (plan §5.2, renamed per ADR-0001),
/// at the current schema version (includes [cowDdl]).
const List<String> managedDdl = [
  '''
CREATE TABLE efs_migration (
  version INTEGER PRIMARY KEY, applied_us INTEGER NOT NULL,
  migration_hash TEXT NOT NULL
) STRICT''',
  '''
CREATE TABLE efs_space (
  singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
  workspace_id TEXT NOT NULL, epoch TEXT NOT NULL,
  profile TEXT NOT NULL CHECK (profile IN ('dense','cow')),
  revision INTEGER NOT NULL CHECK (revision >= 0),
  event_floor INTEGER NOT NULL DEFAULT 0 CHECK (event_floor >= 0),
  logical_bytes INTEGER NOT NULL DEFAULT 0 CHECK (logical_bytes >= 0)
) STRICT''',
  '''
CREATE TABLE efs_inode_rev (
  ino INTEGER PRIMARY KEY REFERENCES fs_inode(ino) ON DELETE CASCADE,
  rev INTEGER NOT NULL CHECK (rev > 0)
) STRICT''',
  'CREATE INDEX efs_dentry_by_inode ON fs_dentry(ino)',
  '''
CREATE TABLE efs_stage (
  stage_id TEXT PRIMARY KEY,
  root_ino INTEGER NOT NULL UNIQUE REFERENCES fs_inode(ino),
  owner_id TEXT NOT NULL, created_us INTEGER NOT NULL,
  kind TEXT NOT NULL CHECK (kind IN ('file','tree'))
) STRICT''',
  '''
CREATE TABLE efs_kv_meta (
  key TEXT PRIMARY KEY REFERENCES kv_store(key) ON DELETE CASCADE,
  rev INTEGER NOT NULL CHECK (rev > 0), expires_us INTEGER
) STRICT''',
  '''
CREATE INDEX efs_kv_expiry ON efs_kv_meta(expires_us)
  WHERE expires_us IS NOT NULL''',
  '''
CREATE TABLE efs_kv_extra (
  namespace TEXT NOT NULL CHECK (namespace <> ''),
  key TEXT NOT NULL,
  encoding TEXT NOT NULL CHECK (encoding IN ('json','binary')),
  value BLOB NOT NULL, rev INTEGER NOT NULL CHECK (rev > 0),
  created_us INTEGER NOT NULL, updated_us INTEGER NOT NULL, expires_us INTEGER,
  PRIMARY KEY(namespace, key)
) STRICT''',
  '''
CREATE INDEX efs_extra_expiry ON efs_kv_extra(expires_us)
  WHERE expires_us IS NOT NULL''',
  '''
CREATE TABLE efs_audit_order (
  seq INTEGER PRIMARY KEY AUTOINCREMENT
) STRICT''',
  '''
CREATE TABLE efs_run (
  id TEXT PRIMARY KEY, owner_id TEXT NOT NULL,
  agent_id TEXT NOT NULL, session_id TEXT NOT NULL,
  parent_run_id TEXT REFERENCES efs_run(id),
  started_us INTEGER NOT NULL,
  seq INTEGER NOT NULL UNIQUE REFERENCES efs_audit_order(seq)
) STRICT''',
  'CREATE INDEX efs_run_session ON efs_run(agent_id, session_id, seq)',
  '''
CREATE TABLE efs_run_end (
  run_id TEXT PRIMARY KEY REFERENCES efs_run(id),
  status TEXT NOT NULL CHECK (status IN ('succeeded','failed','cancelled','interrupted')),
  ended_us INTEGER NOT NULL, error_json TEXT,
  seq INTEGER NOT NULL UNIQUE REFERENCES efs_audit_order(seq)
) STRICT''',
  '''
CREATE TABLE efs_call (
  id TEXT PRIMARY KEY, run_id TEXT NOT NULL REFERENCES efs_run(id),
  parent_call_id TEXT REFERENCES efs_call(id),
  name TEXT NOT NULL, params_json TEXT, started_us INTEGER NOT NULL,
  seq INTEGER NOT NULL UNIQUE REFERENCES efs_audit_order(seq)
) STRICT''',
  'CREATE INDEX efs_call_run ON efs_call(run_id, seq)',
  'CREATE INDEX efs_call_name ON efs_call(name, seq)',
  '''
CREATE TABLE efs_call_end (
  call_id TEXT PRIMARY KEY REFERENCES efs_call(id),
  status TEXT NOT NULL CHECK (status IN ('succeeded','failed','cancelled','interrupted')),
  ended_us INTEGER NOT NULL,
  elapsed_us INTEGER CHECK (elapsed_us >= 0),
  result_json TEXT, error_json TEXT, usage_json TEXT,
  cost_minor_units INTEGER CHECK (cost_minor_units >= 0), currency TEXT,
  portable_id INTEGER UNIQUE REFERENCES tool_calls(id),
  seq INTEGER NOT NULL UNIQUE REFERENCES efs_audit_order(seq),
  CHECK (result_json IS NULL OR error_json IS NULL),
  CHECK ((cost_minor_units IS NULL) = (currency IS NULL))
) STRICT''',
  '''
CREATE TABLE efs_event (
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  tx_id TEXT NOT NULL, ordinal INTEGER NOT NULL CHECK (ordinal >= 0),
  time_us INTEGER NOT NULL,
  domain TEXT NOT NULL CHECK (domain IN ('fs','kv','workspace')),
  kind TEXT NOT NULL, subject TEXT, destination TEXT, inode INTEGER,
  call_id TEXT REFERENCES efs_call(id),
  UNIQUE (tx_id, ordinal)
) STRICT''',
  '''
CREATE TABLE efs_audit_change (
  call_id TEXT NOT NULL REFERENCES efs_call(id),
  tx_id TEXT NOT NULL, ordinal INTEGER NOT NULL, detail_json TEXT NOT NULL,
  PRIMARY KEY (call_id, tx_id, ordinal)
) STRICT''',
  '''
CREATE TABLE efs_request_receipt (
  client_id TEXT NOT NULL, request_id TEXT NOT NULL,
  fingerprint TEXT NOT NULL, result_json TEXT NOT NULL, expires_us INTEGER NOT NULL,
  PRIMARY KEY (client_id, request_id)
) STRICT''',
  'CREATE INDEX efs_receipt_expiry ON efs_request_receipt(expires_us)',
  ...cowDdl,
];

/// Forward migration v1 → v2 (Phase 9): adds the COW tables to an
/// existing managed database. Applied transactionally under
/// exclusive ownership at open (see `ManagedDatabase.open`).
const List<String> migration2Ddl = cowDdl;

/// Repository catalog DDL (plan §5.3) for the separate catalog database.
/// Defined now; applied by the Phase 8 repository layer. The catalog is
/// never enlisted in filesystem operation transactions.
const List<String> catalogDdl = [
  '''
CREATE TABLE efs_repo_migration (
  version INTEGER PRIMARY KEY, applied_us INTEGER NOT NULL,
  migration_hash TEXT NOT NULL
) STRICT''',
  '''
CREATE TABLE efs_repo_workspace (
  id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE, created_us INTEGER NOT NULL
) STRICT''',
  '''
CREATE TABLE efs_repo_snapshot (
  id TEXT PRIMARY KEY, workspace_id TEXT NOT NULL REFERENCES efs_repo_workspace(id),
  name TEXT NOT NULL, file_name TEXT NOT NULL UNIQUE,
  source_epoch TEXT NOT NULL, source_rev INTEGER NOT NULL,
  audit_seq INTEGER NOT NULL, captured_us INTEGER NOT NULL,
  byte_size INTEGER NOT NULL CHECK (byte_size >= 0), digest TEXT NOT NULL,
  state TEXT NOT NULL CHECK (state IN ('ready','deleting')),
  UNIQUE (workspace_id, name)
) STRICT''',
  '''
CREATE TABLE efs_repo_generation (
  id TEXT PRIMARY KEY, workspace_id TEXT NOT NULL REFERENCES efs_repo_workspace(id),
  file_name TEXT NOT NULL UNIQUE, created_us INTEGER NOT NULL,
  base_snapshot_id TEXT REFERENCES efs_repo_snapshot(id),
  UNIQUE (workspace_id, id)
) STRICT''',
  'CREATE INDEX efs_repo_generation_base ON efs_repo_generation(base_snapshot_id)',
  '''
CREATE TABLE efs_repo_head (
  workspace_id TEXT PRIMARY KEY, generation_id TEXT NOT NULL,
  FOREIGN KEY (workspace_id, generation_id)
    REFERENCES efs_repo_generation(workspace_id, id)
) STRICT''',
];
