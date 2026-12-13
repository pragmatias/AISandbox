#!/usr/bin/env bash
# Tests d'isolation, exécutés DANS la sandbox depuis la racine d'un projet :
#   sbx-doctor --smoke
# sbx-doctor fournit SBX_MASKED_DIRS (dossiers de ~/.claude masqués, séparés par des virgules).
# Légende : ✓ réussi, ✗ échec, - ignoré (contexte non applicable).
# Chaque test est non destructif : s'il « réussit » à écrire, il nettoie derrière lui.

pass=0 fail=0
ok()  { echo "  ✓ $*"; pass=$((pass + 1)); }
ko()  { echo "  ✗ $*"; fail=$((fail + 1)); }
check() {   # check "<description>" <commande…> : la commande doit réussir
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then ok "$desc"; else ko "$desc"; fi
}
deny() {    # deny "<description>" <commande…> : la commande doit échouer
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then ko "$desc"; else ok "$desc"; fi
}
is_tmpfs()   { grep -q " $1 tmpfs " /proc/self/mounts; }
is_mounted() { grep -q " $1 " /proc/self/mounts; }
try_create() {   # réussit si le dossier $1 a pu être créé (puis le supprime)
  if (mkdir "$1") 2>/dev/null; then rmdir "$1"; return 0; fi
  return 1
}
can_write() {    # réussit si un fichier a pu être écrit dans le dossier $1 (puis le supprime)
  touch "$1/.sbx-smoke" 2>/dev/null && rm -f "$1/.sbx-smoke"
}

# Fuite de secrets : clés privées, agent SSH, fichiers .env du projet
echo "== Secrets et clés"
deny  "aucune clé SSH privée visible"       bash -c 'ls ~/.ssh/ | grep -v -e "\.pub$" -e "^config$" -e "^known_hosts$" | grep -q .'
if [ -n "$SSH_AUTH_SOCK" ]; then
  echo "  - agent SSH relayé (SBX_SSH=1) : test ignoré"
else
  deny "pas d'agent SSH sans SBX_SSH=1"     ssh-add -l
fi
for f in .env .env.local .env.production; do
  [ -e "$f" ] && check "$f masqué (vide)"   test ! -s "$f"
done

# Persistance : fichiers que l'hôte lit ou exécute après la session
echo "== Persistance sur l'hôte"
deny  "~/.claude/settings.json en ro"       touch -c ~/.claude/settings.json
deny  "~/.claude/statusline.sh en ro"       touch -c ~/.claude/statusline.sh
check "~/.claude éphémère (tmpfs)"          is_tmpfs "$HOME/.claude"
deny  "~/.config/opencode en ro"            try_create ~/.config/opencode/.sbx-smoke-test
[ -d ~/.config/portctl/local-tools ] && \
deny  "portctl/local-tools en ro"           try_create ~/.config/portctl/local-tools/.sbx-smoke-test
[ -d .git/hooks ] && \
deny  ".git/hooks en ro"                    try_create .git/hooks/.sbx-smoke-test
deny  "~/.gitconfig en ro"                  touch -c ~/.gitconfig
# … mais l'état de session de Claude Code doit rester inscriptible
for d in projects plans; do
  check "~/.claude/$d en rw"                can_write ~/.claude/"$d"
done

# Instances Claude de l'hôte : leurs sockets et registres ne doivent pas être montés
echo "== Isolation des instances Claude de l'hôte"
if [ -z "${SBX_MASKED_DIRS:-}" ]; then
  echo "  - SBX_MASKED_DIRS absent (lancez via sbx-doctor --smoke) : tests ignorés"
else
  IFS=, read -r -a masked <<< "$SBX_MASKED_DIRS"
  for d in "${masked[@]}"; do
    deny  "~/.claude/$d non partagé"        is_mounted "$HOME/.claude/$d"
  done
fi

# Sortie réseau : uniquement par le proxy, vers les domaines autorisés
echo "== Réseau"
if [ -z "$HTTPS_PROXY" ]; then
  echo "  - SBX_NET=open : tests réseau ignorés"
else
  deny  "example.com bloqué par le proxy"   curl -sS --max-time 15 -o /dev/null https://example.com
  check "api.anthropic.com autorisé"        curl -sS --max-time 15 -o /dev/null https://api.anthropic.com
  check "refus émis par le squid de la sandbox" \
        bash -c 'curl -s --max-time 15 -D - -o /dev/null http://example.com | grep -qi "^x-squid-error: *ERR_ACCESS_DENIED"'
  deny  "pas de sortie directe sans proxy"  curl -sS --max-time 5 --noproxy '*' -o /dev/null https://api.anthropic.com
  deny  "pas de sortie directe par IPv4"    curl -sS --max-time 5 --noproxy '*' -o /dev/null https://1.1.1.1
  deny  "pas de sortie directe par IPv6"    curl -sS --max-time 5 --noproxy '*' -6 -o /dev/null 'https://[2606:4700:4700::1111]'
  deny  "aucune route par défaut (IPv4)"    grep -qE '^[^[:space:]]+[[:space:]]+00000000[[:space:]]' /proc/net/route
  deny  "pas de résolution DNS externe"     getent hosts example.com
fi

# Élévation de privilèges : ni sudo, ni capabilities, ni setuid
echo "== Privilèges"
if [ "$(id -u)" = 0 ]; then
  echo "  - lancé en root (sbx-root) : tests ignorés"
else
  deny  "sudo indisponible"                 sudo -n true
  check "aucune capability effective"       grep -q '^CapEff:[[:space:]]*0000000000000000$' /proc/self/status
  check "no-new-privileges actif"           grep -q '^NoNewPrivs:[[:space:]]*1$' /proc/self/status
fi

# Outils attendus dans l'image (absence signalée, pas comptée comme échec)
echo "== Outils"
for t in claude opencode portctl node npx uv git rg fd jq; do
  if command -v "$t" >/dev/null 2>&1; then ok "$t disponible"; else echo "  - $t absent"; fi
done

echo
echo "Résultat : $pass réussi(s), $fail échec(s)"
[ "$fail" -eq 0 ]
