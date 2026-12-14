# shellcheck shell=bash
# Module claude : Claude Code (binaire natif de l'hôte, ~/.claude, ~/.claude.json).
# Montages statiques : compose.yml. Contrat des hooks : README, « Écrire un module ».

# Entrées de ~/.claude. Dans le conteneur, ~/.claude est un tmpfs (inscriptible, éphémère :
# verrous et fichiers temporaires de Claude Code) où _aisbx_mod_claude_args monte chaque entrée
# de l'hôte : en rw si elle figure ci-dessous, jamais si elle est masquée, en ro sinon.
# Une entrée apparue avec une mise à jour de Claude Code est donc en ro par défaut.
_AISBX_CLAUDE_RW_DIRS=(projects file-history backups plans session-env paste-cache debug child-logs cache transcripts)
_AISBX_CLAUDE_RW_FILES=(history.jsonl .last-cleanup .credentials.json)   # montés en rw s'ils existent
# Rouages des instances Claude de l'hôte (sockets, registre de sessions, jetons IDE) :
# jamais montés ; la sandbox en a ses propres versions, vides, dans le tmpfs.
_AISBX_CLAUDE_MASKED=(daemon bridge-spawn sessions ide ssh seed-admin .cc-writes shell-snapshots)

# Fichiers du projet lus ou exécutés par Claude Code sur l'hôte (audit)
_AISBX_WATCHED+=(.mcp.json .claude/settings.json .claude/settings.local.json)

aisbx-claude()     { _aisbx_mod_run claude claude "$@"; }
aisbx-claude-all() { _aisbx_mod_run claude claude --dangerously-skip-permissions "$@"; }

_aisbx_mod_claude_prepare() {
  local d
  mkdir -p "$HOME/.claude" || return 1
  for d in "${_AISBX_CLAUDE_RW_DIRS[@]}"; do
    [ -d "$HOME/.claude/$d" ] || mkdir -m 700 "$HOME/.claude/$d" || return 1
  done
  if [ -d "$HOME/.claude.json" ]; then
    _aisbx_err "~/.claude.json est un dossier (créé par Docker). Supprimez-le (rmdir ~/.claude.json) puis relancez."
    return 1
  fi
  [ -f "$HOME/.claude.json" ] || echo '{}' > "$HOME/.claude.json"
}

# Binaire, puis entrées de ~/.claude dans le tmpfs du conteneur (voir plus haut)
_aisbx_mod_claude_args() {
  _aisbx_bin_arg claude "$1" || return 1
  local f mode
  while IFS= read -r -d '' f; do
    _aisbx_in "$f" "${_AISBX_CLAUDE_MASKED[@]}" && continue
    [ -f "$HOME/.claude/$f" ] || [ -d "$HOME/.claude/$f" ] || continue   # ni socket, ni lien cassé
    case "$f" in
      *:*) _aisbx_warn "~/.claude/$f non monté (':' dans le nom)"; continue ;;
    esac
    mode=ro
    _aisbx_in "$f" "${_AISBX_CLAUDE_RW_DIRS[@]}" "${_AISBX_CLAUDE_RW_FILES[@]}" && mode=rw
    extra_args+=(-v "$HOME/.claude/$f:/home/dev/.claude/$f:$mode")
  done < <(find "$HOME/.claude" -mindepth 1 -maxdepth 1 -printf '%f\0')
}

_aisbx_mod_claude_fingerprint() {
  local mem
  find .claude/hooks -type f -exec sha256sum {} + 2>/dev/null
  # ~/.claude.json est en rw : seules les clés qui élargissent les droits des sessions
  # de l'hôte (le reste change à chaque session)
  printf '%s  ~/.claude.json[mcpServers,allowedTools,trust]\n' "$(
    jq -S '{u: .mcpServers, a: .enableAllProjectMcpServers,
            p: [(.projects // {}) | to_entries[] | {k: .key, m: .value.mcpServers, t: .value.allowedTools,
                e: .value.enabledMcpjsonServers, ea: .value.enableAllProjectMcpServers,
                tr: .value.hasTrustDialogAccepted}]}' \
      "$HOME/.claude.json" 2>/dev/null | sha256sum | cut -d' ' -f1)"
  # Mémoire Claude du projet : injectée dans les sessions de l'hôte
  mem="$HOME/.claude/projects/$(realpath "$PWD" | sed 's/[^a-zA-Z0-9]/-/g')/memory"
  find "$mem" -type f -exec sha256sum {} + 2>/dev/null
}

_aisbx_mod_claude_doctor() {
  _aisbx_doctor_bin claude
  [ -f "$HOME/.claude/.credentials.json" ] && echo "✓ Session Claude Code trouvée" \
    || echo "- ~/.claude/.credentials.json absent : connectez-vous à Claude Code sur WSL2"
}

# smoke.sh tourne dans la sandbox : on lui transmet la liste des dossiers masqués.
_aisbx_mod_claude_smoke_args() {
  printf '%s\n' -e "AISBX_MASKED_DIRS=$(IFS=,; echo "${_AISBX_CLAUDE_MASKED[*]}")"
}
