/// Database schema, kept as ordered migration scripts.
///
/// Conventions that hold everywhere in this file:
///  * timestamps are INTEGER epoch-millis in UTC,
///  * booleans are INTEGER 0/1,
///  * ids are TEXT (ULID-like, sortable by creation),
///  * structured payloads are TEXT holding canonical JSON,
///  * every child row carries `story_id` when it is story-scoped, so deleting a
///    story is a single cascade instead of a traversal.
library;

/// Bump this and append a [kMigrations] entry when changing DDL.
const int kSchemaVersion = 11;

/// Sentinel `story_id` for art that belongs to no story: character portraits
/// and world/story covers generated from an editor screen.
///
/// Grants and audits are keyed by story, so a library-level generation needs a
/// stable key that is not a real story row. It deliberately is **not** a
/// foreign key into `stories`: a portrait generated before any story exists must
/// keep its grant, and `ON DELETE CASCADE` from a story must never take it out.
const String kLibraryScope = '__library__';

class Migration {
  const Migration(this.version, this.name, this.statements);

  final int version;
  final String name;
  final List<String> statements;
}

const List<Migration> kMigrations = <Migration>[
  Migration(1, 'initial', <String>[
    // ---------------------------------------------------------------- worlds
    '''
    CREATE TABLE worlds (
      id TEXT PRIMARY KEY,
      title TEXT NOT NULL,
      premise TEXT NOT NULL DEFAULT '',
      setting TEXT NOT NULL DEFAULT '',
      rules TEXT NOT NULL DEFAULT '',
      tone TEXT NOT NULL DEFAULT '',
      cover_path TEXT,
      status TEXT NOT NULL DEFAULT 'active',
      extra TEXT NOT NULL DEFAULT '{}',
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_worlds_updated ON worlds(updated_at DESC)',
    '''
    CREATE TABLE characters (
      id TEXT PRIMARY KEY,
      world_id TEXT NOT NULL REFERENCES worlds(id) ON DELETE CASCADE,
      name TEXT NOT NULL,
      role TEXT NOT NULL DEFAULT '',
      persona TEXT NOT NULL DEFAULT '',
      speech_style TEXT NOT NULL DEFAULT '',
      appearance TEXT NOT NULL DEFAULT '',
      background TEXT NOT NULL DEFAULT '',
      goals TEXT NOT NULL DEFAULT '[]',
      forbidden TEXT NOT NULL DEFAULT '[]',
      sort_order INTEGER NOT NULL DEFAULT 0,
      is_narrator INTEGER NOT NULL DEFAULT 0,
      status TEXT NOT NULL DEFAULT 'active',
      avatar_path TEXT,
      extra TEXT NOT NULL DEFAULT '{}'
    )
    ''',
    'CREATE INDEX idx_characters_world ON characters(world_id, sort_order)',
    '''
    CREATE TABLE personas (
      id TEXT PRIMARY KEY,
      world_id TEXT NOT NULL REFERENCES worlds(id) ON DELETE CASCADE,
      name TEXT NOT NULL,
      description TEXT NOT NULL DEFAULT '',
      appearance TEXT NOT NULL DEFAULT '',
      speech_style TEXT NOT NULL DEFAULT '',
      pronouns TEXT NOT NULL DEFAULT '',
      extra TEXT NOT NULL DEFAULT '{}'
    )
    ''',
    'CREATE INDEX idx_personas_world ON personas(world_id, name)',

    // ---------------------------------------------------------------- stories
    '''
    CREATE TABLE stories (
      id TEXT PRIMARY KEY,
      world_id TEXT NOT NULL REFERENCES worlds(id) ON DELETE CASCADE,
      title TEXT NOT NULL,
      synopsis TEXT NOT NULL DEFAULT '',
      persona_id TEXT NOT NULL DEFAULT '',
      active_branch_id TEXT,
      cover_path TEXT,
      status TEXT NOT NULL DEFAULT 'active',
      settings TEXT NOT NULL DEFAULT '{}',
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL,
      last_played_at INTEGER
    )
    ''',
    'CREATE INDEX idx_stories_world ON stories(world_id, updated_at DESC)',
    'CREATE INDEX idx_stories_played ON stories(last_played_at DESC)',
    '''
    CREATE TABLE branches (
      id TEXT PRIMARY KEY,
      story_id TEXT NOT NULL REFERENCES stories(id) ON DELETE CASCADE,
      name TEXT NOT NULL DEFAULT '',
      parent_branch_id TEXT,
      fork_message_id TEXT,
      head_version INTEGER NOT NULL DEFAULT 0,
      head_message_id TEXT,
      is_main INTEGER NOT NULL DEFAULT 0,
      archived INTEGER NOT NULL DEFAULT 0,
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE UNIQUE INDEX idx_branches_main ON branches(story_id) WHERE is_main = 1',
    'CREATE INDEX idx_branches_story ON branches(story_id, created_at)',

    // --------------------------------------------------------------- messages
    '''
    CREATE TABLE messages (
      id TEXT PRIMARY KEY,
      story_id TEXT NOT NULL REFERENCES stories(id) ON DELETE CASCADE,
      branch_id TEXT NOT NULL REFERENCES branches(id) ON DELETE CASCADE,
      seq INTEGER NOT NULL,
      role TEXT NOT NULL,
      kind TEXT NOT NULL DEFAULT 'text',
      content TEXT NOT NULL DEFAULT '',
      character_id TEXT,
      image_paths TEXT NOT NULL DEFAULT '[]',
      version INTEGER NOT NULL DEFAULT 0,
      turn_id TEXT,
      reply_to_id TEXT,
      edited INTEGER NOT NULL DEFAULT 0,
      deleted INTEGER NOT NULL DEFAULT 0,
      include_in_prompt INTEGER NOT NULL DEFAULT 1,
      meta TEXT NOT NULL DEFAULT '{}',
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE UNIQUE INDEX idx_messages_seq ON messages(branch_id, seq)',
    'CREATE INDEX idx_messages_story_time ON messages(story_id, created_at DESC)',
    'CREATE INDEX idx_messages_turn ON messages(turn_id)',
    '''
    CREATE TABLE message_revisions (
      id TEXT PRIMARY KEY,
      message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
      content TEXT NOT NULL,
      reason TEXT NOT NULL DEFAULT '',
      edited_by TEXT NOT NULL DEFAULT 'user',
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_revisions_message ON message_revisions(message_id, created_at)',

    // ------------------------------------------------------------------ turns
    '''
    CREATE TABLE turns (
      id TEXT PRIMARY KEY,
      story_id TEXT NOT NULL REFERENCES stories(id) ON DELETE CASCADE,
      branch_id TEXT NOT NULL REFERENCES branches(id) ON DELETE CASCADE,
      base_version INTEGER NOT NULL,
      status TEXT NOT NULL,
      player_message_id TEXT,
      message_ids TEXT NOT NULL DEFAULT '',
      request_id TEXT,
      prompt_tokens INTEGER NOT NULL DEFAULT 0,
      completion_tokens INTEGER NOT NULL DEFAULT 0,
      estimated INTEGER NOT NULL DEFAULT 1,
      trace_id TEXT,
      patch TEXT NOT NULL DEFAULT '',
      applied_patch INTEGER NOT NULL DEFAULT 0,
      failure_kind TEXT,
      failure_message TEXT,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_turns_branch ON turns(branch_id, created_at DESC)',
    'CREATE INDEX idx_turns_status ON turns(status)',
    'CREATE UNIQUE INDEX idx_turns_request ON turns(request_id) WHERE request_id IS NOT NULL',
    '''
    CREATE TABLE request_ledger (
      request_id TEXT PRIMARY KEY,
      story_id TEXT NOT NULL,
      payload_hash TEXT NOT NULL,
      turn_id TEXT NOT NULL,
      created_at INTEGER NOT NULL
    )
    ''',

    // ------------------------------------------------------------- story state
    '''
    CREATE TABLE state_snapshots (
      id TEXT PRIMARY KEY,
      story_id TEXT NOT NULL REFERENCES stories(id) ON DELETE CASCADE,
      branch_id TEXT NOT NULL REFERENCES branches(id) ON DELETE CASCADE,
      version INTEGER NOT NULL,
      seq INTEGER NOT NULL DEFAULT 0,
      revision INTEGER NOT NULL,
      state_json TEXT NOT NULL,
      reason TEXT NOT NULL DEFAULT 'turn',
      turn_id TEXT,
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_snapshots_branch ON state_snapshots(branch_id, version DESC)',
    'CREATE INDEX idx_snapshots_seq ON state_snapshots(branch_id, seq DESC)',
    '''
    CREATE TABLE state_patches (
      id TEXT PRIMARY KEY,
      story_id TEXT NOT NULL REFERENCES stories(id) ON DELETE CASCADE,
      branch_id TEXT NOT NULL REFERENCES branches(id) ON DELETE CASCADE,
      turn_id TEXT,
      base_revision INTEGER NOT NULL DEFAULT 0,
      result_revision INTEGER NOT NULL DEFAULT 0,
      ops_json TEXT NOT NULL DEFAULT '{}',
      validation TEXT NOT NULL DEFAULT '{}',
      applied INTEGER NOT NULL DEFAULT 0,
      source TEXT NOT NULL DEFAULT 'model',
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_patches_turn ON state_patches(turn_id)',
    'CREATE INDEX idx_patches_branch ON state_patches(branch_id, created_at DESC)',
    '''
    CREATE TABLE locked_facts (
      story_id TEXT NOT NULL REFERENCES stories(id) ON DELETE CASCADE,
      path TEXT NOT NULL,
      reason TEXT NOT NULL DEFAULT '',
      created_at INTEGER NOT NULL,
      PRIMARY KEY (story_id, path)
    )
    ''',

    // ----------------------------------------------------------------- memory
    '''
    CREATE TABLE memory_records (
      id TEXT PRIMARY KEY,
      story_id TEXT NOT NULL REFERENCES stories(id) ON DELETE CASCADE,
      branch_id TEXT,
      layer TEXT NOT NULL,
      cognition TEXT NOT NULL DEFAULT 'objective',
      character_id TEXT,
      content TEXT NOT NULL,
      importance INTEGER NOT NULL DEFAULT 3,
      pinned INTEGER NOT NULL DEFAULT 0,
      stale INTEGER NOT NULL DEFAULT 0,
      from_seq INTEGER,
      to_seq INTEGER,
      source_turn_id TEXT,
      tags TEXT NOT NULL DEFAULT '[]',
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_memory_story_layer ON memory_records(story_id, layer, importance DESC)',
    'CREATE INDEX idx_memory_seq ON memory_records(story_id, from_seq, to_seq)',
    '''
    CREATE TABLE lore_entries (
      id TEXT PRIMARY KEY,
      world_id TEXT NOT NULL REFERENCES worlds(id) ON DELETE CASCADE,
      story_id TEXT,
      title TEXT NOT NULL,
      content TEXT NOT NULL,
      keys TEXT NOT NULL DEFAULT '[]',
      priority INTEGER NOT NULL DEFAULT 3,
      enabled INTEGER NOT NULL DEFAULT 1,
      constant INTEGER NOT NULL DEFAULT 0,
      case_sensitive INTEGER NOT NULL DEFAULT 0
    )
    ''',
    'CREATE INDEX idx_lore_world ON lore_entries(world_id, priority DESC)',
    '''
    CREATE TABLE knowledge_entries (
      id TEXT PRIMARY KEY,
      story_id TEXT NOT NULL REFERENCES stories(id) ON DELETE CASCADE,
      character_id TEXT NOT NULL,
      subject TEXT NOT NULL DEFAULT '',
      statement TEXT NOT NULL,
      certainty REAL NOT NULL DEFAULT 1,
      known_since_seq INTEGER,
      secret INTEGER NOT NULL DEFAULT 0,
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_knowledge_char ON knowledge_entries(story_id, character_id)',

    // -------------------------------------------------------------- narrative
    '''
    CREATE TABLE narrative_threads (
      id TEXT PRIMARY KEY,
      story_id TEXT NOT NULL REFERENCES stories(id) ON DELETE CASCADE,
      branch_id TEXT,
      title TEXT NOT NULL,
      summary TEXT NOT NULL DEFAULT '',
      status TEXT NOT NULL DEFAULT 'active',
      priority INTEGER NOT NULL DEFAULT 3,
      opened_seq INTEGER,
      closed_seq INTEGER,
      stakes TEXT NOT NULL DEFAULT '',
      next_beat_hint TEXT NOT NULL DEFAULT '',
      tags TEXT NOT NULL DEFAULT '',
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_threads_story ON narrative_threads(story_id, status, priority DESC)',
    '''
    CREATE TABLE narrative_beats (
      id TEXT PRIMARY KEY,
      story_id TEXT NOT NULL REFERENCES stories(id) ON DELETE CASCADE,
      thread_id TEXT NOT NULL REFERENCES narrative_threads(id) ON DELETE CASCADE,
      kind TEXT NOT NULL DEFAULT 'setup',
      note TEXT NOT NULL DEFAULT '',
      seq INTEGER NOT NULL DEFAULT 0,
      turn_id TEXT,
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_beats_thread ON narrative_beats(thread_id, seq)',
    '''
    CREATE TABLE offscreen_events (
      id TEXT PRIMARY KEY,
      story_id TEXT NOT NULL REFERENCES stories(id) ON DELETE CASCADE,
      thread_id TEXT,
      actor_id TEXT,
      description TEXT NOT NULL,
      due_seq INTEGER NOT NULL DEFAULT 0,
      resolved INTEGER NOT NULL DEFAULT 0,
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_offscreen_due ON offscreen_events(story_id, resolved, due_seq)',

    // -------------------------------------------------------------- providers
    '''
    CREATE TABLE providers (
      id TEXT PRIMARY KEY,
      name TEXT NOT NULL,
      kind TEXT NOT NULL,
      base_url TEXT NOT NULL,
      secret_ref TEXT,
      default_model TEXT NOT NULL DEFAULT '',
      models TEXT NOT NULL DEFAULT '[]',
      capabilities TEXT NOT NULL DEFAULT '{}',
      timeout_ms INTEGER NOT NULL DEFAULT 120000,
      max_retries INTEGER NOT NULL DEFAULT 2,
      context_window INTEGER NOT NULL DEFAULT 8000,
      enabled INTEGER NOT NULL DEFAULT 1,
      extra_headers TEXT NOT NULL DEFAULT '{}',
      comfy TEXT NOT NULL DEFAULT '{}',
      last_checked_at INTEGER,
      last_check_ok INTEGER,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    )
    ''',
    '''
    CREATE TABLE provider_grants (
      story_id TEXT NOT NULL REFERENCES stories(id) ON DELETE CASCADE,
      provider_id TEXT NOT NULL REFERENCES providers(id) ON DELETE CASCADE,
      category TEXT NOT NULL,
      allowed INTEGER NOT NULL DEFAULT 0,
      updated_at INTEGER NOT NULL,
      PRIMARY KEY (story_id, provider_id, category)
    )
    ''',
    '''
    CREATE TABLE outbound_audit (
      id TEXT PRIMARY KEY,
      story_id TEXT NOT NULL,
      provider_id TEXT NOT NULL,
      category TEXT NOT NULL,
      turn_id TEXT,
      estimated_tokens INTEGER NOT NULL DEFAULT 0,
      model TEXT NOT NULL DEFAULT '',
      destination TEXT NOT NULL DEFAULT '',
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_audit_story ON outbound_audit(story_id, created_at DESC)',

    // ------------------------------------------------------- style and regexes
    '''
    CREATE TABLE style_profiles (
      id TEXT PRIMARY KEY,
      name TEXT NOT NULL,
      story_id TEXT,
      narrative_style TEXT NOT NULL DEFAULT '',
      dialogue_style TEXT NOT NULL DEFAULT '',
      scene_style TEXT NOT NULL DEFAULT '',
      pov TEXT NOT NULL DEFAULT 'secondPerson',
      tense TEXT NOT NULL DEFAULT 'present',
      sentence_rhythm TEXT NOT NULL DEFAULT '',
      banned_phrases TEXT NOT NULL DEFAULT '[]',
      samples TEXT NOT NULL DEFAULT '[]',
      is_default INTEGER NOT NULL DEFAULT 0,
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_styles_story ON style_profiles(story_id)',
    '''
    CREATE TABLE regex_rules (
      id TEXT PRIMARY KEY,
      story_id TEXT,
      name TEXT NOT NULL,
      pattern TEXT NOT NULL,
      replacement TEXT NOT NULL DEFAULT '',
      stage TEXT NOT NULL DEFAULT 'output',
      enabled INTEGER NOT NULL DEFAULT 1,
      order_no INTEGER NOT NULL DEFAULT 0,
      case_sensitive INTEGER NOT NULL DEFAULT 0,
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_regex_stage ON regex_rules(stage, order_no)',

    // ----------------------------------------------------------------- images
    '''
    CREATE TABLE images (
      id TEXT PRIMARY KEY,
      story_id TEXT,
      message_id TEXT,
      local_path TEXT NOT NULL,
      prompt TEXT NOT NULL DEFAULT '',
      negative_prompt TEXT NOT NULL DEFAULT '',
      provider_id TEXT,
      seed INTEGER,
      width INTEGER NOT NULL DEFAULT 0,
      height INTEGER NOT NULL DEFAULT 0,
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_images_story ON images(story_id, created_at DESC)',

    // ------------------------------------------------- derived artifact state
    '''
    CREATE TABLE derived_artifacts (
      id TEXT PRIMARY KEY,
      story_id TEXT NOT NULL REFERENCES stories(id) ON DELETE CASCADE,
      branch_id TEXT,
      kind TEXT NOT NULL,
      from_seq INTEGER NOT NULL DEFAULT 0,
      to_seq INTEGER NOT NULL DEFAULT 0,
      stale INTEGER NOT NULL DEFAULT 0,
      payload TEXT NOT NULL DEFAULT '',
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_derived_cover ON derived_artifacts(story_id, kind, from_seq, to_seq)',

    // ------------------------------------------------------------------- meta
    '''
    CREATE TABLE app_meta (
      key TEXT PRIMARY KEY,
      value TEXT NOT NULL
    )
    ''',
  ]),

  // ------------------------------------------------------------------ v2
  // Structured narration/dialogue segments, swipe candidates with their own
  // state snapshot, character speech samples, richer lore fields and the
  // tavern preset table. Every statement is additive: an existing v1 database
  // keeps all of its rows.
  Migration(2, 'segments_swipes_presets', <String>[
    // messages ---------------------------------------------------------------
    "ALTER TABLE messages ADD COLUMN segments TEXT NOT NULL DEFAULT '[]'",
    'ALTER TABLE messages ADD COLUMN active_swipe_index INTEGER NOT NULL DEFAULT 0',
    "ALTER TABLE messages ADD COLUMN reasoning TEXT NOT NULL DEFAULT ''",
    // characters -------------------------------------------------------------
    "ALTER TABLE characters ADD COLUMN speech_examples TEXT NOT NULL DEFAULT '[]'",
    'ALTER TABLE characters ADD COLUMN theme_color INTEGER',
    // lore -------------------------------------------------------------------
    "ALTER TABLE lore_entries ADD COLUMN secondary_keys TEXT NOT NULL DEFAULT '[]'",
    'ALTER TABLE lore_entries ADD COLUMN probability INTEGER NOT NULL DEFAULT 100',
    "ALTER TABLE lore_entries ADD COLUMN position TEXT NOT NULL DEFAULT 'after'",
    'ALTER TABLE lore_entries ADD COLUMN depth INTEGER NOT NULL DEFAULT 4',
    'ALTER TABLE lore_entries ADD COLUMN recursive INTEGER NOT NULL DEFAULT 1',
    // swipes -----------------------------------------------------------------
    '''
    CREATE TABLE message_swipes (
      id TEXT PRIMARY KEY,
      message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
      branch_id TEXT NOT NULL,
      swipe_index INTEGER NOT NULL,
      content TEXT NOT NULL DEFAULT '',
      segments TEXT NOT NULL DEFAULT '[]',
      reasoning TEXT NOT NULL DEFAULT '',
      state_patch_id TEXT,
      state_snapshot_id TEXT,
      turn_id TEXT,
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE UNIQUE INDEX idx_swipes_slot ON message_swipes(message_id, swipe_index)',
    'CREATE INDEX idx_swipes_message ON message_swipes(message_id, created_at)',
    // presets ----------------------------------------------------------------
    '''
    CREATE TABLE presets (
      id TEXT PRIMARY KEY,
      story_id TEXT,
      name TEXT NOT NULL,
      description TEXT NOT NULL DEFAULT '',
      blocks TEXT NOT NULL DEFAULT '[]',
      prefill TEXT NOT NULL DEFAULT '',
      authors_note TEXT NOT NULL DEFAULT '',
      authors_note_depth INTEGER NOT NULL DEFAULT 4,
      enabled INTEGER NOT NULL DEFAULT 1,
      is_default INTEGER NOT NULL DEFAULT 0,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_presets_story ON presets(story_id, is_default DESC)',
  ]),

  // ------------------------------------------------------------------ v3
  // Character-scoped (cross-story) memory, a unified art asset index on the
  // existing `images` table, installable plugins, durable image tasks and the
  // per-story switches that govern what a story inherits. Every statement is
  // additive; old rows are copied forward, never rewritten in place.
  Migration(3, 'shared_memory_assets_plugins_tasks', <String>[
    // --------------------------------------------------------- memory scope
    // `story_id` used to be non-null, which made "a shared fact" and "the story
    // currently reading it" the same column. The table is rebuilt so a shared
    // row can have no owning story at all while still naming where it came from.
    '''
    CREATE TABLE memory_records_v3 (
      id TEXT PRIMARY KEY,
      story_id TEXT REFERENCES stories(id) ON DELETE CASCADE,
      branch_id TEXT,
      layer TEXT NOT NULL,
      cognition TEXT NOT NULL DEFAULT 'objective',
      character_id TEXT,
      content TEXT NOT NULL,
      importance INTEGER NOT NULL DEFAULT 3,
      pinned INTEGER NOT NULL DEFAULT 0,
      stale INTEGER NOT NULL DEFAULT 0,
      from_seq INTEGER,
      to_seq INTEGER,
      source_turn_id TEXT,
      tags TEXT NOT NULL DEFAULT '[]',
      created_at INTEGER NOT NULL,
      scope TEXT NOT NULL DEFAULT 'story',
      owner_character_id TEXT,
      source_story_id TEXT REFERENCES stories(id) ON DELETE SET NULL,
      source_branch_id TEXT,
      source_message_id TEXT,
      status TEXT NOT NULL DEFAULT 'active',
      conflict_key TEXT,
      content_hash TEXT NOT NULL DEFAULT '',
      updated_at INTEGER NOT NULL DEFAULT 0
    )
    ''',
    '''
    INSERT INTO memory_records_v3(
      id, story_id, branch_id, layer, cognition, character_id, content, importance,
      pinned, stale, from_seq, to_seq, source_turn_id, tags, created_at,
      scope, owner_character_id, source_story_id, source_branch_id, source_message_id,
      status, conflict_key, content_hash, updated_at)
    SELECT id, story_id, branch_id, layer, cognition, character_id, content, importance,
      pinned, stale, from_seq, to_seq, source_turn_id, tags, created_at,
      'story', NULL, story_id, branch_id, NULL, 'active', NULL, '', created_at
    FROM memory_records
    ''',
    'DROP TABLE memory_records',
    'ALTER TABLE memory_records_v3 RENAME TO memory_records',
    'CREATE INDEX idx_memory_story_layer ON memory_records(story_id, layer, importance DESC)',
    'CREATE INDEX idx_memory_seq ON memory_records(story_id, from_seq, to_seq)',
    'CREATE INDEX idx_memory_shared_owner ON memory_records(owner_character_id, status, importance DESC)',
    'CREATE UNIQUE INDEX idx_memory_shared_unique ON memory_records(owner_character_id, content_hash) '
        "WHERE scope = 'character' AND content_hash != ''",
    'CREATE INDEX idx_memory_source_story ON memory_records(source_story_id)',
    // Per-story inheritance switch; absence means "inherit" (old behaviour is
    // preserved for every existing story).
    '''
    CREATE TABLE story_memory_prefs (
      story_id TEXT PRIMARY KEY REFERENCES stories(id) ON DELETE CASCADE,
      inherit_shared INTEGER NOT NULL DEFAULT 1,
      updated_at INTEGER NOT NULL
    )
    ''',
    // Excluding one shared fact from one story never touches the global row.
    '''
    CREATE TABLE memory_exclusions (
      story_id TEXT NOT NULL REFERENCES stories(id) ON DELETE CASCADE,
      memory_id TEXT NOT NULL REFERENCES memory_records(id) ON DELETE CASCADE,
      created_at INTEGER NOT NULL,
      PRIMARY KEY (story_id, memory_id)
    )
    ''',
    'CREATE INDEX idx_memory_exclusions_memory ON memory_exclusions(memory_id)',
    // A stable cross-world identity only exists when the user explicitly links
    // two characters; every card import starts as its own character.
    'ALTER TABLE characters ADD COLUMN identity_id TEXT',
    'CREATE INDEX idx_characters_identity ON characters(identity_id)',
    '''
    CREATE TABLE character_links (
      source_character_id TEXT PRIMARY KEY REFERENCES characters(id) ON DELETE CASCADE,
      identity_id TEXT NOT NULL,
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_character_links_identity ON character_links(identity_id)',

    // ------------------------------------------------------------ art assets
    // Extends the existing `images` table instead of adding a second gallery,
    // so every cover/avatar picker and every generated picture share one index.
    'ALTER TABLE images ADD COLUMN world_id TEXT',
    'ALTER TABLE images ADD COLUMN character_id TEXT',
    "ALTER TABLE images ADD COLUMN content_hash TEXT NOT NULL DEFAULT ''",
    "ALTER TABLE images ADD COLUMN mime TEXT NOT NULL DEFAULT ''",
    'ALTER TABLE images ADD COLUMN byte_size INTEGER NOT NULL DEFAULT 0',
    "ALTER TABLE images ADD COLUMN source_type TEXT NOT NULL DEFAULT 'generated'",
    "ALTER TABLE images ADD COLUMN model TEXT NOT NULL DEFAULT ''",
    "ALTER TABLE images ADD COLUMN mode TEXT NOT NULL DEFAULT 'text2img'",
    "ALTER TABLE images ADD COLUMN ref_asset_ids TEXT NOT NULL DEFAULT '[]'",
    "ALTER TABLE images ADD COLUMN tags TEXT NOT NULL DEFAULT '[]'",
    'ALTER TABLE images ADD COLUMN missing INTEGER NOT NULL DEFAULT 0',
    'ALTER TABLE images ADD COLUMN updated_at INTEGER NOT NULL DEFAULT 0',
    'UPDATE images SET world_id = (SELECT world_id FROM stories WHERE stories.id = images.story_id) '
        'WHERE world_id IS NULL AND story_id IS NOT NULL',
    'CREATE INDEX idx_images_world ON images(world_id, created_at DESC)',
    'CREATE INDEX idx_images_hash ON images(content_hash)',
    'CREATE INDEX idx_images_source ON images(source_type, created_at DESC)',
    '''
    CREATE TABLE art_refs (
      id TEXT PRIMARY KEY,
      asset_id TEXT NOT NULL REFERENCES images(id) ON DELETE CASCADE,
      kind TEXT NOT NULL,
      owner_id TEXT NOT NULL,
      created_at INTEGER NOT NULL,
      UNIQUE(kind, owner_id)
    )
    ''',
    'CREATE INDEX idx_art_refs_asset ON art_refs(asset_id)',
    'CREATE INDEX idx_art_refs_owner ON art_refs(kind, owner_id)',

    // --------------------------------------------------------------- plugins
    '''
    CREATE TABLE plugins (
      id TEXT PRIMARY KEY,
      name TEXT NOT NULL,
      version TEXT NOT NULL,
      api_version INTEGER NOT NULL DEFAULT 1,
      min_app_version TEXT NOT NULL DEFAULT '',
      author TEXT NOT NULL DEFAULT '',
      description TEXT NOT NULL DEFAULT '',
      permissions TEXT NOT NULL DEFAULT '[]',
      scope_type TEXT NOT NULL DEFAULT 'global',
      scope_id TEXT,
      enabled INTEGER NOT NULL DEFAULT 0,
      manifest TEXT NOT NULL DEFAULT '{}',
      package_path TEXT NOT NULL DEFAULT '',
      file_count INTEGER NOT NULL DEFAULT 0,
      byte_size INTEGER NOT NULL DEFAULT 0,
      last_error TEXT,
      installed_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_plugins_enabled ON plugins(enabled, scope_type, scope_id)',
    '''
    CREATE TABLE plugin_kv (
      plugin_id TEXT NOT NULL REFERENCES plugins(id) ON DELETE CASCADE,
      key TEXT NOT NULL,
      value TEXT NOT NULL DEFAULT '',
      updated_at INTEGER NOT NULL,
      PRIMARY KEY (plugin_id, key)
    )
    ''',
    '''
    CREATE TABLE plugin_logs (
      id TEXT PRIMARY KEY,
      plugin_id TEXT NOT NULL REFERENCES plugins(id) ON DELETE CASCADE,
      level TEXT NOT NULL DEFAULT 'info',
      message TEXT NOT NULL DEFAULT '',
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_plugin_logs_plugin ON plugin_logs(plugin_id, created_at DESC)',

    // ----------------------------------------------------------- image tasks
    '''
    CREATE TABLE image_tasks (
      id TEXT PRIMARY KEY,
      story_id TEXT REFERENCES stories(id) ON DELETE CASCADE,
      branch_id TEXT,
      provider_id TEXT,
      mode TEXT NOT NULL DEFAULT 'text2img',
      state TEXT NOT NULL DEFAULT 'draft',
      request TEXT NOT NULL DEFAULT '{}',
      prompt TEXT NOT NULL DEFAULT '',
      negative_prompt TEXT NOT NULL DEFAULT '',
      error_kind TEXT,
      error_message TEXT,
      asset_id TEXT,
      message_id TEXT,
      attempts INTEGER NOT NULL DEFAULT 0,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_image_tasks_story ON image_tasks(story_id, created_at DESC)',
    'CREATE INDEX idx_image_tasks_state ON image_tasks(state)',
  ]),

  // v4 — library-scope art.
  //
  // `provider_grants.story_id` used to be a foreign key into `stories`, which
  // made every outbound grant story-bound. Generating a character portrait or a
  // world cover from an editor screen has no story to attach to, so those
  // requests could not be authorised at all and the feature was unreachable.
  //
  // The table is rebuilt with a plain `story_id` column so the [kLibraryScope]
  // sentinel can be stored. Cascading on story delete is preserved explicitly in
  // `StoriesDao.deleteCascade`, which is the only path that removes a story.
  Migration(4, 'library_scope_grants', <String>[
    '''
    CREATE TABLE provider_grants_v4 (
      story_id TEXT NOT NULL,
      provider_id TEXT NOT NULL REFERENCES providers(id) ON DELETE CASCADE,
      category TEXT NOT NULL,
      allowed INTEGER NOT NULL DEFAULT 0,
      updated_at INTEGER NOT NULL,
      PRIMARY KEY (story_id, provider_id, category)
    )
    ''',
    '''
    INSERT INTO provider_grants_v4(story_id, provider_id, category, allowed, updated_at)
    SELECT story_id, provider_id, category, allowed, updated_at FROM provider_grants
    ''',
    'DROP TABLE provider_grants',
    'ALTER TABLE provider_grants_v4 RENAME TO provider_grants',
    'CREATE INDEX idx_grants_story ON provider_grants(story_id)',
  ]),

  // v5 — creation workshop. One resumable AI-interview session (conversation +
  // draft as canonical JSON). Additive: nothing existing is touched.
  Migration(5, 'workshop_session', <String>[
    '''
    CREATE TABLE workshop_sessions (
      id TEXT PRIMARY KEY,
      state TEXT NOT NULL DEFAULT '{}',
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    )
    ''',
  ]),

  // v6 — story outline. Free-text plan per story plus ordered plot nodes.
  // `completed_seq` ties a node's completion to the reply that finished it so
  // undo/swipe can roll the progress back with the transcript.
  Migration(6, 'story_outline', <String>[
    '''
    CREATE TABLE story_outlines (
      story_id TEXT PRIMARY KEY,
      text TEXT NOT NULL DEFAULT '',
      enabled INTEGER NOT NULL DEFAULT 1,
      updated_at INTEGER NOT NULL
    )
    ''',
    '''
    CREATE TABLE outline_nodes (
      id TEXT PRIMARY KEY,
      story_id TEXT NOT NULL,
      position INTEGER NOT NULL,
      title TEXT NOT NULL DEFAULT '',
      detail TEXT NOT NULL DEFAULT '',
      status TEXT NOT NULL DEFAULT 'pending',
      completed_seq INTEGER,
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_outline_nodes_story ON outline_nodes(story_id, position)',
  ]),

  // v7 — character canon weight and hard outline limits.
  //
  // Character importance (1..5) drives prompt ranking and group-chat turn
  // weighting; aliases let mentions and unified identities resolve to the same
  // character. Story outlines gain explicit min/max turns per node so completion
  // reports can be gated and overdue progress surfaced. World outline stays in
  // `worlds.extra['outlineTemplate']` (the key the workshop already writes), so
  // existing worlds/backups need no data rewrite.
  Migration(7, 'character_canon_outline_limits', <String>[
    'ALTER TABLE characters ADD COLUMN importance INTEGER NOT NULL DEFAULT 3',
    "ALTER TABLE characters ADD COLUMN aliases TEXT NOT NULL DEFAULT '[]'",
    'ALTER TABLE story_outlines ADD COLUMN min_turns INTEGER NOT NULL DEFAULT 0',
    'ALTER TABLE story_outlines ADD COLUMN max_turns INTEGER NOT NULL DEFAULT 0',
  ]),

  // v8 — full SillyTavern lorebook / embedded book compatibility.
  //
  // `character_id` links entries imported from a card's `character_book` back
  // to the card that owns them (world-level entries keep NULL), so exporting a
  // card can re-embed exactly its book. The remaining columns mirror the
  // matching fields SillyTavern stores in `extensions`: selective logic,
  // whole-word/case matching and insertion order.
  Migration(8, 'lore_v2_card_fields', <String>[
    'ALTER TABLE lore_entries ADD COLUMN insertion_order INTEGER NOT NULL DEFAULT 100',
    'ALTER TABLE lore_entries ADD COLUMN selective INTEGER NOT NULL DEFAULT 1',
    'ALTER TABLE lore_entries ADD COLUMN selective_logic INTEGER NOT NULL DEFAULT 0',
    'ALTER TABLE lore_entries ADD COLUMN match_whole_words INTEGER NOT NULL DEFAULT 0',
    'ALTER TABLE lore_entries ADD COLUMN character_id TEXT',
    'CREATE INDEX idx_lore_character ON lore_entries(character_id)',
  ]),

  // v9 — memory/context overhaul.
  //
  // Purely additive columns and indexes: existing rows keep working, old
  // backups restore with defaults, and no table is rebuilt. `meta_json` carries
  // structured summary payloads; `supersedes_id` links a newer canon fact to
  // the version it replaced; `trace_json` finally persists the generation trace
  // that `turns.trace_id` only named; lore source columns let card re-imports
  // clean up only the entries they previously owned.
  Migration(9, 'memory_context_trace_lore_sources', <String>[
    "ALTER TABLE memory_records ADD COLUMN meta_json TEXT NOT NULL DEFAULT '{}'",
    'ALTER TABLE memory_records ADD COLUMN supersedes_id TEXT',
    "ALTER TABLE turns ADD COLUMN trace_json TEXT NOT NULL DEFAULT ''",
    "ALTER TABLE lore_entries ADD COLUMN source_kind TEXT NOT NULL DEFAULT 'manual'",
    "ALTER TABLE lore_entries ADD COLUMN source_ref TEXT NOT NULL DEFAULT ''",
    'CREATE INDEX idx_memory_recall ON memory_records(story_id, branch_id, stale, layer, importance DESC)',
    'CREATE INDEX idx_memory_owner_recall ON memory_records(scope, owner_character_id, stale, layer, importance DESC)',
    'CREATE INDEX idx_memory_meta_story ON memory_records(story_id, branch_id, to_seq)',
  ]),

  // v10 — RP-OS five-layer upgrade.
  //
  // Purely additive: AI-proposed characters wait in `character_proposals`
  // until the reader accepts (or auto-intake is explicitly enabled), outline
  // nodes record which world-outline beat they serve, and turns store real
  // TTFT / total timing so cost and latency are queryable instead of only
  // living inside `trace_json`.
  Migration(10, 'proposals_outline_refs_turn_timing', <String>[
    '''
    CREATE TABLE character_proposals (
      id TEXT PRIMARY KEY,
      story_id TEXT NOT NULL REFERENCES stories(id) ON DELETE CASCADE,
      branch_id TEXT,
      turn_id TEXT,
      message_id TEXT,
      payload_json TEXT NOT NULL DEFAULT '{}',
      status TEXT NOT NULL DEFAULT 'pending',
      character_id TEXT,
      created_at INTEGER NOT NULL,
      resolved_at INTEGER
    )
    ''',
    'CREATE INDEX idx_cast_proposals_story ON character_proposals(story_id, status, created_at DESC)',
    'CREATE INDEX idx_cast_proposals_turn ON character_proposals(turn_id)',
    "ALTER TABLE outline_nodes ADD COLUMN world_ref TEXT NOT NULL DEFAULT ''",
    "ALTER TABLE outline_nodes ADD COLUMN source TEXT NOT NULL DEFAULT 'manual'",
    'ALTER TABLE turns ADD COLUMN ttft_ms INTEGER NOT NULL DEFAULT 0',
    'ALTER TABLE turns ADD COLUMN total_ms INTEGER NOT NULL DEFAULT 0',
  ]),

  // v11 — UX/RP overhaul data layer.
  //
  // Strictly additive: only CREATE TABLE, CREATE INDEX / CREATE UNIQUE INDEX and
  // ALTER TABLE ... ADD COLUMN (constant default or NULL). No existing row or
  // column value is rewritten. Custom status-card mappings are intentionally
  // stored in StorySettings.stateCardMappings (`stories.settings` JSON) instead
  // of a separate table so they share one per-story settings lifecycle. Lore
  // insertion order continues to reuse `lore_entries.insertion_order` (v8).
  Migration(11, 'ux_rp_overhaul_v11', <String>[
    // presets
    "ALTER TABLE presets ADD COLUMN prompt_order TEXT NOT NULL DEFAULT '[]'",
    "ALTER TABLE presets ADD COLUMN prompt_order_groups TEXT NOT NULL DEFAULT '{}'",
    "ALTER TABLE presets ADD COLUMN sampling_json TEXT NOT NULL DEFAULT '{}'",
    "ALTER TABLE presets ADD COLUMN raw_extensions TEXT NOT NULL DEFAULT '{}'",
    "ALTER TABLE presets ADD COLUMN source TEXT NOT NULL DEFAULT 'manual'",
    'ALTER TABLE presets ADD COLUMN revision INTEGER NOT NULL DEFAULT 1',
    // message_swipes
    'ALTER TABLE message_swipes ADD COLUMN patch_id TEXT',
    'ALTER TABLE message_swipes ADD COLUMN state_snapshot_seq INTEGER',
    "ALTER TABLE message_swipes ADD COLUMN meta TEXT NOT NULL DEFAULT '{}'",
    // turns
    'ALTER TABLE turns ADD COLUMN beat_id TEXT',
    "ALTER TABLE turns ADD COLUMN directive_note TEXT NOT NULL DEFAULT ''",
    "ALTER TABLE turns ADD COLUMN meta TEXT NOT NULL DEFAULT '{}'",
    'ALTER TABLE turns ADD COLUMN state_before_snapshot_id TEXT',
    // characters
    "ALTER TABLE characters ADD COLUMN card_json TEXT NOT NULL DEFAULT '{}'",
    // providers
    'ALTER TABLE providers ADD COLUMN stream_idle_timeout_ms INTEGER NOT NULL DEFAULT 60000',
    // regex_rules
    "ALTER TABLE regex_rules ADD COLUMN placement TEXT NOT NULL DEFAULT ''",
    'ALTER TABLE regex_rules ADD COLUMN prompt_only INTEGER NOT NULL DEFAULT 0',
    'ALTER TABLE regex_rules ADD COLUMN display_only INTEGER NOT NULL DEFAULT 0',
    'ALTER TABLE regex_rules ADD COLUMN min_depth INTEGER',
    'ALTER TABLE regex_rules ADD COLUMN max_depth INTEGER',
    'ALTER TABLE regex_rules ADD COLUMN run_on_edit INTEGER NOT NULL DEFAULT 0',
    'ALTER TABLE regex_rules ADD COLUMN substitute_regex INTEGER NOT NULL DEFAULT 0',
    "ALTER TABLE regex_rules ADD COLUMN source_json TEXT NOT NULL DEFAULT '{}'",
    // lore_entries (insertion_order is reused from v8, never re-added)
    'ALTER TABLE lore_entries ADD COLUMN use_regex INTEGER NOT NULL DEFAULT 0',
    "ALTER TABLE lore_entries ADD COLUMN injection_role TEXT NOT NULL DEFAULT 'system'",
    'ALTER TABLE lore_entries ADD COLUMN budget_protected INTEGER NOT NULL DEFAULT 0',

    // turn beats and their ordered speaker items
    '''
    CREATE TABLE turn_beats (
      id TEXT PRIMARY KEY,
      story_id TEXT NOT NULL REFERENCES stories(id) ON DELETE CASCADE,
      branch_id TEXT NOT NULL REFERENCES branches(id) ON DELETE CASCADE,
      user_message_id TEXT,
      base_version INTEGER NOT NULL DEFAULT 0,
      status TEXT NOT NULL DEFAULT 'running',
      plan_json TEXT NOT NULL DEFAULT '{}',
      last_error_kind TEXT,
      last_error_message TEXT,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_turn_beats_branch ON turn_beats(branch_id, updated_at DESC)',
    'CREATE INDEX idx_turn_beats_story ON turn_beats(story_id, status)',
    '''
    CREATE TABLE turn_beat_items (
      id TEXT PRIMARY KEY,
      beat_id TEXT NOT NULL REFERENCES turn_beats(id) ON DELETE CASCADE,
      position INTEGER NOT NULL,
      speaker_character_id TEXT,
      speaker_name TEXT NOT NULL DEFAULT '',
      status TEXT NOT NULL DEFAULT 'pending',
      turn_id TEXT,
      message_id TEXT,
      failure_message TEXT,
      updated_at INTEGER NOT NULL
    )
    ''',
    'CREATE UNIQUE INDEX idx_turn_beat_items_pos ON turn_beat_items(beat_id, position)',
    'CREATE INDEX idx_turn_beat_items_speaker ON turn_beat_items(speaker_character_id, status)',
    'CREATE INDEX idx_turn_beat_items_turn ON turn_beat_items(turn_id)',

    // progress events and branch-scoped variables
    '''
    CREATE TABLE progress_events (
      id TEXT PRIMARY KEY,
      story_id TEXT NOT NULL REFERENCES stories(id) ON DELETE CASCADE,
      branch_id TEXT NOT NULL REFERENCES branches(id) ON DELETE CASCADE,
      seq_anchor INTEGER NOT NULL DEFAULT 0,
      version_anchor INTEGER NOT NULL DEFAULT 0,
      turn_id TEXT,
      kind TEXT NOT NULL,
      payload_json TEXT NOT NULL DEFAULT '{}',
      inverse_json TEXT NOT NULL DEFAULT '{}',
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_progress_events_branch_seq ON progress_events(branch_id, seq_anchor)',
    'CREATE INDEX idx_progress_events_turn ON progress_events(turn_id)',
    '''
    CREATE TABLE branch_variables (
      branch_id TEXT NOT NULL REFERENCES branches(id) ON DELETE CASCADE,
      name TEXT NOT NULL,
      value_json TEXT NOT NULL DEFAULT 'null',
      updated_at INTEGER NOT NULL,
      PRIMARY KEY (branch_id, name)
    )
    ''',
    '''
    CREATE TABLE branch_variable_snapshots (
      id TEXT PRIMARY KEY,
      branch_id TEXT NOT NULL REFERENCES branches(id) ON DELETE CASCADE,
      seq_anchor INTEGER NOT NULL DEFAULT 0,
      version_anchor INTEGER NOT NULL DEFAULT 0,
      turn_id TEXT,
      variables_json TEXT NOT NULL DEFAULT '{}',
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_branch_variable_snapshots_branch_seq '
        'ON branch_variable_snapshots(branch_id, seq_anchor)',
    '''
    CREATE TABLE edit_undo_snapshots (
      id TEXT PRIMARY KEY,
      branch_id TEXT NOT NULL REFERENCES branches(id) ON DELETE CASCADE,
      created_at INTEGER NOT NULL,
      summary TEXT NOT NULL DEFAULT '',
      payload_json TEXT NOT NULL DEFAULT '{}'
    )
    ''',
    'CREATE INDEX idx_edit_undo_snapshots_branch_created '
        'ON edit_undo_snapshots(branch_id, created_at DESC)',

    // banned phrases (story_id FK is nullable so global rows stay independent)
    '''
    CREATE TABLE banned_phrases (
      id TEXT PRIMARY KEY,
      scope TEXT NOT NULL DEFAULT 'story',
      scope_id TEXT NOT NULL DEFAULT '',
      story_id TEXT REFERENCES stories(id) ON DELETE CASCADE,
      phrase TEXT NOT NULL,
      note TEXT NOT NULL DEFAULT '',
      enabled INTEGER NOT NULL DEFAULT 1,
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_banned_phrases_scope ON banned_phrases(scope, scope_id, enabled)',

    // Idempotent post-commit tasks keyed by a turn or beat id (no turns FK).
    '''
    CREATE TABLE turn_post_commit_tasks (
      turn_id TEXT NOT NULL,
      task_kind TEXT NOT NULL,
      status TEXT NOT NULL DEFAULT 'pending',
      attempts INTEGER NOT NULL DEFAULT 0,
      last_error TEXT,
      updated_at INTEGER NOT NULL,
      PRIMARY KEY (turn_id, task_kind)
    )
    ''',

    // Fact candidates and outline suggestions produced after generation.
    '''
    CREATE TABLE fact_candidates (
      id TEXT PRIMARY KEY,
      story_id TEXT NOT NULL REFERENCES stories(id) ON DELETE CASCADE,
      branch_id TEXT,
      turn_id TEXT,
      anchor_seq INTEGER NOT NULL DEFAULT 0,
      memory_id TEXT,
      statement TEXT NOT NULL DEFAULT '',
      proposed_ops_json TEXT NOT NULL DEFAULT '[]',
      status TEXT NOT NULL DEFAULT 'pending',
      created_at INTEGER NOT NULL
    )
    ''',
    'CREATE INDEX idx_fact_candidates_story_branch_status '
        'ON fact_candidates(story_id, branch_id, status)',
    '''
    CREATE TABLE outline_suggestions (
      id TEXT PRIMARY KEY,
      story_id TEXT NOT NULL REFERENCES stories(id) ON DELETE CASCADE,
      branch_id TEXT,
      turn_id TEXT,
      payload_json TEXT NOT NULL DEFAULT '{}',
      status TEXT NOT NULL DEFAULT 'pending',
      created_at INTEGER NOT NULL,
      resolved_at INTEGER
    )
    ''',
    'CREATE INDEX idx_outline_suggestions_story_status ON outline_suggestions(story_id, status)',
  ]),
];
