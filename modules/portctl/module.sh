# shellcheck shell=bash
# Module portctl : Portctl (binaire natif de l'hôte, état en rw, outils et config en ro).
# Montages statiques : compose.yml. Contrat des hooks : README, « Écrire un module ».

_AISBX_PORTCTL_RO=(local-tools config.json)   # recouverts en ro s'ils existent
_AISBX_MODULE_REQUIRES[portctl]="opencode"     # portctl s'appuie sur opencode : activé avec lui

aisbx-portctl() { _aisbx_mod_run portctl portctl run terminal "$@"; }

_aisbx_mod_portctl_prepare() { mkdir -p "$HOME/.config/portctl"; }

_aisbx_mod_portctl_args() {
  _aisbx_bin_arg portctl "$1" || return 1
  # Binaire opencode monté par son module (actif, cf. dépendance) ; requis pour lancer portctl
  if [ "$1" = portctl ] && ! _aisbx_tool_bin opencode >/dev/null; then
    _aisbx_err "portctl requiert opencode : binaire natif 'opencode' introuvable dans le PATH WSL2."
    return 1
  fi
  local f
  for f in "${_AISBX_PORTCTL_RO[@]}"; do
    [ -e "$HOME/.config/portctl/$f" ] && extra_args+=(-v "$HOME/.config/portctl/$f:/home/dev/.config/portctl/$f:ro")
  done
  return 0
}

_aisbx_mod_portctl_doctor() { _aisbx_doctor_bin portctl; }
