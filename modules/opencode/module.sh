# shellcheck shell=bash
# Module opencode : OpenCode (binaire natif de l'hôte, config en ro, données et état en rw).
# Montages statiques : compose.yml. Contrat des hooks : README, « Écrire un module ».

aisbx-opencode()     { _aisbx_mod_run opencode opencode "$@"; }
aisbx-opencode-all() { _aisbx_mod_run opencode opencode --auto "$@"; }

_aisbx_mod_opencode_prepare() {
  mkdir -p "$HOME/.config/opencode" "$HOME/.local/share/opencode" "$HOME/.local/state/opencode"
}

_aisbx_mod_opencode_args() { _aisbx_bin_arg opencode "$1"; }

_aisbx_mod_opencode_doctor() { _aisbx_doctor_bin opencode; }
