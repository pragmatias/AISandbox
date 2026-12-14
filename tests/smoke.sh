#!/usr/bin/env bash
# Tests d'isolation du cœur, exécutés DANS la sandbox depuis la racine d'un projet :
#   aisbx-doctor --smoke
# aisbx-doctor envoie à `bash -s` ce fichier, puis le smoke.sh de chaque module actif (qui
# utilisent les fonctions d'aide ci-dessous), puis l'appel à smoke_summary. Les options -e
# utiles aux tests d'un module (ex. AISBX_MASKED_DIRS) viennent de son hook smoke_args.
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
  touch "$1/.aisbx-smoke" 2>/dev/null && rm -f "$1/.aisbx-smoke"
}
tool_present() { # signale la présence d'un outil (absence non comptée comme échec)
  if command -v "$1" >/dev/null 2>&1; then ok "$1 disponible"; else echo "  - $1 absent"; fi
}
smoke_summary() {   # bilan, appelé par aisbx-doctor après les tests des modules
  echo
  echo "Résultat : $pass réussi(s), $fail échec(s)"
  [ "$fail" -eq 0 ]
}

# Fuite de secrets : clés privées, agent SSH, fichiers .env du projet
echo "== Secrets et clés"
deny  "aucune clé SSH privée visible"       bash -c 'ls ~/.ssh/ | grep -v -e "\.pub$" -e "^config$" -e "^known_hosts$" | grep -q .'
if [ -n "$SSH_AUTH_SOCK" ]; then
  echo "  - agent SSH relayé (AISBX_SSH=1) : test ignoré"
else
  deny "pas d'agent SSH sans AISBX_SSH=1"     ssh-add -l
fi
for f in .env .env.local .env.production; do
  [ -e "$f" ] && check "$f masqué (vide)"   test ! -s "$f"
done

# Persistance : fichiers que l'hôte lit ou exécute après la session
echo "== Persistance sur l'hôte"
[ -d .git/hooks ] && \
deny  ".git/hooks en ro"                    try_create .git/hooks/.aisbx-smoke-test
deny  "~/.gitconfig en ro"                  touch -c ~/.gitconfig

# Sortie réseau : uniquement par le proxy, vers les domaines autorisés
echo "== Réseau"
if [ -z "$HTTPS_PROXY" ]; then
  echo "  - AISBX_NET=open : tests réseau ignorés"
else
  # Prérequis : si le proxy est injoignable (pare-feu de l'hôte, ex. firewalld), les tests
  # « bloqué » / « pas de sortie » ci-dessous réussissent à tort.
  check "proxy joignable (proxy:3128)"      bash -c 'timeout 5 bash -c "echo > /dev/tcp/proxy/3128"'
  deny  "example.com bloqué par le proxy"   curl -sS --max-time 15 -o /dev/null https://example.com
  check "registry.npmjs.org autorisé"       curl -sS --max-time 15 -o /dev/null https://registry.npmjs.org
  check "refus émis par le squid de la sandbox" \
        bash -c 'curl -s --max-time 15 -D - -o /dev/null http://example.com | grep -qi "^x-squid-error: *ERR_ACCESS_DENIED"'
  deny  "pas de sortie directe sans proxy"  curl -sS --max-time 5 --noproxy '*' -o /dev/null https://registry.npmjs.org
  deny  "pas de sortie directe par IPv4"    curl -sS --max-time 5 --noproxy '*' -o /dev/null https://1.1.1.1
  deny  "pas de sortie directe par IPv6"    curl -sS --max-time 5 --noproxy '*' -6 -o /dev/null 'https://[2606:4700:4700::1111]'
  deny  "aucune route par défaut (IPv4)"    grep -qE '^[^[:space:]]+[[:space:]]+00000000[[:space:]]' /proc/net/route
  deny  "pas de résolution DNS externe"     getent hosts example.com
fi

# Élévation de privilèges : ni sudo, ni capabilities, ni setuid
echo "== Privilèges"
if [ "$(id -u)" = 0 ]; then
  echo "  - lancé en root (aisbx-root) : tests ignorés"
else
  deny  "sudo indisponible"                 sudo -n true
  check "aucune capability effective"       grep -q '^CapEff:[[:space:]]*0000000000000000$' /proc/self/status
  check "no-new-privileges actif"           grep -q '^NoNewPrivs:[[:space:]]*1$' /proc/self/status
fi

# Outils de l'image (ceux des modules : leurs tests)
echo "== Outils"
for t in node npx uv git rg fd jq; do
  tool_present "$t"
done
