#!/usr/bin/env bash
# cursor delivery plug — HYBRID: native stop hook (interactive, hard) + .mdc rule
# (headless/soft fallback). #131 shipped the .mdc rule; this adds Cursor's native
# JSON `stop` hook for deterministic interactive delivery: the always-apply .mdc
# rule is a soft instruction the model can skip (~78% in testing), whereas the
# stop hook fires every turn and {followup_message} injects (spike-verified on
# cursor-agent 2026.06.19). Both are written on `turn`; `off` removes both.
#
# Two files:
#   - rule file  (manifest hooks_file = .cursor/rules/agmsg.mdc): headless/fallback.
#   - hooks.json (.cursor/hooks.json, SHARED with the user's own hooks): native
#     stop hook. Because it is shared, MERGE (strip+add) our entry rather than
#     overwrite, and delete the file only if agmsg was its sole owner.
#
# Runs in delivery.sh's sourced context: resolve_hooks_file, SKILL_DIR,
# SKILL_NAME, agmsg_sqlite_mem, sql_readfile_path, prune_empty_hooks_file
# are all available.

# Cursor hooks.json uses a FLAT schema: {"version":1,"hooks":{"stop":[{"command":...}]}}
# (camelCase event, no nested matcher/hooks array), so the generic
# strip_agmsg_event_file/add_event_entry_file (Claude's nested schema) don't fit.
# These cursor-specific helpers match .command directly. readfile()/writefile()
# +byte-count validation mirror hooks-json.sh (#95/#143/#162).
_cursor_hooks_strip() {
  local path="$1" sql_path tmp tmp_sql wrote
  [ -f "$path" ] || return 0
  sql_path=$(sql_readfile_path "$path")
  tmp=$(mktemp "${TMPDIR:-/tmp}/agmsg.XXXXXX"); tmp_sql=$(sql_readfile_path "$tmp")
  wrote=$(agmsg_sqlite_mem "
    WITH src AS (SELECT readfile('$sql_path') AS j),
    out AS (SELECT coalesce(CASE
      WHEN json_extract(src.j, '\$.hooks.stop') IS NULL THEN src.j
      WHEN (SELECT count(*) FROM json_each(json_extract(src.j, '\$.hooks.stop')) AS s
            WHERE instr(coalesce(json_extract(s.value, '\$.command'), ''), '$SKILL_NAME') = 0) = 0
        THEN json_remove(src.j, '\$.hooks.stop')
      ELSE json_set(src.j, '\$.hooks.stop',
        (SELECT json_group_array(json(s.value))
         FROM json_each(json_extract(src.j, '\$.hooks.stop')) AS s
         WHERE instr(coalesce(json_extract(s.value, '\$.command'), ''), '$SKILL_NAME') = 0))
    END, '') AS blob FROM src)
    SELECT writefile('$tmp_sql', blob) = length(CAST(blob AS BLOB)) FROM out;
  ") || { rm -f "$tmp"; return 1; }
  [ "$wrote" = "1" ] || { rm -f "$tmp"; return 1; }
  mv "$tmp" "$path"
}

_cursor_hooks_add_stop() {
  local path="$1" cmd="$2" sql_path cmd_lit tmp tmp_sql wrote
  sql_path=$(sql_readfile_path "$path")
  cmd_lit=$(printf '%s' "$cmd" | sed "s/'/''/g")
  tmp=$(mktemp "${TMPDIR:-/tmp}/agmsg.XXXXXX"); tmp_sql=$(sql_readfile_path "$tmp")
  wrote=$(agmsg_sqlite_mem "
    WITH base AS (
      SELECT json_set(
        CASE WHEN json_extract(readfile('$sql_path'), '\$.hooks') IS NULL
             THEN json_set(readfile('$sql_path'), '\$.hooks', json('{}'))
             ELSE readfile('$sql_path') END,
        '\$.version', 1) AS s),
    out AS (SELECT CASE
      WHEN json_extract(s, '\$.hooks.stop') IS NULL
        THEN json_set(s, '\$.hooks.stop', json_array(json_object('command','$cmd_lit')))
      ELSE json_set(s, '\$.hooks.stop',
        (SELECT json_group_array(json(v.value)) FROM (
           SELECT value FROM json_each(json_extract(s, '\$.hooks.stop'))
           UNION ALL SELECT json_object('command','$cmd_lit')) v))
    END AS blob FROM base)
    SELECT writefile('$tmp_sql', blob) = length(CAST(blob AS BLOB)) FROM out;
  ") || { rm -f "$tmp"; return 1; }
  [ "$wrote" = "1" ] || { rm -f "$tmp"; return 1; }
  mv "$tmp" "$path"
}

agmsg_delivery_apply() {
  local type="$1" project="$2" mode="$3"
  local rule_file hooks_json cmd
  rule_file=$(resolve_hooks_file "$type" "$project")   # .cursor/rules/agmsg.mdc
  hooks_json="$project/.cursor/hooks.json"             # shared native-hook file
  cmd="'$SKILL_DIR/scripts/check-inbox.sh' '$type' '$project'"

  # Always start clean: remove our rule file and strip our stop entry.
  rm -f "$rule_file"
  _cursor_hooks_strip "$hooks_json"

  if [ "$mode" = "turn" ]; then
    # (a) .mdc always-apply rule — headless + soft fallback.
    mkdir -p "$(dirname "$rule_file")"
    cat <<EOF > "$rule_file"
---
alwaysApply: true
---
# agmsg Integration Rule

## PostToolUse
After each tool call, automatically check the agmsg inbox for unread messages.
- Command: $cmd
EOF
    # (b) native stop hook — deterministic interactive delivery (merge-safe).
    mkdir -p "$(dirname "$hooks_json")"
    [ -f "$hooks_json" ] || printf '{}' > "$hooks_json"
    _cursor_hooks_add_stop "$hooks_json" "$cmd"
  fi

  # After a strip emptied it (off), drop a now-ownerless hooks.json; keep it if
  # the user's own hooks survive. (On turn, hooks.stop is non-empty -> kept.)
  if [ -f "$hooks_json" ]; then
    prune_empty_hooks_file "$hooks_json"
    local rest
    rest=$(agmsg_sqlite_mem "SELECT CASE WHEN json_extract(readfile('$(sql_readfile_path "$hooks_json")'), '\$.hooks') IS NULL THEN 'empty' ELSE 'keep' END;" 2>/dev/null || echo keep)
    [ "$rest" = "empty" ] && rm -f "$hooks_json" || true
  fi
}
agmsg_delivery_status() { rulefile_status "$@"; }
