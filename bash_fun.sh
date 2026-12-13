# shellcheck shell=bash
# =============================================================================
# Commandes sbx-* de la sandbox IA. À sourcer depuis ~/.bashrc :
#   export SANDBOX_HOME="$HOME/Work/Sandbox"
#   source "$SANDBOX_HOME/bash_fun.sh"
#
# Variables d'environnement reconnues (par commande : SBX_SSH=1 sbx-claude) :
#   SBX_SSH=1         relaie l'agent SSH de WSL2 dans la sandbox
#   SBX_NET=open      accès Internet direct, sans proxy allowlist
#   SBX_MASK="…"      motifs de fichiers masqués (défaut : .env .env.* *.pem *.key *.p12 *.pfx), "none" pour désactiver
#   SBX_MEM, SBX_CPUS limites de ressources (défaut : 8g, 4)
#   SBX_RUN_ARGS="…"  options ajoutées à `docker compose run` (usage interne : sbx-root, sbx-doctor --smoke)
#
# Sommaire
#    1. Configuration                 listes de ~/.claude, fichiers surveillés
#    2. Utilitaires                   messages, identité du projet, garde-fous
#    3. Hôte                          sources des montages
#    4. Images                        image de base, image propre au projet
#    5. Session : Compose et contrôle
#    6. Session : montages dynamiques
#    7. Session : audit               fichiers exécutés ou lus par l'hôte
#    8. Session : proxy et refus
#    9. Lanceur                       _sbx_run
#   10. Configuration du projet       sandbox.yml (sbx-edit, sbx-init)
#   11. Commandes publiques           sbx-*
#
# Conventions
#   - sbx-*         commandes publiques ; _sbx_* et _SBX_* internes.
#   - Retour        0 = succès, 1 = erreur (message déjà affiché), sauf mention « Retour : ».
#   - Messages      sur stderr via _sbx_err / _sbx_warn ; stdout est réservé aux résultats.
#   - Répertoire    toutes les fonctions travaillent sur le projet courant ($PWD).
#   - Variables de session : déclarées en local par _sbx_run et visibles des fonctions
#     qu'il appelle (portée dynamique de bash). Chaque fonction concernée l'indique
#     par « Lit : » / « Écrit : ».
#       id conf proj        identifiant du projet, dossier de sa config, projet Compose (_sbx_run)
#       image allow_file    image de l'agent, allowlist du proxy        (_sbx_run, _sbx_project_image)
#       compose_args        fichiers -f de docker compose               (_sbx_run)
#       extra_args          -v / -e ajoutés à `compose run`             (_sbx_*_args)
# =============================================================================


# === 1. Configuration =========================================================

# Entrées de ~/.claude. Dans le conteneur, ~/.claude est un tmpfs (inscriptible, éphémère :
# verrous et fichiers temporaires de Claude Code) où _sbx_home_args monte chaque entrée de
# l'hôte : en rw si elle figure ci-dessous, jamais si elle est masquée, en ro sinon.
# Une entrée apparue avec une mise à jour de Claude Code est donc en ro par défaut.
_SBX_CLAUDE_RW_DIRS=(projects file-history backups plans session-env paste-cache debug child-logs cache transcripts)
_SBX_CLAUDE_RW_FILES=(history.jsonl .last-cleanup .credentials.json)   # montés en rw s'ils existent
# Rouages des instances Claude de l'hôte (sockets, registre de sessions, jetons IDE) :
# jamais montés ; la sandbox en a ses propres versions, vides, dans le tmpfs.
_SBX_CLAUDE_MASKED=(daemon bridge-spawn sessions ide ssh seed-admin .cc-writes shell-snapshots)
_SBX_PORTCTL_RO=(local-tools config.json)                              # recouverts en ro s'ils existent

# Fichiers du projet exécutés ou lus par l'hôte : empreinte avant/après chaque session
_SBX_WATCHED=(.git/config .mcp.json .claude/settings.json .claude/settings.local.json
              .vscode/tasks.json .vscode/settings.json .envrc .gitattributes)

# Repère de sandbox.yml après lequel sbx-init ajoute ses montages.
# Ne pas modifier la valeur : elle figure déjà dans les sandbox.yml existants.
_SBX_INIT_MARKER="# --- sandbox-init: répertoires supplémentaires ---"


# === 2. Utilitaires ===========================================================

_sbx_err()  { echo "[sbx] Erreur : $*" >&2; }
_sbx_warn() { echo "[sbx] $*" >&2; }

# _sbx_in <valeur> <élément…> : réussit si <valeur> est l'un des éléments.
_sbx_in() {
  local x="$1" e
  shift
  for e; do [ "$e" = "$x" ] && return 0; done
  return 1
}

# _sbx_tool_bin <outil>
#   Sortie : chemin réel du binaire de l'hôte (liens résolus), rien s'il est absent.
_sbx_tool_bin() {
  local bin
  bin="$(readlink -f "$(command -v "$1" 2>/dev/null)" 2>/dev/null)"
  [ -n "$bin" ] && [ -f "$bin" ] && echo "$bin"
}

# _sbx_image_label <image> <label>
#   Sortie : valeur du label (vide s'il n'est pas posé).  Retour : 1 si l'image est absente.
_sbx_image_label() {
  docker image inspect -f "{{ index .Config.Labels \"$2\" }}" "$1" 2>/dev/null
}

# _sbx_project_id
#   Sortie : <nom du dossier>-<sha6 du chemin>, ex. 02-tech-4fe95c.
#   Le hash distingue deux projets de même nom ; le nom rend projects/ lisible.
_sbx_project_id() {
  local root base
  root="$(realpath "$PWD")"
  base="$(basename "$root" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-')"
  printf '%s-%s' "${base:-root}" "$(printf '%s' "$root" | sha256sum | cut -c1-6)"
}

# Configuration du projet, hors du projet : l'agent ne peut pas la modifier.
_sbx_project_conf_dir() { echo "$SANDBOX_HOME/projects/$(_sbx_project_id)"; }

# _sbx_check_env
#   Garde-fous communs à toutes les commandes : SANDBOX_HOME valide, et projet
#   courant qui ne contient ni le dépôt de la sandbox ni $HOME.
_sbx_check_env() {
  if [ -z "$SANDBOX_HOME" ] || [ ! -f "$SANDBOX_HOME/docker-compose.base.yml" ]; then
    _sbx_err "SANDBOX_HOME doit pointer vers le dépôt de la sandbox (docker-compose.base.yml introuvable)."
    return 1
  fi
  local root home
  root="$(realpath "$PWD")"
  home="$(realpath "$SANDBOX_HOME")"
  # L'agent ne doit jamais pouvoir modifier la sandbox qui l'enferme.
  case "$home/" in
    "$root"/*)
      _sbx_err "le dépôt de la sandbox ($home) est dans le projet courant : l'agent pourrait le modifier. Lancez la sandbox depuis un autre dossier."
      return 1 ;;
  esac
  # Un projet qui contient $HOME exposerait ~/.claude, ~/.ssh… en écriture.
  case "$(realpath "$HOME")/" in
    "$root"/*)
      _sbx_err "le projet courant ($root) contient votre dossier personnel : lancez la sandbox depuis le dossier d'un projet."
      return 1 ;;
  esac
}


# === 3. Hôte ==================================================================

# _sbx_prepare_host
#   Crée chaque source montée qui manque. Sinon, Docker crée un dossier root à sa
#   place (un fichier devient un dossier), ou échoue sous un parent monté en ro.
_sbx_prepare_host() {
  local d
  mkdir -p "$HOME/.claude" "$HOME/.config/opencode" "$HOME/.local/share/opencode" \
           "$HOME/.local/state/opencode" "$HOME/.config/portctl" "$SANDBOX_HOME/state" || return 1
  for d in "${_SBX_CLAUDE_RW_DIRS[@]}"; do
    [ -d "$HOME/.claude/$d" ] || mkdir -m 700 "$HOME/.claude/$d" || return 1
  done
  if [ -d "$HOME/.claude.json" ]; then
    _sbx_err "~/.claude.json est un dossier (créé par Docker). Supprimez-le (rmdir ~/.claude.json) puis relancez."
    return 1
  fi
  [ -f "$HOME/.claude.json" ] || echo '{}' > "$HOME/.claude.json"
  [ -f "$HOME/.gitconfig" ] || touch "$HOME/.gitconfig"
  # known_hosts propre à la sandbox (rw) : l'agent ne peut pas altérer celui de l'hôte.
  if [ ! -f "$SANDBOX_HOME/state/known_hosts" ]; then
    if [ -f "$HOME/.ssh/known_hosts" ]; then
      cp "$HOME/.ssh/known_hosts" "$SANDBOX_HOME/state/known_hosts"
    else
      touch "$SANDBOX_HOME/state/known_hosts"
    fi
    chmod 600 "$SANDBOX_HOME/state/known_hosts"
  fi
}


# === 4. Images ================================================================
# ai-sandbox:latest   image de base (sbx-build), label sbx.dockerfile = hash du Dockerfile
# ai-sandbox:<id>     image du projet (_sbx_project_image), label sbx.project = clé de cache

_sbx_dockerfile_hash() { sha256sum "$SANDBOX_HOME/Dockerfile" | cut -c1-12; }

# _sbx_check_image
#   Retour : 0 = à jour, 1 = absente, 2 = obsolète (Dockerfile modifié depuis sbx-build).
_sbx_check_image() {
  local label
  if ! label="$(_sbx_image_label ai-sandbox:latest sbx.dockerfile)"; then
    _sbx_err "image ai-sandbox:latest absente. Lancez sbx-build."
    return 1
  fi
  [ "$label" = "$(_sbx_dockerfile_hash)" ] && return 0
  _sbx_warn "Image obsolète (Dockerfile modifié depuis la construction) : lancez sbx-build."
  return 2
}

# _sbx_packages_dockerfile <fichier packages>
#   Sortie : Dockerfile qui ajoute les paquets déclarés à ai-sandbox:latest.
#   Format du fichier (# = commentaire, plusieurs paquets par ligne) :
#     apt: ffmpeg poppler-utils
#     uv:  yt-dlp[default] trafilatura
#     npm: @mermaid-js/mermaid-cli
#   Chaque nom est validé par liste blanche de caractères : rien ne peut s'injecter
#   dans les commandes RUN générées. Toute ligne invalide est une erreur.
_sbx_packages_dockerfile() {
  local line kind items p apt=() uv=() npm=() n=0 bad=0
  # Regex en variables : en ERE, « ] » doit être le premier caractère de la classe.
  local re_apt='^[a-z0-9][a-z0-9+.-]*$' re_uv='^[][A-Za-z0-9._,=<>~!-]+$' re_npm='^[@A-Za-z0-9._/=<>~^-]+$'
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line="${line%%#*}"
    [[ "$line" =~ ^[[:space:]]*$ ]] && continue
    if [[ ! "$line" =~ ^[[:space:]]*(apt|uv|npm)[[:space:]]*:(.*)$ ]]; then
      _sbx_err "$1:$n : ligne attendue « apt: … », « uv: … » ou « npm: … »"; bad=1; continue
    fi
    kind="${BASH_REMATCH[1]}"
    read -r -a items <<< "${BASH_REMATCH[2]}"   # découpage sans expansion glob (yt-dlp[default])
    for p in "${items[@]}"; do
      case "$kind" in
        apt) [[ "$p" =~ $re_apt ]] && { apt+=("$p"); continue; } ;;
        uv)  [[ "$p" =~ $re_uv ]]  && { uv+=("$p");  continue; } ;;
        npm) [[ "$p" =~ $re_npm ]] && { npm+=("$p"); continue; } ;;
      esac
      _sbx_err "$1:$n : paquet $kind invalide : $p"; bad=1
    done
  done < "$1"
  [ "$bad" = 0 ] || return 1

  echo "FROM ai-sandbox:latest"
  echo "USER root"
  [ ${#apt[@]} -gt 0 ] && printf 'RUN apt-get update && apt-get install -y --no-install-recommends %s \\\n    && rm -rf /var/lib/apt/lists/*\n' "${apt[*]}"
  # Mêmes emplacements que les outils uv de l'image de base (voir Dockerfile)
  for p in "${uv[@]}"; do
    printf "RUN UV_TOOL_DIR=/opt/uv-tools UV_TOOL_BIN_DIR=/usr/local/bin UV_PYTHON_DOWNLOADS=never uv tool install --no-cache '%s'\n" "$p"
  done
  [ ${#npm[@]} -gt 0 ] && printf "RUN npm install -g --no-fund --no-audit %s && npm cache clean --force\n" "$(printf "'%s' " "${npm[@]}")"
  echo "USER dev"
}

# _sbx_project_image <conf> <id>
#   Construit ai-sandbox:<id> depuis <conf>/Dockerfile (prioritaire) ou <conf>/packages.
#   Clé de cache = Dockerfile effectif + Id de l'image de base : la construction n'a lieu
#   que si l'un des deux a changé.
#   Écrit : image (inchangée s'il n'y a ni Dockerfile ni packages).
_sbx_project_image() {
  local conf="$1" id="$2" df key
  if [ -f "$conf/Dockerfile" ]; then
    df="$(cat "$conf/Dockerfile")" || return 1
  elif [ -f "$conf/packages" ]; then
    df="$(_sbx_packages_dockerfile "$conf/packages")" || return 1
  else
    return 0
  fi
  key="$( { printf '%s\n' "$df"; docker image inspect -f '{{.Id}}' ai-sandbox:latest; } | sha256sum | cut -c1-12)"
  if [ "$(_sbx_image_label "ai-sandbox:$id" sbx.project)" != "$key" ]; then
    _sbx_warn "Construction de l'image du projet (ai-sandbox:$id)…"
    docker build -q --label sbx.project="$key" -t "ai-sandbox:$id" - <<< "$df" >/dev/null || return 1
  fi
  image="ai-sandbox:$id"
}


# === 5. Session : Compose et contrôle =========================================

# _sbx_compose <arguments de docker compose…>
#   docker compose avec les variables attendues par docker-compose.base.yml.
#   Lit : proj, compose_args, image, allow_file.
_sbx_compose() {
  SANDBOX_HOME="$SANDBOX_HOME" \
  PROJECT_DIR="$PWD" \
  HOST_UID="$(id -u)" \
  HOST_GID="$(id -g)" \
  SBX_IMAGE="$image" \
  SBX_ALLOW_FILE="$allow_file" \
    docker compose -p "$proj" "${compose_args[@]}" "$@"
}

# _sbx_check_config
#   Contrôle la configuration résolue par Compose (base + sandbox.yml du projet),
#   avant le lancement. Refuse le lancement si :
#     - durcissement (toujours) : privilèges, capabilities, espaces de noms de l'hôte,
#       montage du socket Docker, de $HOME ou du dépôt de la sandbox ;
#     - réseau (sauf SBX_NET=open) : l'agent pourrait sortir autrement que par le proxy.
#   Les montages ajoutés par le wrapper (extra_args) ne font pas partie de cette
#   configuration : ils sont construits ici, à partir de sources sûres.
#   Lit : conf (+ celles de _sbx_compose).
_sbx_check_config() {
  command -v jq >/dev/null 2>&1 || { _sbx_err "jq est requis sur l'hôte (sudo apt install jq)."; return 1; }
  local cfg problems net=1
  [ "${SBX_NET:-}" = open ] && net=0
  cfg="$(_sbx_compose config --format json 2>&1)" || { _sbx_err "docker compose config a échoué :"; echo "$cfg" >&2; return 1; }
  # Une ligne par problème ; $sbx et $sbxr = SANDBOX_HOME tel que saisi et résolu.
  problems="$(jq -r --argjson net "$net" \
      --arg home "$(realpath "$HOME")" \
      --arg sbx "${SANDBOX_HOME%/}" --arg sbxr "$(realpath "$SANDBOX_HOME")" '
    .services.agent as $a
    # --- Durcissement ---
    | (if $a.privileged == true then "privileged: true" else empty end),
      (if (($a.cap_add // []) | length) > 0 then "cap_add : \($a.cap_add | join(", "))" else empty end),
      (if (($a.cap_drop // []) | any(. == "ALL")) | not then "cap_drop ne contient plus ALL" else empty end),
      (if (($a.security_opt // []) | any(. == "no-new-privileges:true")) | not
         then "security_opt ne contient plus no-new-privileges:true" else empty end),
      ($a | to_entries[] | select((.key == "pid" or .key == "ipc" or .key == "userns_mode") and .value == "host")
         | "\(.key): host"),
      (if (($a.devices // []) | length) > 0 then "devices exposés à l’agent" else empty end),
      (($a.volumes // [])[] | select(.type == "bind") | .source as $s
         | if ($s | test("docker\\.sock$")) then "socket Docker monté (\($s))"
           elif ($home + "/" | startswith($s + "/")) then "montage de \($s) (contient $HOME)"
           elif ([$sbx, $sbxr] | any(. + "/" | startswith($s + "/"))) then "montage de \($s) (contient le dépôt de la sandbox)"
           elif ([$sbx, $sbxr] | any(. as $p | $s | startswith($p + "/"))) and ($s | endswith("/state/known_hosts") | not)
             then "montage de \($s) (dans le dépôt de la sandbox)"
           else empty end),
    # --- Réseau ---
      (if $net == 0 then empty else
        (if ($a.network_mode // "") != "" then "network_mode défini (\($a.network_mode))" else empty end),
        (if (($a.networks // {}) | keys) != ["sbx-internal"]
           then "réseaux de l’agent : \(($a.networks // {}) | keys | join(", ")) (attendu : sbx-internal seul)" else empty end),
        (if .networks["sbx-internal"].internal != true then "le réseau sbx-internal n’est pas internal: true" else empty end),
        (if ((.services.proxy.networks // {}) | has("sbx-internal")) | not then "le proxy n’est pas sur sbx-internal" else empty end),
        (if ($a.environment.HTTPS_PROXY // "") != "http://proxy:3128" or ($a.environment.HTTP_PROXY // "") != "http://proxy:3128"
           then "HTTP(S)_PROXY ne pointe pas vers http://proxy:3128" else empty end)
      end)
  ' <<< "$cfg")" || { _sbx_err "configuration Compose illisible par jq."; return 1; }
  [ -z "$problems" ] && return 0
  _sbx_err "configuration de la sandbox non sûre, lancement refusé :"
  sed 's/^/   - /' <<< "$problems" >&2
  echo "   Corrigez ${conf}/sandbox.yml (SBX_NET=open ne lève que les contrôles réseau)." >&2
  return 1
}


# === 6. Session : montages dynamiques =========================================
# Montages qui dépendent de l'hôte (binaires, fichiers présents ou non) : impossibles
# à exprimer dans docker-compose.base.yml. Toutes ces fonctions écrivent : extra_args.

# _sbx_bin_args <outil lancé>
#   Binaires natifs de l'hôte, en ro : un seul exemplaire, mis à jour hors de l'image.
#   Un outil absent n'est une erreur que s'il est celui qu'on lance.
_sbx_bin_args() {
  local tool bin
  for tool in claude opencode portctl; do
    if bin="$(_sbx_tool_bin "$tool")"; then
      extra_args+=(-v "$bin:/usr/local/bin/$tool:ro")
    elif [ "$1" = "$tool" ]; then
      _sbx_err "binaire natif '$tool' introuvable dans le PATH WSL2."
      return 1
    fi
  done
}

# _sbx_home_args
#   Entrées de ~/.claude dans le tmpfs du conteneur (voir § 1), configs portctl en ro,
#   config SSH et clés publiques en ro.
_sbx_home_args() {
  local f mode
  while IFS= read -r -d '' f; do
    _sbx_in "$f" "${_SBX_CLAUDE_MASKED[@]}" && continue
    [ -f "$HOME/.claude/$f" ] || [ -d "$HOME/.claude/$f" ] || continue   # ni socket, ni lien cassé
    case "$f" in
      *:*) _sbx_warn "~/.claude/$f non monté (':' dans le nom)"; continue ;;
    esac
    mode=ro
    _sbx_in "$f" "${_SBX_CLAUDE_RW_DIRS[@]}" "${_SBX_CLAUDE_RW_FILES[@]}" && mode=rw
    extra_args+=(-v "$HOME/.claude/$f:/home/dev/.claude/$f:$mode")
  done < <(find "$HOME/.claude" -mindepth 1 -maxdepth 1 -printf '%f\0')
  for f in "${_SBX_PORTCTL_RO[@]}"; do
    [ -e "$HOME/.config/portctl/$f" ] && extra_args+=(-v "$HOME/.config/portctl/$f:/home/dev/.config/portctl/$f:ro")
  done
  # Jamais les clés privées : la signature passe par l'agent SSH (SBX_SSH=1)
  [ -f "$HOME/.ssh/config" ] && extra_args+=(-v "$HOME/.ssh/config:/home/dev/.ssh/config:ro")
  for f in "$HOME"/.ssh/*.pub; do
    [ -f "$f" ] && extra_args+=(-v "$f:/home/dev/.ssh/$(basename "$f"):ro")
  done
}

# _sbx_ssh_args
#   Avec SBX_SSH=1 : relaie la socket de l'agent SSH de l'hôte.
_sbx_ssh_args() {
  [ "${SBX_SSH:-0}" = 1 ] || return 0
  if [ -n "$SSH_AUTH_SOCK" ] && [ -S "$SSH_AUTH_SOCK" ]; then
    extra_args+=(-v "$SSH_AUTH_SOCK:/tmp/ssh-agent.sock" -e SSH_AUTH_SOCK=/tmp/ssh-agent.sock)
    _sbx_warn "Agent SSH relayé : l'agent peut signer avec vos clés chargées (ssh-add -l)."
  else
    _sbx_warn "SBX_SSH=1 mais aucun ssh-agent actif : lancez 'eval \"\$(ssh-agent -s)\"' puis 'ssh-add -t 3600 <clé>'."
  fi
}

# _sbx_project_args
#   .git/hooks en ro, et fichiers secrets du projet recouverts par /dev/null (SBX_MASK).
#   Recherche limitée à 3 niveaux, hors dossiers de dépendances et de build (lents sur drvfs).
_sbx_project_args() {
  # Les hooks git s'exécutent sur l'hôte : l'agent ne doit pas pouvoir les écrire.
  [ -d "$PWD/.git/hooks" ] && extra_args+=(-v "$PWD/.git/hooks:$PWD/.git/hooks:ro")

  [ "${SBX_MASK:-}" = none ] && return 0
  local patterns=() expr=() p f
  read -r -a patterns <<< "${SBX_MASK:-.env .env.* *.pem *.key *.p12 *.pfx}"
  for p in "${patterns[@]}"; do expr+=(-o -name "$p"); done   # -name a -o -name b …
  [ ${#expr[@]} -gt 0 ] || return 0
  expr=("${expr[@]:1}")                                        # sans le premier -o
  while IFS= read -r -d '' f; do
    case "$f" in
      *:*) _sbx_warn "Non masqué (':' dans le chemin) : $f"; continue ;;   # « : » casse la syntaxe -v
    esac
    extra_args+=(-v "/dev/null:$f:ro")
  done < <(find "$PWD" -maxdepth 3 \( -name node_modules -o -name .git -o -name .venv -o -name __pycache__ \
                                     -o -name dist -o -name build -o -name target -o -name vendor \
                                     -o -name .next -o -name .terraform -o -name .cache \) -prune -o \
             -type f \( "${expr[@]}" \) ! -name '*.example' ! -name '*.sample' ! -name '*.template' \
             -print0 2>/dev/null)
}


# === 7. Session : audit =======================================================
# L'agent peut écrire dans le projet et dans quelques fichiers de l'hôte. Certains
# sont ensuite exécutés ou lus hors sandbox : on compare leur empreinte avant et
# après la session, et on alerte en cas de changement.

# _sbx_fingerprint
#   Sortie : « <sha256>  <fichier> » par fichier surveillé, trié.
_sbx_fingerprint() {
  {
    local f mem
    for f in "${_SBX_WATCHED[@]}"; do [ -f "$f" ] && sha256sum -- "$f"; done
    find .git/hooks .claude/hooks -type f -exec sha256sum {} + 2>/dev/null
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
  } | sort -k2
}

# _sbx_audit <empreinte avant la session>
#   Affiche les fichiers modifiés et les clés git dangereuses de .git/config.
_sbx_audit() {
  local after
  after="$(_sbx_fingerprint)"
  [ "$1" = "$after" ] && return 0
  echo "⚠️  [sbx] Fichiers exécutés ou lus par l'hôte modifiés pendant la session :" >&2
  diff <(echo "$1") <(echo "$after") | grep '^[<>]' | awk '{print "   " $NF}' | sort -u >&2
  git config --file .git/config --get-regexp \
    '^(core\.(hookspath|fsmonitor|sshcommand|pager|editor)|credential\.|filter\.|diff\..*\.(textconv|command)|alias\.|include)' \
    2>/dev/null | sed 's/^/   git: /' >&2
  echo "   Vérifiez (git diff, mcpServers / allowedTools / hasTrustDialogAccepted de ~/.claude.json, mémoire Claude)" >&2
  echo "   avant toute commande sur l'hôte." >&2
}


# === 8. Session : proxy et refus ==============================================
# Le journal squid (sbx.log) disparaît avec le conteneur proxy. Les refus sont donc
# recopiés hors du projet, dans projects/<id>/proxy-filter/ (l'agent ne peut pas le modifier) :
#   denied.log  tous les refus, cumulés : <horodatage UTC> <statut> <méthode> <hôte> <port> <URL>
#   denied.txt  résumé par hôte et port (régénéré)
#   hosts.txt   hôtes à motif « domaine », au format allowlist (régénéré)
#   .state      "<id du conteneur proxy> <lignes de sbx.log déjà relevées>"
#   .lock       verrou flock (sessions parallèles du même projet)

# _sbx_proxy_container <projet compose>
#   Sortie : id du conteneur proxy en cours d'exécution, rien s'il n'y en a pas.
_sbx_proxy_container() {
  docker ps -q --filter "label=com.docker.compose.project=$1" --filter "label=com.docker.compose.service=proxy" 2>/dev/null | head -n1
}

# Sortie : dossier proxy-filter du projet courant (créé au besoin).
_sbx_filter_dir() {
  local dir
  dir="$(_sbx_project_conf_dir)/proxy-filter"
  mkdir -p "$dir" && echo "$dir"
}

# _sbx_denied_sync <projet compose> <dossier proxy-filter>
#   Ajoute à denied.log les refus du proxy pas encore relevés. Ne fait rien sans proxy actif.
_sbx_denied_sync() {
  local c id
  c="$(_sbx_proxy_container "$1")"
  [ -n "$c" ] || return 0
  id="$(docker inspect -f '{{.Id}}' "$c" 2>/dev/null)" || return 0
  (   # sous-shell : le verrou (fd 9) est relâché à sa sortie
    flock -w 10 9 || { _sbx_warn "proxy-filter verrouillé : refus non relevés (relancez sbx-denied)."; exit 0; }
    sid="" n=0 tmp="$2/.sbx.log.tmp"
    read -r sid n 2>/dev/null < "$2/.state"
    { [ "$sid" = "$id" ] && [[ "$n" =~ ^[0-9]+$ ]]; } || n=0   # nouveau proxy : tout relire
    docker exec "$c" cat /var/log/squid/sbx.log > "$tmp" 2>/dev/null || { rm -f "$tmp"; exit 0; }
    total="$(wc -l < "$tmp")"
    [ "$total" -ge "$n" ] || n=0                                 # journal tronqué : tout relire
    # Lignes complètes seulement (NR <= total) ; refus = TCP_DENIED (ou NONE*/403 selon la version)
    awk -v n="$n" -v total="$total" \
      'NR > n && NR <= total && ($2 ~ /DENIED/ || $2 ~ /^NONE[^ ]*\/403$/)' "$tmp" >> "$2/denied.log"
    printf '%s %s\n' "$id" "$total" > "$2/.state"
    rm -f "$tmp"
  ) 9> "$2/.lock"
}

# _sbx_denied_aggregate <denied.log> [horodatage minimal]
#   Sortie : « <refus> <hôte> <port> <dernier refus> <motif> », du plus fréquent au moins fréquent.
#   Motif « port » : CONNECT hors 443/22 ou HTTP hors 80/443, l'allowlist n'y peut rien ;
#   « domaine » : à autoriser au besoin.
_sbx_denied_aggregate() {
  [ -s "$1" ] || return 0
  awk -v since="${2:-}" '
    $1 >= since && $4 != "-" && $4 != "" {
      k = $4 " " $5
      n[k]++; last[k] = $1
      why[k] = ($3 == "CONNECT" ? ($5 != "443" && $5 != "22") : ($5 != "80" && $5 != "443" && $5 != "-")) ? "port" : "domaine"
    }
    END { for (k in n) print n[k], k, last[k], why[k] }
  ' "$1" | sort -k1,1nr -k2,2 \
    | awk '{ printf "%-6s %-45s %-6s %-21s %s\n", $1, $2, $3, $4, $5 }'
}

_sbx_denied_header() { printf '%-6s %-45s %-6s %-21s %s\n' refus hôte port "dernier refus" motif; }

# _sbx_denied_refresh <dossier proxy-filter>
#   Régénère denied.txt et hosts.txt à partir de denied.log.
_sbx_denied_refresh() {
  local rows
  rows="$(_sbx_denied_aggregate "$1/denied.log")"
  if [ -n "$rows" ]; then
    { _sbx_denied_header; echo "$rows"; } > "$1/denied.txt"
  else
    : > "$1/denied.txt"
  fi
  awk '$5 == "domaine" { print $2 }' <<< "$rows" | sort -u > "$1/hosts.txt"
}

# _sbx_denied_report <projet compose> <début de la session, horodatage UTC>
#   Relève les refus et affiche ceux de la session. À appeler avant l'arrêt du proxy.
_sbx_denied_report() {
  local dir rows
  dir="$(_sbx_filter_dir)" || return 0
  _sbx_denied_sync "$1" "$dir"
  _sbx_denied_refresh "$dir"
  rows="$(_sbx_denied_aggregate "$dir/denied.log" "$2")"
  [ -n "$rows" ] || return 0
  _sbx_warn "Connexions refusées par le proxy pendant la session :"
  { _sbx_denied_header; echo "$rows"; } | sed 's/^/   /' >&2
  _sbx_warn "Motif « domaine » : sbx-allow <domaine> (ce projet) ou proxy/allowlist.txt (toutes les sandboxes)."
  _sbx_warn "Motif « port » : seuls 443 et 22 sont autorisés en tunnel (CONNECT), 80 et 443 en HTTP."
  _sbx_warn "Historique cumulé : $dir (sbx-denied, sbx-denied --hosts)"
}

# _sbx_proxy_cleanup
#   Arrête le proxy du projet quand plus aucune session (conteneur one-off) n'est ouverte.
#   Lit : proj (+ celles de _sbx_compose).  Retour : toujours 0.
_sbx_proxy_cleanup() {
  local running
  running="$(docker ps -q --filter "label=com.docker.compose.project=$proj" --filter "label=com.docker.compose.oneoff=True" 2>/dev/null)"
  [ -z "$running" ] && _sbx_compose down --remove-orphans >/dev/null 2>&1
  return 0
}


# === 9. Lanceur ===============================================================

# _sbx_run <outil> [arguments…]
#   Lance <outil> dans la sandbox du projet courant. Déclare les variables de session.
#   Retour : code de sortie de l'outil.
_sbx_run() {
  _sbx_check_env || return 1
  local tool="$1" id conf proj allow_file image
  id="$(_sbx_project_id)"
  conf="$SANDBOX_HOME/projects/$id"
  proj="aisbx-$id"

  # 1. Hôte et image de base
  _sbx_prepare_host || return 1
  _sbx_check_image; [ $? = 1 ] && return 1   # obsolète (2) : simple avertissement

  # 2. Fichiers Compose : base, puis sandbox.yml du projet, puis mode réseau ouvert
  local extra_args=() run_args=() compose_args=(-f "$SANDBOX_HOME/docker-compose.base.yml")
  [ -f "$conf/sandbox.yml" ] && compose_args+=(-f "$conf/sandbox.yml")
  if [ -f "./.sandbox.yml" ]; then   # ancien emplacement, dans le projet
    _sbx_warn "./.sandbox.yml est IGNORÉ (l'agent pouvait le modifier). Importez-le avec sbx-init, puis supprimez-le."
  fi
  if [ "${SBX_NET:-}" = open ]; then
    compose_args+=(-f "$SANDBOX_HOME/docker-compose.open.yml")
    _sbx_warn "SBX_NET=open : accès Internet direct, SANS filtrage."
  fi

  # 3. Allowlist et image du projet, puis contrôle de la configuration résolue
  allow_file="$SANDBOX_HOME/proxy/empty.txt"
  [ -s "$conf/allow" ] && allow_file="$conf/allow"
  image="ai-sandbox:latest"
  _sbx_project_image "$conf" "$id" || return 1
  _sbx_check_config || return 1

  # 4. Montages dynamiques
  _sbx_bin_args "$tool" || return 1
  _sbx_home_args
  _sbx_ssh_args
  _sbx_project_args
  [ -n "${SBX_RUN_ARGS:-}" ] && read -r -a run_args <<< "$SBX_RUN_ARGS"

  # 5. Session
  local before rc start
  before="$(_sbx_fingerprint)"
  start="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  _sbx_compose run --rm "${run_args[@]}" "${extra_args[@]}" agent "$@"
  rc=$?

  # 6. Après la session
  _sbx_audit "$before"
  _sbx_denied_report "$proj" "$start"   # avant l'arrêt du proxy, qui efface son journal
  _sbx_proxy_cleanup
  return $rc
}


# === 10. Configuration du projet ==============================================

# _sbx_write_project_yml <fichier>
#   Écrit un sandbox.yml minimal : le projet monté, et le repère de sbx-init.
_sbx_write_project_yml() {
  cat << EOF > "$1"
# Sandbox du projet : $(realpath "$PWD")
# Fusionné avec docker-compose.base.yml (les volumes s'ajoutent, par chemin cible).
services:
  agent:
    volumes:
      - \${PROJECT_DIR}:\${PROJECT_DIR}
      # Exemple de masquage : - /dev/null:\${PROJECT_DIR}/secrets.json:ro
      $_SBX_INIT_MARKER
EOF
}

# _sbx_add_volume <chemin absolu> <ro|rw> <sandbox.yml>
#   Ajoute le montage "<abs>:<abs>:<mode>" après le repère, ou met à jour son mode
#   s'il existe déjà. Réécrit le fichier en place (cat >) pour garder ses droits.
_sbx_add_volume() {
  local abs="$1" mode="$2" file="$3" tmp rc
  local prefix="\"$abs:$abs:"
  local line="      - \"$abs:$abs:$mode\""

  tmp="$(mktemp "$file.XXXXXX")" || return 1
  # Valeurs passées par l'environnement : awk -v interpréterait les « \ ».
  if grep -qF -- "$prefix" "$file"; then
    PREFIX="$prefix" LINE="$line" awk '
      index($0, ENVIRON["PREFIX"]) { print ENVIRON["LINE"]; next }
      { print }
    ' "$file" > "$tmp"
  else
    MARK="$_SBX_INIT_MARKER" LINE="$line" awk '
      { print }
      index($0, ENVIRON["MARK"]) { print ENVIRON["LINE"] }
    ' "$file" > "$tmp"
  fi && cat "$tmp" > "$file"
  rc=$?
  command rm -f -- "$tmp"
  return $rc
}

# _sbx_validate_dir <chemin saisi>
#   Sortie : chemin absolu, si le dossier peut être monté. Refuse les chemins qui
#   exposeraient le dépôt de la sandbox, $HOME ou ses dossiers cachés (configs, clés).
_sbx_validate_dir() {
  local dir="${1/#\~/$HOME}" abs project_root home
  project_root="$(realpath "$PWD")"
  home="$(realpath "$HOME")"
  abs="$(realpath -e -- "$dir" 2>/dev/null)"
  if [ -z "$abs" ] || [ ! -d "$abs" ]; then
    echo "  ! '$1' n'existe pas ou n'est pas un répertoire." >&2; return 1
  fi
  case "$abs" in
    *:*|*\"*) echo "  ! Chemin non supporté (contient ':' ou '\"') : $abs" >&2; return 1 ;;
  esac
  case "$abs/" in
    "$project_root"/*) echo "  ! $abs est déjà monté via le répertoire du projet, ignoré." >&2; return 1 ;;
  esac
  case "$(realpath "$SANDBOX_HOME")/" in
    "$abs"/*) echo "  ! $abs contient le dépôt de la sandbox : refusé." >&2; return 1 ;;
  esac
  case "$home/" in
    "$abs"/*) echo "  ! $abs contient votre dossier personnel : refusé." >&2; return 1 ;;
  esac
  case "$abs" in
    "$home"/.*) echo "  ! $abs est un dossier caché du \$HOME (configs, clés) : refusé." >&2; return 1 ;;
  esac
  echo "$abs"
}

# _sbx_init_add <chemin absolu validé> <ro|rw>
#   Ajoute le montage à sandbox.yml et le note pour le bilan de sbx-init.
#   Lit : file (sandbox.yml).  Écrit : added.
_sbx_init_add() {
  if _sbx_add_volume "$1" "$2" "$file"; then
    echo "  + $1 ($2)"
    added+=("$1 ($2)")
  else
    echo "  ! Échec de l'écriture dans $file." >&2
    return 1
  fi
}


# === 11. Commandes publiques ==================================================

sbx-claude()       { _sbx_run claude "$@"; }
sbx-claude-all()   { _sbx_run claude --dangerously-skip-permissions "$@"; }
sbx-opencode()     { _sbx_run opencode "$@"; }
sbx-opencode-all() { _sbx_run opencode --auto "$@"; }
sbx-portctl()      { _sbx_run portctl run terminal "$@"; }
sbx-shell()        { _sbx_run bash "$@"; }

# Shell root éphémère (installations perdues à la sortie ; besoins durables : sbx-edit packages)
sbx-root() {
  SBX_RUN_ARGS="-u root --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER --cap-add SETUID --cap-add SETGID" \
    _sbx_run bash "$@"
}

# Construit l'image de base (arguments supplémentaires transmis à docker build, ex. --no-cache)
sbx-build() {
  [ -n "$SANDBOX_HOME" ] || { _sbx_err "SANDBOX_HOME non défini."; return 1; }
  docker build \
    --build-arg HOST_USER="$USER" \
    --build-arg HOST_UID="$(id -u)" \
    --build-arg HOST_GID="$(id -g)" \
    --label sbx.dockerfile="$(_sbx_dockerfile_hash)" \
    -t ai-sandbox:latest "$@" "$SANDBOX_HOME"
}

# Autorise des domaines pour le projet courant (sans argument : affiche la liste)
sbx-allow() {
  _sbx_check_env || return 1
  local conf d
  conf="$(_sbx_project_conf_dir)"
  if [ $# -eq 0 ]; then
    [ -f "$conf/allow" ] && cat "$conf/allow" || echo "(aucun domaine propre à ce projet)"
    return 0
  fi
  mkdir -p "$conf"
  for d in "$@"; do
    case "$d" in
      *[!a-zA-Z0-9.-]*|"") _sbx_err "domaine invalide : $d"; continue ;;   # rien d'autre dans un fichier squid
    esac
    grep -qxF -- "$d" "$conf/allow" 2>/dev/null || echo "$d" >> "$conf/allow"
    echo "  + $d"
  done
  echo "Pris en compte au prochain lancement (proxy redémarré quand aucune session n'est ouverte)."
}

# Ouvre un fichier de configuration du projet : sandbox.yml (défaut), allow, packages ou Dockerfile.
# Un fichier absent est créé à partir d'un modèle.
sbx-edit() {
  _sbx_check_env || return 1
  local conf name="${1:-sandbox.yml}"
  case "$name" in
    sandbox.yml|allow|packages|Dockerfile) ;;
    *) _sbx_err "fichier attendu : sandbox.yml, allow, packages ou Dockerfile"; return 1 ;;
  esac
  conf="$(_sbx_project_conf_dir)"
  mkdir -p "$conf"
  if [ ! -f "$conf/$name" ]; then
    case "$name" in
      sandbox.yml) _sbx_write_project_yml "$conf/sandbox.yml" ;;
      packages) cat > "$conf/packages" << 'EOF'
# Outils propres à ce projet, ajoutés à ai-sandbox:latest (image reconstruite au
# lancement seulement si ce fichier ou l'image de base change). Plusieurs par ligne.
# apt: ffmpeg poppler-utils
# uv:  yt-dlp[default] trafilatura
# npm: @mermaid-js/mermaid-cli
EOF
        ;;
      Dockerfile)
        cat > "$conf/Dockerfile" << 'EOF'
FROM ai-sandbox:latest
USER root
RUN apt-get update && apt-get install -y --no-install-recommends \
    <paquets> \
    && rm -rf /var/lib/apt/lists/*
USER dev
EOF
        [ -f "$conf/packages" ] && _sbx_warn "Dockerfile prioritaire : $conf/packages sera ignoré."
        ;;
    esac
  fi
  "${EDITOR:-vi}" "$conf/$name"
}

# Ajoute des répertoires supplémentaires à monter (saisie interactive) dans le
# sandbox.yml du projet, et importe l'ancien ./.sandbox.yml s'il existe.
sbx-init() {
  _sbx_check_env || return 1
  local conf file dir abs mode added=()
  conf="$(_sbx_project_conf_dir)"
  file="$conf/sandbox.yml"
  mkdir -p "$conf" || return 1

  if [ ! -f "$file" ]; then
    _sbx_write_project_yml "$file"
    echo "Fichier créé : $file"
  elif ! grep -qF -- "$_SBX_INIT_MARKER" "$file"; then
    _sbx_err "marqueur absent de $file."
    echo "Ajoutez cette ligne à la fin de la liste 'volumes:' du service agent, puis relancez :" >&2
    echo "      $_SBX_INIT_MARKER" >&2
    return 1
  else
    echo "$file existe déjà : ajout de répertoires supplémentaires."
  fi

  # Import de l'ancien ./.sandbox.yml : seules les lignes "<abs>:<abs>:<ro|rw>"
  if [ -f ./.sandbox.yml ]; then
    echo "Import des montages de l'ancien ./.sandbox.yml :"
    while IFS= read -r dir; do
      abs="$(_sbx_validate_dir "${dir%%:*}")" && _sbx_init_add "$abs" "${dir##*:}"
    done < <(sed -nE 's#^[[:space:]]*-[[:space:]]*"(/[^:"]+):\1:(ro|rw)"[[:space:]]*$#\1:\2#p' ./.sandbox.yml)
    echo "Vérifiez $file puis supprimez ./.sandbox.yml (les autres réglages manuels ne sont pas importés)."
  fi

  while true; do
    read -e -r -p "Répertoire à monter (vide pour terminer) : " dir || { echo; break; }
    [ -z "$dir" ] && break
    abs="$(_sbx_validate_dir "$dir")" || continue
    while true; do
      read -r -p "Accès [ro/rw] (défaut ro) : " mode || mode=ro
      mode="${mode:-ro}"
      case "$mode" in
        ro|rw) break ;;
        *) echo "  ! Réponse attendue : ro ou rw." >&2 ;;
      esac
    done
    _sbx_init_add "$abs" "$mode"
  done

  if [ ${#added[@]} -gt 0 ]; then
    echo "Répertoires ajoutés/mis à jour :"
    printf '  - %s\n' "${added[@]}"
    echo "Relancez la sandbox (sbx-claude, sbx-opencode, sbx-shell…) pour les prendre en compte."
  else
    echo "Aucun répertoire supplémentaire ajouté."
  fi
}

# Affiche les requêtes vues par le proxy du projet courant (Ctrl-C pour quitter)
sbx-netlog() {
  _sbx_check_env || return 1
  local c
  c="$(_sbx_proxy_container "aisbx-$(_sbx_project_id)")"
  [ -n "$c" ] || { _sbx_err "aucun proxy actif pour ce projet (aucune session ouverte)."; return 1; }
  docker exec "$c" tail -n 50 -f /var/log/squid/access.log
}

# Connexions refusées par le proxy du projet courant, cumulées dans projects/<id>/proxy-filter/
#   sbx-denied           résumé par hôte et port (refus, dernier refus, motif)
#   sbx-denied --hosts   hôtes à autoriser, un par ligne : sbx-allow $(sbx-denied --hosts)
#   sbx-denied --clear   vide l'historique
sbx-denied() {
  _sbx_check_env || return 1
  case "${1:-}" in
    ""|--hosts|--clear) ;;
    *) _sbx_err "usage : sbx-denied [--hosts|--clear]"; return 1 ;;
  esac
  local dir
  dir="$(_sbx_filter_dir)" || return 1
  _sbx_denied_sync "aisbx-$(_sbx_project_id)" "$dir"   # si une session est ouverte
  if [ "${1:-}" = --clear ]; then
    ( flock -w 10 9 && : > "$dir/denied.log" ) 9> "$dir/.lock" || { _sbx_err "proxy-filter verrouillé."; return 1; }
  fi
  _sbx_denied_refresh "$dir"
  case "${1:-}" in
    --clear) echo "Historique des refus vidé : $dir" ;;
    --hosts) cat "$dir/hosts.txt" ;;
    *)
      if [ -s "$dir/denied.txt" ]; then cat "$dir/denied.txt"; else echo "(aucun refus enregistré)"; fi
      echo "Détail : $dir/denied.log" >&2 ;;
  esac
}

# Diagnostic de l'installation ; --smoke lance aussi tests/smoke.sh dans la sandbox
sbx-doctor() {
  _sbx_check_env || return 1
  local ok=1 tool bin uid img

  docker info >/dev/null 2>&1 && echo "✓ Docker répond" || { echo "✗ Docker ne répond pas"; ok=0; }
  command -v jq >/dev/null 2>&1 && echo "✓ jq présent (contrôle de configuration)" || { echo "✗ jq absent : sudo apt install jq"; ok=0; }
  for tool in claude opencode portctl; do
    bin="$(_sbx_tool_bin "$tool")" && echo "✓ $tool : $bin" || echo "- $tool absent (seule sa commande sbx-* sera indisponible)"
  done

  _sbx_check_image 2>/dev/null; img=$?
  if [ "$img" = 1 ]; then
    echo "✗ Image absente : lancez sbx-build"; ok=0
  else
    echo "✓ Image ai-sandbox:latest présente"
    uid="$(docker run --rm --entrypoint id ai-sandbox:latest -u 2>/dev/null)"
    [ "$uid" = "$(id -u)" ] && echo "✓ UID de l'image = $uid" \
      || { echo "✗ UID de l'image ($uid) ≠ $(id -u) : lancez sbx-build"; ok=0; }
    [ "$img" = 0 ] && echo "✓ Image à jour" || { echo "✗ Image obsolète : lancez sbx-build"; ok=0; }
  fi
  _sbx_prepare_host && echo "✓ Fichiers et dossiers montés présents sur l'hôte" || ok=0
  [ -f "$HOME/.claude/.credentials.json" ] && echo "✓ Session Claude Code trouvée" \
    || echo "- ~/.claude/.credentials.json absent : connectez-vous à Claude Code sur WSL2"
  [ -f ./.sandbox.yml ] && echo "- ./.sandbox.yml ignoré : importez-le avec sbx-init puis supprimez-le"
  echo "  Config du projet : $(_sbx_project_conf_dir)"

  if [ "$1" = --smoke ] && [ $ok = 1 ]; then
    # smoke.sh tourne dans la sandbox : on lui transmet la liste des dossiers masqués.
    SBX_RUN_ARGS="-T -e SBX_MASKED_DIRS=$(IFS=,; echo "${_SBX_CLAUDE_MASKED[*]}")" \
      _sbx_run bash -s < "$SANDBOX_HOME/tests/smoke.sh"
    return $?
  fi
  [ $ok = 1 ]
}
