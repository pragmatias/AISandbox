# shellcheck shell=bash
# =============================================================================
# Commandes aisbx-* de la sandbox IA. À sourcer depuis ~/.bashrc :
#   export AISBX_HOME="$HOME/Work/Sandbox"
#   [ -f "$AISBX_HOME/bash_fun.sh" ] && source "$AISBX_HOME/bash_fun.sh"
#   (détails : README, Installation § 2)
#
# Les outils (claude, opencode, portctl, vscode…) sont des modules : modules/<nom>/ (§ 3).
#
# Variables d'environnement reconnues (par commande : AISBX_SSH=1 aisbx-claude) :
#   AISBX_ENGINE=podman moteur de conteneurs : docker (défaut) ou podman, rootless (README, « Utiliser Podman »)
#   AISBX_MODULES_DEFAULT="…"  modules actifs par défaut : all, none ou une liste (à définir dans ~/.bashrc)
#   AISBX_MODULES="…"   modules actifs pour cette commande (prioritaire sur le choix du projet, aisbx-modules)
#   AISBX_SSH=1         relaie l'agent SSH de WSL2 dans la sandbox
#   AISBX_NET=open      accès Internet direct, sans proxy allowlist
#   AISBX_MASK="…"      motifs de fichiers masqués (défaut : .env .env.* *.pem *.key *.p12 *.pfx), "none" pour désactiver
#   AISBX_MEM, AISBX_CPUS limites de ressources (défaut : 8g, 4)
#   AISBX_RUN_ARGS="…"  options ajoutées à `docker compose run` (usage interne : aisbx-root, aisbx-code, aisbx-doctor --smoke)
#   AISBX_VSCODE=1      monte le serveur et les extensions VS Code de WSL (usage interne : aisbx-code, module vscode)
#   AISBX_VSCODE_PROFILE="…"  profil VS Code avec lequel aisbx-code ouvre sa fenêtre (celui de vos fenêtres WSL)
#   AISBX_SESSION="…"   type de session affiché dans l'invite (usage interne : aisbx-code, aisbx-root)
#
# Sommaire
#    1. Configuration                 fichiers surveillés
#    2. Utilitaires                   messages, moteur de conteneurs, identité du projet, garde-fous
#    3. Modules                       choix des modules actifs, appel de leurs hooks
#    4. Hôte                          sources des montages
#    5. Images                        image de base, image propre au projet
#    6. Session : Compose et contrôle
#    7. Session : montages dynamiques
#    8. Session : audit               fichiers exécutés ou lus par l'hôte
#    9. Session : proxy et refus
#   10. Lanceur                       _aisbx_run
#   11. Configuration du projet       sandbox.yml, choix des modules (aisbx-edit, aisbx-init)
#   12. Commandes publiques           aisbx-* (celles des outils : modules/<nom>/module.sh)
#   13. Chargement des modules
#
# Conventions
#   - aisbx-*         commandes publiques ; _aisbx_* et _AISBX_* internes.
#   - Modules         hooks _aisbx_mod_<module>_<hook>, variables _AISBX_<MODULE>_*.
#   - Retour        0 = succès, 1 = erreur (message déjà affiché), sauf mention « Retour : ».
#   - Messages      sur stderr via _aisbx_err / _aisbx_warn ; stdout est réservé aux résultats.
#   - Répertoire    toutes les fonctions travaillent sur le projet courant ($PWD).
#   - Variables de session : déclarées en local par _aisbx_run et visibles des fonctions
#     qu'il appelle (portée dynamique de bash). Chaque fonction concernée l'indique
#     par « Lit : » / « Écrit : ».
#       id conf proj        identifiant du projet, dossier de sa config, projet Compose (_aisbx_run)
#       modules modules_src modules actifs, source du choix              (_aisbx_modules)
#       image allow_file    image de l'agent, allowlist du proxy        (_aisbx_run, _aisbx_project_image)
#       modules_allow       allowlist des modules actifs, pour le proxy (_aisbx_run)
#       compose_args        fichiers -f de docker compose               (_aisbx_run)
#       extra_args          -v / -e ajoutés à `compose run`             (_aisbx_*_args)
# =============================================================================


# === 1. Configuration =========================================================

# Fichiers du projet exécutés ou lus par l'hôte : empreinte avant/après chaque session.
# Chaque module y ajoute ceux de son outil (ex. .mcp.json : modules/claude/module.sh).
_AISBX_WATCHED=(.git/config .envrc .gitattributes)

# Repère de sandbox.yml après lequel aisbx-init ajoute ses montages.
# Ne pas modifier la valeur : elle figure déjà dans les sandbox.yml existants.
_AISBX_INIT_MARKER="# --- sandbox-init: répertoires supplémentaires ---"


# === 2. Utilitaires ===========================================================

_aisbx_err()  { echo "[aisbx] Erreur : $*" >&2; }
_aisbx_warn() { echo "[aisbx] $*" >&2; }

# _aisbx_in <valeur> <élément…> : réussit si <valeur> est l'un des éléments.
_aisbx_in() {
  local x="$1" e
  shift
  for e; do [ "$e" = "$x" ] && return 0; done
  return 1
}

# _aisbx_tool_bin <outil>
#   Sortie : chemin réel du binaire de l'hôte (liens résolus), rien s'il est absent.
_aisbx_tool_bin() {
  local bin
  bin="$(readlink -f "$(command -v "$1" 2>/dev/null)" 2>/dev/null)"
  [ -n "$bin" ] && [ -f "$bin" ] && echo "$bin"
}

# _aisbx_engine
#   Sortie : moteur de conteneurs choisi, docker (défaut) ou podman.
_aisbx_engine() {
  case "${AISBX_ENGINE:-docker}" in
    docker|podman) echo "${AISBX_ENGINE:-docker}" ;;
    *) _aisbx_err "AISBX_ENGINE=$AISBX_ENGINE : valeur attendue docker ou podman."; return 1 ;;
  esac
}

# _aisbx_ctr <arguments…> : CLI du moteur choisi (docker et podman acceptent les mêmes ici).
_aisbx_ctr() {
  local engine
  engine="$(_aisbx_engine)" || return 1
  command "$engine" "$@"
}

# Sortie : socket de l'API de Podman rootless, utilisée par docker-compose.
_aisbx_podman_socket() { echo "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/podman/podman.sock"; }

# _aisbx_check_cli : moteur valide, et son CLI installé.
_aisbx_check_cli() {
  local engine
  engine="$(_aisbx_engine)" || return 1
  command -v "$engine" >/dev/null 2>&1 && return 0
  _aisbx_err "$engine introuvable dans le PATH (moteur choisi par AISBX_ENGINE, docker par défaut)."
  return 1
}

# _aisbx_check_engine
#   Prérequis d'une session. Podman : rootless, docker-compose ≥ 2, socket de l'API, et
#   contrôleurs cgroup délégués (sans eux, les limites mémoire/CPU sont inapplicables).
_aisbx_check_engine() {
  _aisbx_check_cli || return 1
  [ "$(_aisbx_engine)" = podman ] || return 0
  local uid version sock ctl have c missing=() bad=0
  uid="$(id -u)"
  if [ "$uid" = 0 ]; then
    _aisbx_err "Podman n'est pris en charge qu'en rootless : lancez la sandbox avec votre utilisateur."
    return 1
  fi
  version="$(docker-compose version --short 2>/dev/null)"
  version="${version#v}"
  if [[ ! "$version" =~ ^([0-9]+)\. ]] || [ "${BASH_REMATCH[1]:-0}" -lt 2 ]; then
    _aisbx_err "docker-compose ≥ 2 requis avec Podman (trouvé : ${version:-aucun} ; podman-compose ne convient pas)."
    bad=1
  fi
  sock="$(_aisbx_podman_socket)"
  if [ ! -S "$sock" ]; then
    _aisbx_err "socket Podman absent ($sock). Lancez : systemctl --user enable --now podman.socket"
    bad=1
  fi
  ctl="/sys/fs/cgroup/user.slice/user-$uid.slice/user@$uid.service/cgroup.controllers"
  have=" $(cat "$ctl" 2>/dev/null) "
  for c in cpu memory pids; do
    case "$have" in *" $c "*) ;; *) missing+=("$c") ;; esac
  done
  if [ ${#missing[@]} -gt 0 ]; then
    _aisbx_err "contrôleurs cgroup non délégués à votre utilisateur (${missing[*]}) : les limites de ressources seraient inapplicables. Voir README, « Utiliser Podman »."
    bad=1
  fi
  [ "$bad" = 0 ]
}

# _aisbx_image_label <image> <label>
#   Sortie : valeur du label (vide s'il n'est pas posé).  Retour : 1 si l'image est absente.
_aisbx_image_label() {
  _aisbx_ctr image inspect -f "{{ index .Config.Labels \"$2\" }}" "$1" 2>/dev/null
}

# _aisbx_project_id
#   Sortie : <nom du dossier>-<sha6 du chemin>, ex. mon-app-3fa2c1.
#   Le hash distingue deux projets de même nom ; le nom rend projects/ lisible.
_aisbx_project_id() {
  local root base
  root="$(realpath "$PWD")"
  base="$(basename "$root" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-')"
  printf '%s-%s' "${base:-root}" "$(printf '%s' "$root" | sha256sum | cut -c1-6)"
}

# Configuration du projet, hors du projet : l'agent ne peut pas la modifier.
_aisbx_project_conf_dir() { echo "$AISBX_HOME/projects/$(_aisbx_project_id)"; }

# _aisbx_check_env
#   Garde-fous communs à toutes les commandes : AISBX_HOME et AISBX_ENGINE valides, et projet
#   courant qui ne contient ni le dépôt de la sandbox ni $HOME.
_aisbx_check_env() {
  if [ -z "$AISBX_HOME" ] || [ ! -f "$AISBX_HOME/docker-compose.base.yml" ]; then
    _aisbx_err "AISBX_HOME doit pointer vers le dépôt de la sandbox (docker-compose.base.yml introuvable)."
    return 1
  fi
  _aisbx_engine >/dev/null || return 1
  local root home
  root="$(realpath "$PWD")"
  home="$(realpath "$AISBX_HOME")"
  # L'agent ne doit jamais pouvoir modifier la sandbox qui l'enferme.
  case "$home/" in
    "$root"/*)
      _aisbx_err "le dépôt de la sandbox ($home) est dans le projet courant : l'agent pourrait le modifier. Lancez la sandbox depuis un autre dossier."
      return 1 ;;
  esac
  # Un projet qui contient $HOME exposerait ~/.claude, ~/.ssh… en écriture.
  case "$(realpath "$HOME")/" in
    "$root"/*)
      _aisbx_err "le projet courant ($root) contient votre dossier personnel : lancez la sandbox depuis le dossier d'un projet."
      return 1 ;;
  esac
}


# === 3. Modules ===============================================================
# Un module par outil, dans modules/<nom>/ (README, « Modules ») :
#   module.sh      commandes publiques de l'outil et hooks _aisbx_mod_<nom>_<hook>, tous optionnels :
#                    prepare        crée les sources montées manquantes sur l'hôte
#                    args <outil>   ajoute à extra_args (binaire, montages dynamiques) ;
#                                   échec si <outil> (l'outil lancé) est le sien et absent
#                    fingerprint    lignes d'empreinte de l'audit, en plus de _AISBX_WATCHED
#                    doctor         lignes ✓/✗/- de aisbx-doctor ; retour 1 = échec
#                    smoke_args     options -e de docker compose run pour ses tests, une par ligne
#   compose.yml    fragment fusionné avec docker-compose.base.yml (montages, env, tmpfs, volumes)
#   allowlist.txt  domaines ajoutés à l'allowlist du proxy
#   smoke.sh       tests ajoutés à tests/smoke.sh par aisbx-doctor --smoke
# Toutes les commandes publiques existent ; seuls les modules actifs d'une session sont
# montés, et la commande d'un module inactif est refusée. Modules actifs, par priorité :
# AISBX_MODULES, projects/<id>/modules (aisbx-modules), AISBX_MODULES_DEFAULT.
# Dans chacun : une liste de modules, ou all (tous), ou none (aucun).
# Dépendances : module.sh déclare _AISBX_MODULE_REQUIRES[<nom>]="<module>…" ; un module
# actif entraîne ceux qu'il requiert.

_AISBX_ALL_MODULES=()                # modules présents dans modules/, remplie au chargement (§ 13)
declare -gA _AISBX_MODULE_REQUIRES=()   # module -> modules requis (déclarés par module.sh)

# _aisbx_modules_parse <source> <mots…>
#   Écrit : modules (liste validée, dépendances incluses, dans l'ordre de _AISBX_ALL_MODULES).
_aisbx_modules_parse() {
  local src="$1" w m dep i=0 bad=0 want=()
  shift
  for w; do
    case "$w" in
      all)  want+=("${_AISBX_ALL_MODULES[@]}") ;;
      none) ;;
      *)
        if _aisbx_in "$w" "${_AISBX_ALL_MODULES[@]}"; then
          want+=("$w")
        else
          _aisbx_err "module inconnu ($src) : $w. Modules : ${_AISBX_ALL_MODULES[*]}, all, none."
          bad=1
        fi ;;
    esac
  done
  [ "$bad" = 0 ] || return 1
  # Dépendances, transitives : want grandit pendant le parcours
  while [ "$i" -lt "${#want[@]}" ]; do
    w="${want[$i]}"
    i=$((i + 1))
    for dep in ${_AISBX_MODULE_REQUIRES[$w]:-}; do
      _aisbx_in "$dep" "${want[@]}" && continue
      if ! _aisbx_in "$dep" "${_AISBX_ALL_MODULES[@]}"; then
        _aisbx_err "module $w : requiert le module $dep, absent de modules/."
        return 1
      fi
      want+=("$dep")
    done
  done
  modules=()
  for m in "${_AISBX_ALL_MODULES[@]}"; do
    _aisbx_in "$m" "${want[@]}" && modules+=("$m")
  done
  return 0
}

# _aisbx_modules_requires : dépendances des modules actifs, « a requiert b », une par ligne.
#   Lit : modules.
_aisbx_modules_requires() {
  local m
  for m in "${modules[@]}"; do
    [ -n "${_AISBX_MODULE_REQUIRES[$m]:-}" ] && echo "$m requiert ${_AISBX_MODULE_REQUIRES[$m]}"
  done
  return 0
}

_aisbx_modules_default_alert() {
  _aisbx_warn "⚠️  AISBX_MODULES_DEFAULT non définie : tous les modules sont actifs. Ajoutez à ~/.bashrc :"
  echo "   export AISBX_MODULES_DEFAULT=all   # ou une liste : ${_AISBX_ALL_MODULES[*]}" >&2
}

# _aisbx_modules [--quiet]
#   Modules actifs pour une session du projet courant. Sans AISBX_MODULES_DEFAULT :
#   alerte (sauf --quiet) et, faute d'autre choix, tous les modules.
#   Écrit : modules, modules_src.
_aisbx_modules() {
  local file words=()
  file="$(_aisbx_project_conf_dir)/modules"
  if [ -n "${AISBX_MODULES:-}" ]; then
    modules_src="AISBX_MODULES"
    read -r -a words <<< "$AISBX_MODULES"
  elif [ -f "$file" ]; then
    modules_src="projet, $file"
    read -r -d '' -a words < <(sed 's/#.*//' "$file") || true
  elif [ -n "${AISBX_MODULES_DEFAULT:-}" ]; then
    modules_src="AISBX_MODULES_DEFAULT"
    read -r -a words <<< "$AISBX_MODULES_DEFAULT"
  else
    modules_src="tous, faute de AISBX_MODULES_DEFAULT"
    words=(all)
  fi
  [ -z "${AISBX_MODULES_DEFAULT:-}" ] && [ "${1:-}" != --quiet ] && _aisbx_modules_default_alert
  _aisbx_modules_parse "$modules_src" "${words[@]}"
}

# _aisbx_module_check <module>
#   Refuse la commande d'un module inactif : un projet restreint ne doit pas recevoir
#   par mégarde les identifiants d'un autre outil.  Lit : modules, modules_src.
_aisbx_module_check() {
  _aisbx_in "$1" "${modules[@]}" && return 0
  local list="${modules[*]:+${modules[*]} }$1"
  _aisbx_err "module $1 non actif pour ce projet (${modules[*]:-aucun module} ; source : $modules_src)."
  echo "   Pour ce projet : aisbx-modules $list" >&2
  echo "   Pour cette commande seulement : AISBX_MODULES=\"$list\" <commande>" >&2
  return 1
}

# _aisbx_need_module <module> : _aisbx_module_check, hors d'une session (ex. aisbx-code).
_aisbx_need_module() {
  local modules=() modules_src
  _aisbx_modules --quiet || return 1
  _aisbx_module_check "$1"
}

# _aisbx_mod_run <module> <outil> [arguments…]
#   _aisbx_run, refusé si <module> n'est pas actif (commandes publiques des modules).
_aisbx_mod_run() {
  local _aisbx_need="$1"
  shift
  _aisbx_run "$@"
}

# _aisbx_mod_call <hook> [arguments…]
#   Appelle le hook de chaque module de la liste modules qui le définit.
#   Retour : 1 si l'un d'eux a échoué (tous sont appelés).  Lit : modules.
_aisbx_mod_call() {
  local hook="$1" m rc=0
  shift
  for m in "${modules[@]}"; do
    declare -F "_aisbx_mod_${m}_$hook" >/dev/null || continue
    "_aisbx_mod_${m}_$hook" "$@" || rc=1
  done
  return $rc
}

# _aisbx_bin_arg <outil> <outil lancé>  (pour les hooks args)
#   Binaire natif de l'hôte, en ro : un seul exemplaire, mis à jour hors de l'image.
#   Un outil absent n'est une erreur que s'il est celui qu'on lance.  Écrit : extra_args.
_aisbx_bin_arg() {
  local bin
  if bin="$(_aisbx_tool_bin "$1")"; then
    extra_args+=(-v "$bin:/usr/local/bin/$1:ro")
  elif [ "$2" = "$1" ]; then
    _aisbx_err "binaire natif '$1' introuvable dans le PATH WSL2."
    return 1
  fi
  return 0
}

# _aisbx_doctor_bin <outil>  (pour les hooks doctor) : présence du binaire sur l'hôte.
_aisbx_doctor_bin() {
  local bin
  if bin="$(_aisbx_tool_bin "$1")"; then
    echo "✓ $1 : $bin"
  else
    echo "- $1 absent de l'hôte (sa commande aisbx-* sera indisponible)"
  fi
}

# _aisbx_modules_allow <fichier>
#   Écrit l'allowlist des modules actifs, montée sur le proxy.  Lit : modules.
_aisbx_modules_allow() {
  local m tmp
  tmp="$(mktemp "$1.XXXXXX")" || return 1
  {
    echo "# Généré à chaque lancement : domaines des modules actifs (${modules[*]:-aucun})"
    echo "aisbx-modules.invalid"   # squid refuse une liste vide
    for m in "${modules[@]}"; do
      [ -f "$AISBX_HOME/modules/$m/allowlist.txt" ] && cat "$AISBX_HOME/modules/$m/allowlist.txt"
    done
  } > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$1" && return 0
  command rm -f -- "$tmp"
  return 1
}


# === 4. Hôte ==================================================================

# _aisbx_prepare_host
#   Crée chaque source montée qui manque. Sinon, Docker crée un dossier root à sa
#   place (un fichier devient un dossier), ou échoue sous un parent monté en ro.
#   Lit : modules (hook prepare).
_aisbx_prepare_host() {
  mkdir -p "$AISBX_HOME/state" || return 1
  _aisbx_mod_call prepare || return 1
  [ -f "$HOME/.gitconfig" ] || touch "$HOME/.gitconfig"
  # known_hosts propre à la sandbox (rw) : l'agent ne peut pas altérer celui de l'hôte.
  if [ ! -f "$AISBX_HOME/state/known_hosts" ]; then
    if [ -f "$HOME/.ssh/known_hosts" ]; then
      cp "$HOME/.ssh/known_hosts" "$AISBX_HOME/state/known_hosts"
    else
      touch "$AISBX_HOME/state/known_hosts"
    fi
    chmod 600 "$AISBX_HOME/state/known_hosts"
  fi
}


# === 5. Images ================================================================
# ai-sandbox:latest   image de base (aisbx-build), label aisbx.dockerfile = hash du Dockerfile
# ai-sandbox:<id>     image du projet (_aisbx_project_image), label aisbx.project = clé de cache

_aisbx_dockerfile_hash() { sha256sum "$AISBX_HOME/Dockerfile" | cut -c1-12; }

# _aisbx_check_image
#   Retour : 0 = à jour, 1 = absente, 2 = obsolète (Dockerfile modifié depuis aisbx-build).
_aisbx_check_image() {
  local label
  if ! label="$(_aisbx_image_label ai-sandbox:latest aisbx.dockerfile)"; then
    _aisbx_err "image ai-sandbox:latest absente. Lancez aisbx-build."
    return 1
  fi
  [ "$label" = "$(_aisbx_dockerfile_hash)" ] && return 0
  _aisbx_warn "Image obsolète (Dockerfile modifié depuis la construction) : lancez aisbx-build."
  return 2
}

# _aisbx_packages_dockerfile <fichier packages>
#   Sortie : Dockerfile qui ajoute les paquets déclarés à ai-sandbox:latest.
#   Format du fichier (# = commentaire, plusieurs paquets par ligne) :
#     apt: ffmpeg poppler-utils
#     uv:  yt-dlp[default] trafilatura
#     npm: @mermaid-js/mermaid-cli
#   Chaque nom est validé par liste blanche de caractères : rien ne peut s'injecter
#   dans les commandes RUN générées. Toute ligne invalide est une erreur.
_aisbx_packages_dockerfile() {
  local line kind items p apt=() uv=() npm=() n=0 bad=0
  # Regex en variables : en ERE, « ] » doit être le premier caractère de la classe.
  local re_apt='^[a-z0-9][a-z0-9+.-]*$' re_uv='^[][A-Za-z0-9._,=<>~!-]+$' re_npm='^[@A-Za-z0-9._/=<>~^-]+$'
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line="${line%%#*}"
    [[ "$line" =~ ^[[:space:]]*$ ]] && continue
    if [[ ! "$line" =~ ^[[:space:]]*(apt|uv|npm)[[:space:]]*:(.*)$ ]]; then
      _aisbx_err "$1:$n : ligne attendue « apt: … », « uv: … » ou « npm: … »"; bad=1; continue
    fi
    kind="${BASH_REMATCH[1]}"
    read -r -a items <<< "${BASH_REMATCH[2]}"   # découpage sans expansion glob (yt-dlp[default])
    for p in "${items[@]}"; do
      case "$kind" in
        apt) [[ "$p" =~ $re_apt ]] && { apt+=("$p"); continue; } ;;
        uv)  [[ "$p" =~ $re_uv ]]  && { uv+=("$p");  continue; } ;;
        npm) [[ "$p" =~ $re_npm ]] && { npm+=("$p"); continue; } ;;
      esac
      _aisbx_err "$1:$n : paquet $kind invalide : $p"; bad=1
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

# _aisbx_project_image <conf> <id>
#   Construit ai-sandbox:<id> depuis <conf>/Dockerfile (prioritaire) ou <conf>/packages.
#   Clé de cache = Dockerfile effectif + Id de l'image de base : la construction n'a lieu
#   que si l'un des deux a changé.
#   Écrit : image (inchangée s'il n'y a ni Dockerfile ni packages).
_aisbx_project_image() {
  local conf="$1" id="$2" df key
  if [ -f "$conf/Dockerfile" ]; then
    df="$(cat "$conf/Dockerfile")" || return 1
  elif [ -f "$conf/packages" ]; then
    df="$(_aisbx_packages_dockerfile "$conf/packages")" || return 1
  else
    return 0
  fi
  key="$( { printf '%s\n' "$df"; _aisbx_ctr image inspect -f '{{.Id}}' ai-sandbox:latest; } | sha256sum | cut -c1-12)"
  if [ "$(_aisbx_image_label "ai-sandbox:$id" aisbx.project)" != "$key" ]; then
    _aisbx_warn "Construction de l'image du projet (ai-sandbox:$id)…"
    _aisbx_ctr build -q --label aisbx.project="$key" -t "ai-sandbox:$id" - <<< "$df" >/dev/null || return 1
  fi
  image="ai-sandbox:$id"
}


# === 6. Session : Compose et contrôle =========================================

# _aisbx_compose <arguments de docker compose…>
#   docker compose avec les variables attendues par docker-compose.base.yml.
#   Podman : docker-compose autonome, branché sur le socket de Podman. Ce dernier refuse les
#   options uid=/gid= d'un tmpfs, d'où AISBX_TMPFS_OPTS (le conteneur n'a qu'un utilisateur).
#   Lit : proj, compose_args, image, allow_file, modules_allow.
_aisbx_compose() {
  local cmd=(docker compose)
  if [ "$(_aisbx_engine)" = podman ]; then
    cmd=(env DOCKER_HOST="unix://$(_aisbx_podman_socket)" AISBX_TMPFS_OPTS=mode=1777 docker-compose)
  fi
  AISBX_HOME="$AISBX_HOME" \
  PROJECT_DIR="$PWD" \
  HOST_UID="$(id -u)" \
  HOST_GID="$(id -g)" \
  AISBX_IMAGE="$image" \
  AISBX_ALLOW_FILE="$allow_file" \
  AISBX_MODULES_ALLOW_FILE="$modules_allow" \
    "${cmd[@]}" -p "$proj" "${compose_args[@]}" "$@"
}

# _aisbx_check_config
#   Contrôle la configuration résolue par Compose (base + sandbox.yml du projet),
#   avant le lancement. Refuse le lancement si :
#     - durcissement (toujours) : privilèges, capabilities, espaces de noms de l'hôte,
#       montage du socket Docker, de $HOME ou du dépôt de la sandbox ;
#       avec Podman, aussi : montage de son socket, userns_mode autre que keep-id ;
#     - réseau (sauf AISBX_NET=open) : l'agent pourrait sortir autrement que par le proxy.
#   Les montages ajoutés par le wrapper (extra_args) ne font pas partie de cette
#   configuration : ils sont construits ici, à partir de sources sûres.
#   Lit : conf (+ celles de _aisbx_compose).
_aisbx_check_config() {
  command -v jq >/dev/null 2>&1 || { _aisbx_err "jq est requis sur l'hôte (sudo apt install jq)."; return 1; }
  local cfg problems net=1
  [ "${AISBX_NET:-}" = open ] && net=0
  cfg="$(_aisbx_compose config --format json 2>&1)" || { _aisbx_err "docker compose config a échoué :"; echo "$cfg" >&2; return 1; }
  # Une ligne par problème ; $aisbx et $aisbxr = AISBX_HOME tel que saisi et résolu.
  problems="$(jq -r --argjson net "$net" --arg engine "$(_aisbx_engine)" \
      --arg home "$(realpath "$HOME")" \
      --arg aisbx "${AISBX_HOME%/}" --arg aisbxr "$(realpath "$AISBX_HOME")" '
    .services.agent as $a
    # --- Durcissement ---
    | (if $a.privileged == true then "privileged: true" else empty end),
      (if (($a.cap_add // []) | length) > 0 then "cap_add : \($a.cap_add | join(", "))" else empty end),
      (if (($a.cap_drop // []) | any(. == "ALL")) | not then "cap_drop ne contient plus ALL" else empty end),
      (if (($a.security_opt // []) | any(. == "no-new-privileges:true")) | not
         then "security_opt ne contient plus no-new-privileges:true" else empty end),
      ($a | to_entries[] | select((.key == "pid" or .key == "ipc" or .key == "userns_mode") and .value == "host")
         | "\(.key): host"),
      (if $engine == "podman" and $a.userns_mode != "keep-id" then "userns_mode différent de keep-id" else empty end),
      (if (($a.devices // []) | length) > 0 then "devices exposés à l’agent" else empty end),
      (($a.volumes // [])[] | select(.type == "bind") | .source as $s
         | if ($s | test("docker\\.sock$")) then "socket Docker monté (\($s))"
           elif $engine == "podman" and ($s | test("podman\\.sock$")) then "socket Podman monté (\($s))"
           elif ($home + "/" | startswith($s + "/")) then "montage de \($s) (contient $HOME)"
           elif ([$aisbx, $aisbxr] | any(. + "/" | startswith($s + "/"))) then "montage de \($s) (contient le dépôt de la sandbox)"
           elif ([$aisbx, $aisbxr] | any(. as $p | $s | startswith($p + "/"))) and ($s | endswith("/state/known_hosts") | not)
             then "montage de \($s) (dans le dépôt de la sandbox)"
           else empty end),
    # --- Réseau ---
      (if $net == 0 then empty else
        (if ($a.network_mode // "") != "" then "network_mode défini (\($a.network_mode))" else empty end),
        (if (($a.networks // {}) | keys) != ["aisbx-internal"]
           then "réseaux de l’agent : \(($a.networks // {}) | keys | join(", ")) (attendu : aisbx-internal seul)" else empty end),
        (if .networks["aisbx-internal"].internal != true then "le réseau aisbx-internal n’est pas internal: true" else empty end),
        (if ((.services.proxy.networks // {}) | has("aisbx-internal")) | not then "le proxy n’est pas sur aisbx-internal" else empty end),
        (if ($a.environment.HTTPS_PROXY // "") != "http://proxy:3128" or ($a.environment.HTTP_PROXY // "") != "http://proxy:3128"
           then "HTTP(S)_PROXY ne pointe pas vers http://proxy:3128" else empty end)
      end)
  ' <<< "$cfg")" || { _aisbx_err "configuration Compose illisible par jq."; return 1; }
  [ -z "$problems" ] && return 0
  _aisbx_err "configuration de la sandbox non sûre, lancement refusé :"
  sed 's/^/   - /' <<< "$problems" >&2
  echo "   Corrigez ${conf}/sandbox.yml (AISBX_NET=open ne lève que les contrôles réseau)." >&2
  return 1
}


# === 7. Session : montages dynamiques =========================================
# Montages qui dépendent de l'hôte (binaires, fichiers présents ou non) : impossibles
# à exprimer dans docker-compose.base.yml. Toutes ces fonctions écrivent : extra_args.

# Montages des outils : hook args des modules (§ 3).

# _aisbx_home_args
#   Config SSH et clés publiques en ro.
_aisbx_home_args() {
  local f
  # Jamais les clés privées : la signature passe par l'agent SSH (AISBX_SSH=1)
  [ -f "$HOME/.ssh/config" ] && extra_args+=(-v "$HOME/.ssh/config:/home/dev/.ssh/config:ro")
  for f in "$HOME"/.ssh/*.pub; do
    [ -f "$f" ] && extra_args+=(-v "$f:/home/dev/.ssh/$(basename "$f"):ro")
  done
}

# _aisbx_ssh_args
#   Avec AISBX_SSH=1 : relaie la socket de l'agent SSH de l'hôte.
_aisbx_ssh_args() {
  [ "${AISBX_SSH:-0}" = 1 ] || return 0
  if [ -n "$SSH_AUTH_SOCK" ] && [ -S "$SSH_AUTH_SOCK" ]; then
    extra_args+=(-v "$SSH_AUTH_SOCK:/tmp/ssh-agent.sock" -e SSH_AUTH_SOCK=/tmp/ssh-agent.sock)
    _aisbx_warn "Agent SSH relayé : l'agent peut signer avec vos clés chargées (ssh-add -l)."
  else
    _aisbx_warn "AISBX_SSH=1 mais aucun ssh-agent actif : lancez 'eval \"\$(ssh-agent -s)\"' puis 'ssh-add -t 3600 <clé>'."
  fi
}

# _aisbx_project_args
#   .git/hooks en ro, et fichiers secrets du projet recouverts par /dev/null (AISBX_MASK).
#   Recherche limitée à 3 niveaux, hors dossiers de dépendances et de build (lents sur drvfs).
_aisbx_project_args() {
  # Les hooks git s'exécutent sur l'hôte : l'agent ne doit pas pouvoir les écrire.
  [ -d "$PWD/.git/hooks" ] && extra_args+=(-v "$PWD/.git/hooks:$PWD/.git/hooks:ro")

  [ "${AISBX_MASK:-}" = none ] && return 0
  local patterns=() expr=() p f
  read -r -a patterns <<< "${AISBX_MASK:-.env .env.* *.pem *.key *.p12 *.pfx}"
  for p in "${patterns[@]}"; do expr+=(-o -name "$p"); done   # -name a -o -name b …
  [ ${#expr[@]} -gt 0 ] || return 0
  expr=("${expr[@]:1}")                                        # sans le premier -o
  while IFS= read -r -d '' f; do
    case "$f" in
      *:*) _aisbx_warn "Non masqué (':' dans le chemin) : $f"; continue ;;   # « : » casse la syntaxe -v
    esac
    extra_args+=(-v "/dev/null:$f:ro")
  done < <(find "$PWD" -maxdepth 3 \( -name node_modules -o -name .git -o -name .venv -o -name __pycache__ \
                                     -o -name dist -o -name build -o -name target -o -name vendor \
                                     -o -name .next -o -name .terraform -o -name .cache \) -prune -o \
             -type f \( "${expr[@]}" \) ! -name '*.example' ! -name '*.sample' ! -name '*.template' \
             -print0 2>/dev/null)
}


# _aisbx_label_args <outil lancé>
#   Invite propre à chaque conteneur : aisbx:<projet>:<session> (le Dockerfile ajoute l'utilisateur).
_aisbx_label_args() {
  local project="${PWD##*/}" session="${AISBX_SESSION:-$1}"
  [ "$session" = bash ] && session=shell
  project="${project//[^A-Za-z0-9._-]/_}"
  extra_args+=(-e "AISBX_LABEL=aisbx:$project:$session")
}


# === 8. Session : audit =======================================================
# L'agent peut écrire dans le projet et dans quelques fichiers de l'hôte. Certains
# sont ensuite exécutés ou lus hors sandbox : on compare leur empreinte avant et
# après la session, et on alerte en cas de changement.

# _aisbx_fingerprint
#   Sortie : « <sha256>  <fichier> » par fichier surveillé, trié.
#   Hook fingerprint de TOUS les modules, actifs ou non : ce qui compte est ce que l'hôte
#   exécute (ex. .claude/settings.json reste surveillé pendant une session opencode).
_aisbx_fingerprint() {
  {
    local f modules=("${_AISBX_ALL_MODULES[@]}")
    for f in "${_AISBX_WATCHED[@]}"; do [ -f "$f" ] && sha256sum -- "$f"; done
    find .git/hooks -type f -exec sha256sum {} + 2>/dev/null
    _aisbx_mod_call fingerprint
  } | sort -k2
}

# _aisbx_audit <empreinte avant la session>
#   Affiche les fichiers modifiés et les clés git dangereuses de .git/config.
_aisbx_audit() {
  local after
  after="$(_aisbx_fingerprint)"
  [ "$1" = "$after" ] && return 0
  echo "⚠️  [aisbx] Fichiers exécutés ou lus par l'hôte modifiés pendant la session :" >&2
  diff <(echo "$1") <(echo "$after") | grep '^[<>]' | awk '{print "   " $NF}' | sort -u >&2
  git config --file .git/config --get-regexp \
    '^(core\.(hookspath|fsmonitor|sshcommand|pager|editor)|credential\.|filter\.|diff\..*\.(textconv|command)|alias\.|include)' \
    2>/dev/null | sed 's/^/   git: /' >&2
  echo "   Vérifiez (git diff ; avec Claude Code : mcpServers / allowedTools / hasTrustDialogAccepted de ~/.claude.json, mémoire Claude)" >&2
  echo "   avant toute commande sur l'hôte." >&2
}


# === 9. Session : proxy et refus ==============================================
# Le journal squid (aisbx.log) disparaît avec le conteneur proxy. Les refus sont donc
# recopiés hors du projet, dans projects/<id>/proxy-filter/ (l'agent ne peut pas le modifier) :
#   denied.log  tous les refus, cumulés : <horodatage UTC> <statut> <méthode> <hôte> <port> <URL>
#   denied.txt  résumé par hôte et port (régénéré)
#   hosts.txt   hôtes à motif « domaine », au format allowlist (régénéré)
#   .state      "<id du conteneur proxy> <lignes de aisbx.log déjà relevées>"
#   .lock       verrou flock (sessions parallèles du même projet)

# _aisbx_proxy_container <projet compose>
#   Sortie : id du conteneur proxy en cours d'exécution, rien s'il n'y en a pas.
_aisbx_proxy_container() {
  _aisbx_ctr ps -q --filter "label=com.docker.compose.project=$1" --filter "label=com.docker.compose.service=proxy" 2>/dev/null | head -n1
}

# Sortie : dossier proxy-filter du projet courant (créé au besoin).
_aisbx_filter_dir() {
  local dir
  dir="$(_aisbx_project_conf_dir)/proxy-filter"
  mkdir -p "$dir" && echo "$dir"
}

# _aisbx_denied_sync <projet compose> <dossier proxy-filter>
#   Ajoute à denied.log les refus du proxy pas encore relevés. Ne fait rien sans proxy actif.
_aisbx_denied_sync() {
  local c id
  c="$(_aisbx_proxy_container "$1")"
  [ -n "$c" ] || return 0
  id="$(_aisbx_ctr inspect -f '{{.Id}}' "$c" 2>/dev/null)" || return 0
  (   # sous-shell : le verrou (fd 9) est relâché à sa sortie
    flock -w 10 9 || { _aisbx_warn "proxy-filter verrouillé : refus non relevés (relancez aisbx-denied)."; exit 0; }
    sid="" n=0 tmp="$2/.aisbx.log.tmp"
    read -r sid n 2>/dev/null < "$2/.state"
    { [ "$sid" = "$id" ] && [[ "$n" =~ ^[0-9]+$ ]]; } || n=0   # nouveau proxy : tout relire
    _aisbx_ctr exec "$c" cat /var/log/squid/aisbx.log > "$tmp" 2>/dev/null || { rm -f "$tmp"; exit 0; }
    total="$(wc -l < "$tmp")"
    [ "$total" -ge "$n" ] || n=0                                 # journal tronqué : tout relire
    # Lignes complètes seulement (NR <= total) ; refus = TCP_DENIED (ou NONE*/403 selon la version)
    awk -v n="$n" -v total="$total" \
      'NR > n && NR <= total && ($2 ~ /DENIED/ || $2 ~ /^NONE[^ ]*\/403$/)' "$tmp" >> "$2/denied.log"
    printf '%s %s\n' "$id" "$total" > "$2/.state"
    rm -f "$tmp"
  ) 9> "$2/.lock"
}

# _aisbx_denied_aggregate <denied.log> [horodatage minimal]
#   Sortie : « <refus> <hôte> <port> <dernier refus> <motif> », du plus fréquent au moins fréquent.
#   Motif « port » : CONNECT hors 443/22 ou HTTP hors 80/443, l'allowlist n'y peut rien ;
#   « domaine » : à autoriser au besoin.
_aisbx_denied_aggregate() {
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

_aisbx_denied_header() { printf '%-6s %-45s %-6s %-21s %s\n' refus hôte port "dernier refus" motif; }

# _aisbx_denied_refresh <dossier proxy-filter>
#   Régénère denied.txt et hosts.txt à partir de denied.log.
_aisbx_denied_refresh() {
  local rows
  rows="$(_aisbx_denied_aggregate "$1/denied.log")"
  if [ -n "$rows" ]; then
    { _aisbx_denied_header; echo "$rows"; } > "$1/denied.txt"
  else
    : > "$1/denied.txt"
  fi
  awk '$5 == "domaine" { print $2 }' <<< "$rows" | sort -u > "$1/hosts.txt"
}

# _aisbx_denied_report <projet compose> <début de la session, horodatage UTC>
#   Relève les refus et affiche ceux de la session. À appeler avant l'arrêt du proxy.
_aisbx_denied_report() {
  local dir rows
  dir="$(_aisbx_filter_dir)" || return 0
  _aisbx_denied_sync "$1" "$dir"
  _aisbx_denied_refresh "$dir"
  rows="$(_aisbx_denied_aggregate "$dir/denied.log" "$2")"
  [ -n "$rows" ] || return 0
  _aisbx_warn "Connexions refusées par le proxy pendant la session :"
  { _aisbx_denied_header; echo "$rows"; } | sed 's/^/   /' >&2
  _aisbx_warn "Motif « domaine » : aisbx-allow <domaine> (ce projet) ou proxy/allowlist.txt (toutes les sandboxes)."
  _aisbx_warn "Motif « port » : seuls 443 et 22 sont autorisés en tunnel (CONNECT), 80 et 443 en HTTP."
  _aisbx_warn "Historique cumulé : $dir (aisbx-denied, aisbx-denied --hosts)"
}

# _aisbx_proxy_cleanup
#   Arrête le proxy du projet quand plus aucune session (conteneur one-off) n'est ouverte.
#   Lit : proj (+ celles de _aisbx_compose).  Retour : toujours 0.
_aisbx_proxy_cleanup() {
  local running
  running="$(_aisbx_ctr ps -q --filter "label=com.docker.compose.project=$proj" --filter "label=com.docker.compose.oneoff=True" 2>/dev/null)"
  [ -z "$running" ] && _aisbx_compose down --remove-orphans >/dev/null 2>&1
  return 0
}


# === 10. Lanceur ==============================================================

# _aisbx_run <outil> [arguments…]
#   Lance <outil> dans la sandbox du projet courant. Déclare les variables de session.
#   Lit : _aisbx_need (module exigé, posé par _aisbx_mod_run).
#   Retour : code de sortie de l'outil.
_aisbx_run() {
  _aisbx_check_env || return 1
  _aisbx_check_engine || return 1
  local tool="$1" id conf proj allow_file image modules=() modules_src modules_allow
  id="$(_aisbx_project_id)"
  conf="$AISBX_HOME/projects/$id"
  proj="aisbx-$id"

  # 1. Modules actifs, hôte et image de base
  _aisbx_modules || return 1
  if [ -n "${_aisbx_need:-}" ]; then _aisbx_module_check "$_aisbx_need" || return 1; fi
  _aisbx_prepare_host || return 1
  _aisbx_check_image; [ $? = 1 ] && return 1   # obsolète (2) : simple avertissement

  # 2. Fichiers Compose : base, Podman, modules actifs, sandbox.yml du projet, mode réseau ouvert
  local m extra_args=() run_args=() compose_args=(-f "$AISBX_HOME/docker-compose.base.yml")
  [ "$(_aisbx_engine)" = podman ] && compose_args+=(-f "$AISBX_HOME/docker-compose.podman.yml")
  for m in "${modules[@]}"; do
    [ -f "$AISBX_HOME/modules/$m/compose.yml" ] && compose_args+=(-f "$AISBX_HOME/modules/$m/compose.yml")
  done
  [ -f "$conf/sandbox.yml" ] && compose_args+=(-f "$conf/sandbox.yml")
  if [ -f "./.sandbox.yml" ]; then   # ancien emplacement, dans le projet
    _aisbx_warn "./.sandbox.yml est IGNORÉ (l'agent pouvait le modifier). Importez-le avec aisbx-init, puis supprimez-le."
  fi
  if [ "${AISBX_NET:-}" = open ]; then
    compose_args+=(-f "$AISBX_HOME/docker-compose.open.yml")
    _aisbx_warn "AISBX_NET=open : accès Internet direct, SANS filtrage."
  fi

  # 3. Allowlists (projet, modules) et image du projet, puis contrôle de la configuration résolue
  allow_file="$AISBX_HOME/proxy/empty.txt"
  [ -s "$conf/allow" ] && allow_file="$conf/allow"
  modules_allow="$conf/allow.modules"
  mkdir -p "$conf" && _aisbx_modules_allow "$modules_allow" || return 1
  image="ai-sandbox:latest"
  _aisbx_project_image "$conf" "$id" || return 1
  _aisbx_check_config || return 1

  # 4. Montages dynamiques
  _aisbx_mod_call args "$tool" || return 1
  _aisbx_home_args
  _aisbx_ssh_args
  _aisbx_project_args
  _aisbx_label_args "$tool"
  [ -n "${AISBX_RUN_ARGS:-}" ] && read -r -a run_args <<< "$AISBX_RUN_ARGS"

  # 5. Session
  local before rc start
  before="$(_aisbx_fingerprint)"
  start="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  _aisbx_compose run --rm "${run_args[@]}" "${extra_args[@]}" agent "$@"
  rc=$?

  # 6. Après la session
  _aisbx_audit "$before"
  _aisbx_denied_report "$proj" "$start"   # avant l'arrêt du proxy, qui efface son journal
  _aisbx_proxy_cleanup
  return $rc
}


# === 11. Configuration du projet ==============================================

# _aisbx_write_project_yml <fichier>
#   Écrit un sandbox.yml minimal : le projet monté, et le repère de aisbx-init.
_aisbx_write_project_yml() {
  cat << EOF > "$1"
# Sandbox du projet : $(realpath "$PWD")
# Fusionné avec docker-compose.base.yml (les volumes s'ajoutent, par chemin cible).
services:
  agent:
    volumes:
      - \${PROJECT_DIR}:\${PROJECT_DIR}
      # Exemple de masquage : - /dev/null:\${PROJECT_DIR}/secrets.json:ro
      $_AISBX_INIT_MARKER
EOF
}

# _aisbx_write_project_modules <fichier>
#   Écrit le choix de modules du projet (lu par _aisbx_modules).  Lit : modules.
_aisbx_write_project_modules() {
  {
    echo "# Modules actifs dans les sessions de ce projet (aisbx-modules) : un ou plusieurs"
    echo "# par ligne, all (tous) ou none (aucun). Modules : ${_AISBX_ALL_MODULES[*]}"
    printf '%s\n' "${modules[@]:-none}"
  } > "$1"
}

# _aisbx_add_volume <chemin absolu> <ro|rw> <sandbox.yml>
#   Ajoute le montage "<abs>:<abs>:<mode>" après le repère, ou met à jour son mode
#   s'il existe déjà. Réécrit le fichier en place (cat >) pour garder ses droits.
_aisbx_add_volume() {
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
    MARK="$_AISBX_INIT_MARKER" LINE="$line" awk '
      { print }
      index($0, ENVIRON["MARK"]) { print ENVIRON["LINE"] }
    ' "$file" > "$tmp"
  fi && cat "$tmp" > "$file"
  rc=$?
  command rm -f -- "$tmp"
  return $rc
}

# _aisbx_validate_dir <chemin saisi>
#   Sortie : chemin absolu, si le dossier peut être monté. Refuse les chemins qui
#   exposeraient le dépôt de la sandbox, $HOME ou ses dossiers cachés (configs, clés).
_aisbx_validate_dir() {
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
  case "$(realpath "$AISBX_HOME")/" in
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

# _aisbx_init_add <chemin absolu validé> <ro|rw>
#   Ajoute le montage à sandbox.yml et le note pour le bilan de aisbx-init.
#   Lit : file (sandbox.yml).  Écrit : added.
_aisbx_init_add() {
  if _aisbx_add_volume "$1" "$2" "$file"; then
    echo "  + $1 ($2)"
    added+=("$1 ($2)")
  else
    echo "  ! Échec de l'écriture dans $file." >&2
    return 1
  fi
}


# === 12. Commandes publiques ==================================================

# Shell de la sandbox, avec les outils des modules actifs (aisbx-claude, aisbx-code… : modules/<nom>/module.sh)
aisbx-shell() { _aisbx_run bash "$@"; }

# Shell root éphémère (installations perdues à la sortie ; besoins durables : aisbx-edit packages)
aisbx-root() {
  AISBX_SESSION=root AISBX_RUN_ARGS="-u root --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER --cap-add SETUID --cap-add SETGID" \
    _aisbx_run bash "$@"
}

# Construit l'image de base (arguments supplémentaires transmis à docker build, ex. --no-cache)
aisbx-build() {
  [ -n "$AISBX_HOME" ] || { _aisbx_err "AISBX_HOME non défini."; return 1; }
  _aisbx_check_cli || return 1
  _aisbx_ctr build \
    --build-arg HOST_USER="$USER" \
    --build-arg HOST_UID="$(id -u)" \
    --build-arg HOST_GID="$(id -g)" \
    --label aisbx.dockerfile="$(_aisbx_dockerfile_hash)" \
    -t ai-sandbox:latest "$@" "$AISBX_HOME"
}

# Autorise des domaines pour le projet courant (sans argument : affiche la liste)
aisbx-allow() {
  _aisbx_check_env || return 1
  local conf d
  conf="$(_aisbx_project_conf_dir)"
  if [ $# -eq 0 ]; then
    [ -f "$conf/allow" ] && cat "$conf/allow" || echo "(aucun domaine propre à ce projet)"
    return 0
  fi
  mkdir -p "$conf"
  for d in "$@"; do
    case "$d" in
      *[!a-zA-Z0-9.-]*|"") _aisbx_err "domaine invalide : $d"; continue ;;   # rien d'autre dans un fichier squid
    esac
    grep -qxF -- "$d" "$conf/allow" 2>/dev/null || echo "$d" >> "$conf/allow"
    echo "  + $d"
  done
  echo "Pris en compte au prochain lancement (proxy redémarré quand aucune session n'est ouverte)."
}

# Ouvre un fichier de configuration du projet : sandbox.yml (défaut), allow, packages, Dockerfile ou modules.
# Un fichier absent est créé à partir d'un modèle.
aisbx-edit() {
  _aisbx_check_env || return 1
  local conf name="${1:-sandbox.yml}"
  case "$name" in
    sandbox.yml|allow|packages|Dockerfile|modules) ;;
    *) _aisbx_err "fichier attendu : sandbox.yml, allow, packages, Dockerfile ou modules"; return 1 ;;
  esac
  conf="$(_aisbx_project_conf_dir)"
  mkdir -p "$conf"
  if [ ! -f "$conf/$name" ]; then
    case "$name" in
      sandbox.yml) _aisbx_write_project_yml "$conf/sandbox.yml" ;;
      modules)
        # Modèle : le choix actuel, pour qu'un fichier non modifié ne change rien
        local modules=() modules_src
        _aisbx_modules --quiet || return 1
        _aisbx_write_project_modules "$conf/modules"
        ;;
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
        [ -f "$conf/packages" ] && _aisbx_warn "Dockerfile prioritaire : $conf/packages sera ignoré."
        ;;
    esac
  fi
  "${EDITOR:-vi}" "$conf/$name"
}

# Ajoute des répertoires supplémentaires à monter (saisie interactive) dans le
# sandbox.yml du projet, et importe l'ancien ./.sandbox.yml s'il existe.
aisbx-init() {
  _aisbx_check_env || return 1
  local conf file dir abs mode added=()
  conf="$(_aisbx_project_conf_dir)"
  file="$conf/sandbox.yml"
  mkdir -p "$conf" || return 1

  if [ ! -f "$file" ]; then
    _aisbx_write_project_yml "$file"
    echo "Fichier créé : $file"
  elif ! grep -qF -- "$_AISBX_INIT_MARKER" "$file"; then
    _aisbx_err "marqueur absent de $file."
    echo "Ajoutez cette ligne à la fin de la liste 'volumes:' du service agent, puis relancez :" >&2
    echo "      $_AISBX_INIT_MARKER" >&2
    return 1
  else
    echo "$file existe déjà : ajout de répertoires supplémentaires."
  fi

  # Import de l'ancien ./.sandbox.yml : seules les lignes "<abs>:<abs>:<ro|rw>"
  if [ -f ./.sandbox.yml ]; then
    echo "Import des montages de l'ancien ./.sandbox.yml :"
    while IFS= read -r dir; do
      abs="$(_aisbx_validate_dir "${dir%%:*}")" && _aisbx_init_add "$abs" "${dir##*:}"
    done < <(sed -nE 's#^[[:space:]]*-[[:space:]]*"(/[^:"]+):\1:(ro|rw)"[[:space:]]*$#\1:\2#p' ./.sandbox.yml)
    echo "Vérifiez $file puis supprimez ./.sandbox.yml (les autres réglages manuels ne sont pas importés)."
  fi

  while true; do
    read -e -r -p "Répertoire à monter (vide pour terminer) : " dir || { echo; break; }
    [ -z "$dir" ] && break
    abs="$(_aisbx_validate_dir "$dir")" || continue
    while true; do
      read -r -p "Accès [ro/rw] (défaut ro) : " mode || mode=ro
      mode="${mode:-ro}"
      case "$mode" in
        ro|rw) break ;;
        *) echo "  ! Réponse attendue : ro ou rw." >&2 ;;
      esac
    done
    _aisbx_init_add "$abs" "$mode"
  done

  if [ ${#added[@]} -gt 0 ]; then
    echo "Répertoires ajoutés/mis à jour :"
    printf '  - %s\n' "${added[@]}"
    echo "Relancez la sandbox (aisbx-shell, ou la commande de votre outil) pour les prendre en compte."
  else
    echo "Aucun répertoire supplémentaire ajouté."
  fi
}

# Affiche les requêtes vues par le proxy du projet courant (Ctrl-C pour quitter)
aisbx-netlog() {
  _aisbx_check_env || return 1
  local c
  c="$(_aisbx_proxy_container "aisbx-$(_aisbx_project_id)")"
  [ -n "$c" ] || { _aisbx_err "aucun proxy actif pour ce projet (aucune session ouverte)."; return 1; }
  # Sans les tests de santé du proxy (127.0.0.1), toutes les 2 s avec Podman
  _aisbx_ctr exec "$c" sh -c '
    log=/var/log/squid/access.log
    grep -v " 127\.0\.0\.1 NONE_NONE/" "$log" | tail -n 50
    tail -n 0 -f "$log" | grep --line-buffered -v " 127\.0\.0\.1 NONE_NONE/"'
}

# Reprend l'écran d'une session ouverte sur le projet courant, depuis un autre terminal :
#   aisbx-join                     la seule session ouverte (sinon, affiche la liste)
#   aisbx-join <session|conteneur> claude, shell, code… ou un nom de la liste
# Le clavier est partagé ; Ctrl-] puis d pour quitter sans fermer la session.
aisbx-join() {
  _aisbx_check_env || return 1
  [ $# -le 1 ] || { _aisbx_err "usage : aisbx-join [session|conteneur]"; return 1; }
  local proj name age session row names=() rows=() found=()
  proj="aisbx-$(_aisbx_project_id)"
  while IFS='|' read -r name age; do
    # Sans TTY (aisbx-doctor --smoke) : pas d'écran à reprendre
    [ "$(_aisbx_ctr inspect -f '{{.Config.Tty}}' "$name" 2>/dev/null)" = true ] || continue
    session="$(_aisbx_ctr inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$name" 2>/dev/null \
      | sed -n 's/^AISBX_LABEL=aisbx:[^:]*://p')"
    row="$(printf '%-8s %-50s %s' "${session:-?}" "$name" "$age")"
    names+=("$name")
    rows+=("$row")
    if [ -z "${1:-}" ] || [ "$1" = "$session" ] || [ "$1" = "$name" ]; then found+=("$name"); fi
  done < <(_aisbx_ctr ps --filter "label=com.docker.compose.project=$proj" --filter "label=com.docker.compose.oneoff=True" \
             --format '{{.Names}}|{{.RunningFor}}' 2>/dev/null)

  [ ${#names[@]} -gt 0 ] || { _aisbx_err "aucune session ouverte pour ce projet."; return 1; }
  if [ ${#found[@]} -ne 1 ]; then
    if [ ${#found[@]} -eq 0 ]; then
      _aisbx_err "aucune session « $1 » pour ce projet. Sessions ouvertes :"
    else
      _aisbx_warn "Plusieurs sessions : précisez aisbx-join <session|conteneur>."
    fi
    printf '   %s\n' "${rows[@]}" >&2
    return 1
  fi

  _aisbx_warn "Connexion à ${found[0]} : Ctrl-] puis d pour quitter. Clavier partagé : quitter l'outil ferme la session d'origine."
  # Ctrl-P Ctrl-Q (défaut de Docker) gênerait bash et les TUI, qui utilisent Ctrl-P
  _aisbx_ctr attach --sig-proxy=false --detach-keys='ctrl-],d' "${found[0]}"
}

# Connexions refusées par le proxy du projet courant, cumulées dans projects/<id>/proxy-filter/
#   aisbx-denied           résumé par hôte et port (refus, dernier refus, motif)
#   aisbx-denied --hosts   hôtes à autoriser, un par ligne : aisbx-allow $(aisbx-denied --hosts)
#   aisbx-denied --clear   vide l'historique
aisbx-denied() {
  _aisbx_check_env || return 1
  case "${1:-}" in
    ""|--hosts|--clear) ;;
    *) _aisbx_err "usage : aisbx-denied [--hosts|--clear]"; return 1 ;;
  esac
  local dir
  dir="$(_aisbx_filter_dir)" || return 1
  _aisbx_denied_sync "aisbx-$(_aisbx_project_id)" "$dir"   # si une session est ouverte
  if [ "${1:-}" = --clear ]; then
    ( flock -w 10 9 && : > "$dir/denied.log" ) 9> "$dir/.lock" || { _aisbx_err "proxy-filter verrouillé."; return 1; }
  fi
  _aisbx_denied_refresh "$dir"
  case "${1:-}" in
    --clear) echo "Historique des refus vidé : $dir" ;;
    --hosts) cat "$dir/hosts.txt" ;;
    *)
      if [ -s "$dir/denied.txt" ]; then cat "$dir/denied.txt"; else echo "(aucun refus enregistré)"; fi
      echo "Détail : $dir/denied.log" >&2 ;;
  esac
}

# Modules actifs pour le projet courant, ou choix du projet (README, « Modules ») :
#   aisbx-modules                  modules existants, actifs, et source du choix
#   aisbx-modules claude vscode    choix du projet (all : tous ; none : aucun)
#   aisbx-modules --reset          retour au défaut (AISBX_MODULES_DEFAULT)
aisbx-modules() {
  _aisbx_check_env || return 1
  local conf modules=() modules_src
  conf="$(_aisbx_project_conf_dir)"
  case "${1:-}" in
    "")
      _aisbx_modules || return 1
      echo "Modules existants : ${_AISBX_ALL_MODULES[*]:-aucun}"
      echo "Modules actifs    : ${modules[*]:-aucun}"
      echo "Source            : $modules_src"
      _aisbx_modules_requires | sed 's/^/Dépendance        : /'
      [ -n "${AISBX_MODULES:-}" ] && [ -f "$conf/modules" ] && echo "  (AISBX_MODULES prime sur le choix du projet : $conf/modules)"
      return 0 ;;
    --reset)
      [ $# -eq 1 ] || { _aisbx_err "usage : aisbx-modules --reset"; return 1; }
      command rm -f -- "$conf/modules" || return 1
      echo "Choix du projet supprimé : retour au défaut (AISBX_MODULES_DEFAULT=${AISBX_MODULES_DEFAULT:-non définie})."
      [ -n "${AISBX_MODULES_DEFAULT:-}" ] || _aisbx_modules_default_alert
      return 0 ;;
    -*) _aisbx_err "usage : aisbx-modules [--reset | <module>… | all | none]"; return 1 ;;
  esac
  _aisbx_modules_parse "arguments" "$@" || return 1
  mkdir -p "$conf" && _aisbx_write_project_modules "$conf/modules" || return 1
  echo "Modules du projet : ${modules[*]:-aucun} ($conf/modules)"
  _aisbx_modules_requires | sed 's/^/  (/; s/$/ : activé avec lui)/'
  echo "Pris en compte au prochain lancement (proxy redémarré quand aucune session n'est ouverte)."
}

# Diagnostic de l'installation ; --smoke lance aussi tests/smoke.sh et les tests
# des modules actifs dans la sandbox
aisbx-doctor() {
  _aisbx_check_env || return 1
  local ok=1 engine uid img legacy m modules=() modules_src smoke_args=()

  engine="$(_aisbx_engine)"
  _aisbx_ctr info >/dev/null 2>&1 && echo "✓ $engine répond" || { echo "✗ $engine ne répond pas"; ok=0; }
  if [ "$engine" = podman ]; then
    _aisbx_check_engine && echo "✓ Podman : docker-compose, socket et limites de ressources disponibles" || ok=0
  fi
  command -v jq >/dev/null 2>&1 && echo "✓ jq présent (contrôle de configuration)" || { echo "✗ jq absent : sudo apt install jq"; ok=0; }

  # Modules : défaut global, choix pour ce projet, puis diagnostic de chacun
  if [ -n "${AISBX_MODULES_DEFAULT:-}" ]; then
    echo "✓ AISBX_MODULES_DEFAULT=$AISBX_MODULES_DEFAULT"
  else
    echo "✗ AISBX_MODULES_DEFAULT non définie (tous les modules sont actifs) : ajoutez à ~/.bashrc"
    echo "    export AISBX_MODULES_DEFAULT=all   # ou une liste : ${_AISBX_ALL_MODULES[*]}"
    ok=0
  fi
  if _aisbx_modules --quiet; then
    echo "✓ Modules actifs pour ce projet : ${modules[*]:-aucun} (source : $modules_src)"
    _aisbx_modules_requires | sed 's/^/    /'
    _aisbx_mod_call doctor || ok=0
  else
    ok=0
  fi

  _aisbx_check_image 2>/dev/null; img=$?
  if [ "$img" = 1 ]; then
    echo "✗ Image absente : lancez aisbx-build"; ok=0
  else
    echo "✓ Image ai-sandbox:latest présente"
    uid="$(_aisbx_ctr run --rm --entrypoint id ai-sandbox:latest -u 2>/dev/null)"
    [ "$uid" = "$(id -u)" ] && echo "✓ UID de l'image = $uid" \
      || { echo "✗ UID de l'image ($uid) ≠ $(id -u) : lancez aisbx-build"; ok=0; }
    [ "$img" = 0 ] && echo "✓ Image à jour" || { echo "✗ Image obsolète : lancez aisbx-build"; ok=0; }
  fi
  _aisbx_prepare_host && echo "✓ Fichiers et dossiers montés présents sur l'hôte" || ok=0
  # Zones illisibles sans root : simple signalement, --smoke tranche (« proxy joignable »)
  if [ "$engine" = docker ] && systemctl is-active --quiet firewalld 2>/dev/null; then
    echo "- firewalld actif : les bridges Docker (docker0, br-*) doivent être dans la zone docker, sinon l'agent ne joint pas le proxy (« no route to host »). Voir README, Dépannage."
  fi
  # Volumes de l'ancien nommage (sbx-*) : plus utilisés, jamais supprimés automatiquement
  [ "$engine" = docker ] && legacy="$(docker system df -v --format '{{json .Volumes}}' 2>/dev/null \
    | jq -r '.[]? | select(.Name | test("_sbx-")) | "\(.Name)\t\(.Size)"' 2>/dev/null)"
  if [ -n "$legacy" ]; then
    echo "- Volumes de l'ancien nommage (sbx), inutilisés :"
    printf '%s\n' "$legacy" | while IFS=$'\t' read -r m uid; do printf '    %-45s %s\n' "$m" "$uid"; done
    echo "  Pour les supprimer : docker volume rm $(printf '%s\n' "$legacy" | cut -f1 | paste -sd' ')"
  fi
  [ -f ./.sandbox.yml ] && echo "- ./.sandbox.yml ignoré : importez-le avec aisbx-init puis supprimez-le"
  echo "  Config du projet : $(_aisbx_project_conf_dir)"

  if [ "$1" = --smoke ] && [ $ok = 1 ]; then
    # Les tests tournent dans la sandbox : cœur, puis chaque module actif, puis le bilan.
    mapfile -t smoke_args < <(_aisbx_mod_call smoke_args)
    AISBX_RUN_ARGS="-T ${smoke_args[*]}" _aisbx_run bash -s < <(
      cat "$AISBX_HOME/tests/smoke.sh"
      for m in "${modules[@]}"; do
        [ -f "$AISBX_HOME/modules/$m/smoke.sh" ] && cat "$AISBX_HOME/modules/$m/smoke.sh"
      done
      echo smoke_summary
    )
    return $?
  fi
  [ $ok = 1 ]
}


# === 13. Chargement des modules ===============================================

# Source modules/*/module.sh (ordre alphabétique) et remplit _AISBX_ALL_MODULES.
# Un nom de dossier invalide est ignoré : il sert de préfixe de fonctions.
_aisbx_load_modules() {
  local dir name
  _AISBX_ALL_MODULES=()
  [ -d "${AISBX_HOME:-}/modules" ] || return 0
  for dir in "$AISBX_HOME"/modules/*/; do
    [ -f "$dir/module.sh" ] || continue
    name="$(basename "$dir")"
    if [[ ! "$name" =~ ^[a-z][a-z0-9_]*$ ]]; then
      _aisbx_warn "module ignoré (nom attendu : [a-z][a-z0-9_]*) : $dir"
      continue
    fi
    # shellcheck source=/dev/null
    source "$dir/module.sh" && _AISBX_ALL_MODULES+=("$name") \
      || _aisbx_warn "module $name : échec du chargement de $dir/module.sh"
  done
}
_aisbx_load_modules
