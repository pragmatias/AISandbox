# shellcheck shell=bash
# Module vscode : fenêtre VS Code attachée à la sandbox (aisbx-code), avec le serveur, les
# extensions et les listes d'extensions des profils de WSL.
# Montages statiques : compose.yml. Contrat des hooks : README, « Écrire un module ».

# Fichiers du projet exécutés ou lus par VS Code sur l'hôte (audit) : tâches, débogueur,
# réglages, et Dev Containers (un « Reopen in Container » sur l'hôte peut monter le socket
# Docker ou passer en privileged). Le dossier .devcontainer/ entier : _aisbx_mod_vscode_fingerprint.
_AISBX_WATCHED+=(.vscode/tasks.json .vscode/settings.json .vscode/launch.json .devcontainer.json)

# _aisbx_mod_vscode_args
#   Avec AISBX_VSCODE=1 (aisbx-code) : serveur VS Code de WSL en ro, à son emplacement attendu ;
#   extensions et réglages Remote de WSL en ro dans /opt/aisbx-vscode, recopiés dans le
#   volume aisbx-vscode par _aisbx_code_attach (le serveur doit pouvoir y écrire).
#   Des profils VS Code, seule la liste des extensions (extensions.json) est montée.
#   Le reste de ~/.vscode-server/data (globalStorage, jetons, journaux) n'est jamais monté.
_aisbx_mod_vscode_args() {
  [ "${AISBX_VSCODE:-0}" = 1 ] || return 0
  local v="$HOME/.vscode-server"
  if [ ! -d "$v/bin" ]; then
    _aisbx_err "~/.vscode-server/bin introuvable : ouvrez d'abord un dossier WSL dans VS Code (Remote-WSL)."
    return 1
  fi
  extra_args+=(-v "$v/bin:/home/dev/.vscode-server/bin:ro")
  [ -d "$v/extensions" ]   && extra_args+=(-v "$v/extensions:/opt/aisbx-vscode/extensions:ro")
  [ -d "$v/data/Machine" ] && extra_args+=(-v "$v/data/Machine:/opt/aisbx-vscode/machine:ro")
  local f id
  for f in "$v"/data/User/profiles/*/extensions.json; do
    [ -f "$f" ] || continue
    id="${f%/*}"; id="${id##*/}"
    extra_args+=(-v "$f:/opt/aisbx-vscode/profiles/$id/extensions.json:ro")
  done
  return 0
}

_aisbx_mod_vscode_fingerprint() {
  find .devcontainer -type f -exec sha256sum {} + 2>/dev/null
}

_aisbx_mod_vscode_doctor() {
  local commit rc=0
  if [ ! -d "$HOME/.vscode-server/bin" ]; then
    echo "- ~/.vscode-server/bin absent : ouvrez un dossier WSL dans VS Code pour utiliser aisbx-code"
    return 0
  fi
  if command -v code >/dev/null 2>&1; then
    echo "✓ code (VS Code) dans le PATH"
    commit="$(code --version 2>/dev/null | sed -n 2p)"
    if [ -z "$commit" ]; then
      echo "- version de VS Code illisible (code --version)"
    elif [ -d "$HOME/.vscode-server/bin/$commit" ]; then
      echo "✓ Serveur VS Code de la version courante présent sur WSL ($commit)"
    else
      echo "✗ Serveur VS Code $commit absent de ~/.vscode-server/bin : ouvrez une fenêtre WSL dans VS Code"; rc=1
    fi
  else
    echo "- code absent du PATH : aisbx-code n'ouvrira pas la fenêtre (attache manuelle)"
  fi
  if compgen -G '/mnt/*/Users/*/.vscode/extensions/ms-vscode-remote.remote-containers-*' >/dev/null; then
    echo "✓ Extension Dev Containers installée dans VS Code (Windows)"
  else
    echo "✗ Extension Dev Containers (ms-vscode-remote.remote-containers) introuvable : installez-la dans VS Code"; rc=1
  fi
  if [ -n "${AISBX_VSCODE_PROFILE:-}" ]; then
    echo "✓ Profil VS Code d'aisbx-code : $AISBX_VSCODE_PROFILE"
  else
    echo "- AISBX_VSCODE_PROFILE non défini : aisbx-code ouvre le profil par défaut"
  fi
  return $rc
}

# _aisbx_code_attach <nom du conteneur> <dossier du projet> <volume aisbx-vscode>
#   Lancée en arrière-plan par aisbx-code : attend le conteneur, y recopie les extensions et
#   réglages Remote de WSL (copie exacte, réalignée à chaque session), puis ouvre VS Code.
_aisbx_code_attach() {
  local name="$1" dir="$2" vol="$3" i commit hex err
  for i in $(seq 240); do   # 2 min : démarrage du proxy, voire construction de l'image du projet
    [ "$(_aisbx_ctr inspect -f '{{.State.Running}}' "$name" 2>/dev/null)" = true ] && break
    sleep 0.5
  done
  [ "$(_aisbx_ctr inspect -f '{{.State.Running}}' "$name" 2>/dev/null)" = true ] || return 0   # session avortée

  # Volume créé par une image sans ~/.vscode-server : Docker l'a laissé à root
  if ! _aisbx_ctr exec "$name" test -w /home/dev/.vscode-server 2>/dev/null; then
    _aisbx_err "VS Code : ~/.vscode-server n'est pas inscriptible dans la sandbox (volume $vol appartenant à root)."
    echo "   Réparez-le (session ouverte ou non), puis relancez aisbx-code :" >&2
    echo "   $(_aisbx_engine) run --rm --network none -u root -v $vol:/v --entrypoint chown ai-sandbox:latest $(id -u):$(id -g) /v" >&2
    return 0
  fi

  _aisbx_warn "VS Code : copie des extensions de WSL dans la sandbox (jusqu'à ~1 min à la première session du projet)…"
  if ! err="$(_aisbx_ctr exec "$name" bash -c '
    set -e
    if [ -d /opt/aisbx-vscode/extensions ]; then
      mkdir -p ~/.vscode-server/extensions
      # Sans la liste par défaut de WSL : si elle n’y figure aucune extension (profil nommé),
      # le serveur les supprime toutes au démarrage. Absente, il la reconstruit des dossiers.
      rsync -a --delete --exclude=/extensions.json --exclude=/.obsolete \
        /opt/aisbx-vscode/extensions/ ~/.vscode-server/extensions/
      rm -f ~/.vscode-server/extensions/extensions.json ~/.vscode-server/extensions/.obsolete
    fi
    if [ -d /opt/aisbx-vscode/machine ]; then
      mkdir -p ~/.vscode-server/data/Machine
      rsync -a --delete /opt/aisbx-vscode/machine/ ~/.vscode-server/data/Machine/
    fi
    for f in /opt/aisbx-vscode/profiles/*/extensions.json; do
      [ -f "$f" ] || continue
      d="${f%/*}"; d="$HOME/.vscode-server/data/User/profiles/${d##*/}"
      mkdir -p "$d"
      cp "$f" "$d/extensions.json"
    done
    # Les listes désignent les extensions par leur chemin sur WSL
    for f in ~/.vscode-server/data/User/profiles/*/extensions.json; do
      [ -f "$f" ] && sed -i "s|$1/|$HOME/.vscode-server/|g" "$f"
    done
    true' _ "$HOME/.vscode-server" 2>&1 >/dev/null)"; then
    _aisbx_warn "VS Code : copie des extensions de WSL incomplète (image à jour ? aisbx-build) :"
    tail -n 3 <<< "$err" | sed 's/^/   /' >&2
  fi

  local profile=() hint=""
  if [ -n "${AISBX_VSCODE_PROFILE:-}" ]; then
    profile=(--profile "$AISBX_VSCODE_PROFILE")
    hint=" (profil « $AISBX_VSCODE_PROFILE »)"
  fi

  if command -v code >/dev/null 2>&1; then
    commit="$(code --version 2>/dev/null | sed -n 2p)"
    if [ -n "$commit" ] && [ ! -d "$HOME/.vscode-server/bin/$commit" ]; then
      _aisbx_warn "VS Code $commit absent de ~/.vscode-server/bin : ouvrez une fenêtre WSL pour l'installer, puis relancez aisbx-code."
    fi
    hex="$(printf '{"containerName":"/%s"}' "$name" | od -An -tx1 | tr -d ' \n')"
    code "${profile[@]}" --folder-uri "vscode-remote://attached-container+$hex$dir" >/dev/null 2>&1 && return 0
  fi
  _aisbx_warn "VS Code : Ctrl+Shift+P > « Dev Containers: Attach to Running Container » > $name, puis ouvrez $dir$hint."
}

# VS Code attaché à la sandbox : shell de la sandbox au premier plan, fenêtre VS Code sur le conteneur.
# Quitter le shell ferme la session (VS Code est déconnecté ; audit et rapport habituels).
aisbx-code() {
  _aisbx_check_env || return 1
  _aisbx_need_module vscode || return 1
  local id name
  id="$(_aisbx_project_id)"
  name="aisbx-$id-code"
  if _aisbx_ctr ps -aq --filter "name=^${name}\$" | grep -q .; then
    _aisbx_err "session VS Code déjà ouverte pour ce projet ($name). Conteneur orphelin : $(_aisbx_engine) rm -f $name"
    return 1
  fi
  ( _aisbx_code_attach "$name" "$PWD" "aisbx-${id}_aisbx-vscode" & )
  AISBX_SESSION=code AISBX_VSCODE=1 AISBX_RUN_ARGS="${AISBX_RUN_ARGS:+$AISBX_RUN_ARGS }--name $name" \
    _aisbx_mod_run vscode bash "$@"
}
