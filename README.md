# AI Sandbox (WSL2 + Docker)

Environnement Docker isolé sur **Ubuntu 24.04** pour exécuter **Claude Code**, **OpenCode V2** et **Portctl** en réutilisant les binaires natifs, les sessions et la configuration de l'hôte **WSL2**, sans permettre à l'agent d'agir hors de la sandbox.

L'objectif : pouvoir lancer `--dangerously-skip-permissions` / `--auto` sereinement.

---

## Contenu du dépôt

```text
~/Work/Sandbox/
├── Dockerfile                # Image Ubuntu 24.04 (outils, Node LTS, uv, utilisateur dev aligné sur l'UID/GID WSL2, sans sudo)
├── docker-compose.base.yml   # Services "agent" (outil lancé) et "proxy" (seule sortie réseau)
├── docker-compose.open.yml   # Override SBX_NET=open : Internet sans filtrage
├── bash_fun.sh               # Commandes sbx-* à sourcer dans ~/.bashrc
├── proxy/
│   ├── squid.conf            # Configuration du proxy allowlist
│   ├── allowlist.txt         # Domaines autorisés pour toutes les sandboxes
│   └── empty.txt             # Allowlist vide (projet sans domaine propre)
├── tests/smoke.sh            # Tests d'isolation (sbx-doctor --smoke)
├── projects/<projet>-<hash>/ # Config par projet : sandbox.yml, allow, packages, Dockerfile, proxy-filter/ (créé à l'usage, ignoré par Git)
└── state/known_hosts         # known_hosts propre à la sandbox (créé au premier lancement)
```

### Modèle de sécurité

| Menace | Protection |
| :--- | :--- |
| L'agent installe du code exécuté plus tard **sur l'hôte** (hooks, skills, plugins, statusline, MCP) | `~/.config/opencode` en **lecture seule**. Dans le conteneur, `~/.claude` est un `tmpfs` (créations éphémères) où chaque entrée de l'hôte est montée en **lecture seule**, sauf l'état des sessions (écriture). `local-tools/` et `config.json` de Portctl sont en lecture seule. |
| L'agent pilote les **sessions Claude de l'hôte** (sockets, registre de sessions, jetons IDE) | `daemon/`, `sessions/`, `ide/`, `bridge-spawn/`, `ssh/`, `seed-admin/`, `.cc-writes/` et `shell-snapshots/` ne sont jamais montés : la sandbox n'en voit que ses propres versions, vides et éphémères. |
| L'agent élargit sa propre sandbox | La config par projet est stockée dans `$SANDBOX_HOME/projects/`, **hors du projet**. Le lancement est refusé si le projet contient `$HOME` ou le dépôt de la sandbox. |
| Pièges dans le projet (`.git/hooks`, `core.fsmonitor`, `.mcp.json`, `.claude/settings.json`, `.vscode/tasks.json`, `.envrc`, `mcpServers` / `allowedTools` / `hasTrustDialogAccepted` de `~/.claude.json`, mémoire Claude du projet) | `.git/hooks` est en lecture seule, et un **audit de fin de session** signale toute modification de ces fichiers. |
| Vol des **clés SSH** | Les clés privées ne sont jamais montées (seulement `~/.ssh/config` et les `*.pub`). L'agent SSH n'est relayé qu'avec `SBX_SSH=1`. |
| **Exfiltration** réseau | Réseau Docker interne sans route vers l'extérieur ; seule sortie : un proxy squid qui n'autorise que les domaines listés (impossible à contourner, même en root). Avant chaque lancement, la configuration Compose résolue est vérifiée : un `sandbox.yml` qui donnerait une autre sortie à l'agent bloque le lancement. |
| Lecture des **secrets** du projet | `.env`, `.env.*`, `*.pem`, `*.key`, `*.p12` et `*.pfx` sont masqués par `/dev/null` au lancement. |
| Élévation de privilèges, emballement | Pas de sudo, `cap_drop: ALL`, `no-new-privileges`, limites mémoire/CPU/processus, `init`. Un `sandbox.yml` qui lève ces protections (`privileged`, `cap_add`, `pid: host`, socket Docker, montage de `$HOME` ou du dépôt de la sandbox…) bloque le lancement, même avec `SBX_NET=open`. |

**Limites** :

- Un domaine autorisé qui accepte des écritures avec n'importe quel compte (GitHub, API LLM) reste un canal d'exfiltration pour un attaquant déterminé.
- Un fichier secret créé après le lancement n'est pas masqué.
- L'agent peut modifier les scripts du projet (`package.json`, `Makefile`…) : relisez le diff avant de les exécuter sur l'hôte.

---

## Installation

### 1. Préparer l'hôte WSL2

Placez vos projets et `~/Work/Sandbox` dans le système de fichiers Linux de WSL2 (pas dans `/mnt/c`, qui dégrade fortement les performances de Docker). Le dépôt de la sandbox ne doit pas se trouver dans un projet que vous ouvrez avec elle.

Installez `claude`, `opencode` et/ou `portctl` sur WSL2 et connectez-vous-y une fois sur l'hôte. Seul le binaire de la commande lancée est exigé.

### 2. Charger les commandes dans `~/.bashrc`

```bash
export SANDBOX_HOME="$HOME/Work/Sandbox"
source "$SANDBOX_HOME/bash_fun.sh"
```

### 3. Construire l'image et vérifier

```bash
sbx-build             # construit ai-sandbox:latest avec votre UID/GID (options transmises à docker build, ex. --no-cache)
cd ~/projets/mon-app
sbx-doctor --smoke    # vérifie l'installation, crée les fichiers montés manquants, puis lance tests/smoke.sh dans la sandbox
```

Pour une image reproductible, épinglez la base : `sbx-build --build-arg BASE_IMAGE=ubuntu:24.04@sha256:<digest>` (de même `NODE_IMAGE` et `UV_IMAGE`, ex. `--build-arg UV_IMAGE=ghcr.io/astral-sh/uv:<version>`). Le proxy peut aussi être épinglé : `export SBX_PROXY_IMAGE=ubuntu/squid@sha256:<digest>`.

Docker Engine ≥ 25 est requis (`start_interval` du healthcheck du proxy, qui évite d'attendre 2 s au lancement).

---

## Utilisation au quotidien

Placez-vous à la racine d'un projet (`cd ~/projets/mon-app`) :

| Commande | Action |
| :--- | :--- |
| `sbx-claude` | Lance **Claude Code**. |
| `sbx-claude-all` | Lance **Claude Code** avec `--dangerously-skip-permissions` (les arguments s'ajoutent : `sbx-claude-all --continue`). |
| `sbx-opencode` | Lance **OpenCode V2**. |
| `sbx-opencode-all` | Lance **OpenCode V2** avec `--auto`. |
| `sbx-portctl` | Lance **Portctl** (`portctl run terminal`). |
| `sbx-shell` | Ouvre un terminal `bash` dans la sandbox (`sbx-shell -c "git status"` pour une commande ponctuelle). |
| `sbx-root` | Ouvre un shell **root éphémère** (ex. `apt-get install`), dont les installations sont perdues à la sortie. |
| `sbx-init` | Ajoute des répertoires supplémentaires à monter (`ro`/`rw`) et importe un ancien `./.sandbox.yml`. |
| `sbx-allow [domaine…]` | Autorise des domaines pour ce projet. Sans argument, affiche la liste. |
| `sbx-edit [sandbox.yml\|allow\|packages\|Dockerfile]` | Ouvre un fichier de configuration du projet dans `$EDITOR`. |
| `sbx-netlog` | Affiche en direct les requêtes vues par le proxy du projet. |
| `sbx-denied [--hosts\|--clear]` | Affiche toutes les connexions refusées par le proxy pour ce projet (cumulées sur toutes les sessions) ; `--hosts` : hôtes à autoriser, un par ligne ; `--clear` : vide l'historique. |
| `sbx-build` / `sbx-doctor [--smoke]` | Construction de l'image / diagnostic. |

### Options par commande (variables d'environnement)

```bash
SBX_SSH=1 sbx-claude          # relaie l'agent SSH (git push en SSH) ; chargez vos clés avant : ssh-add -t 3600 ~/.ssh/id_ed25519
SBX_NET=open sbx-shell        # Internet direct, sans filtrage (annoncé au lancement)
SBX_MASK=none sbx-claude      # désactive le masquage des secrets ; ou SBX_MASK=".env *.key secrets.json"
SBX_MEM=16g SBX_CPUS=8 sbx-claude
```

### En fin de session

Le wrapper affiche automatiquement :

- **l'audit**, si un fichier exécuté ou lu par l'hôte a changé (hooks git, `.git/config`, `.mcp.json`, `.claude/settings*.json`, `.vscode/`, `.envrc`, `mcpServers` / `allowedTools` / `hasTrustDialogAccepted` de `~/.claude.json`, mémoire Claude du projet) ;
- **les connexions refusées** par le proxy pendant la session (hôte, port, nombre, dernier refus, motif), à autoriser au besoin avec `sbx-allow`. Elles sont aussi cumulées dans `proxy-filter/` (voir ci-dessous).

Le proxy s'arrête quand plus aucune session n'est ouverte sur le projet.

---

## Configuration par projet

Elle est stockée dans `$SANDBOX_HOME/projects/<dossier>-<hash>/`, hors du projet, pour que l'agent ne puisse pas la modifier. `sbx-doctor` affiche le chemin.

| Fichier | Rôle |
| :--- | :--- |
| `sandbox.yml` | Montages supplémentaires (fusionnés avec `docker-compose.base.yml`). Créé par `sbx-init` ou `sbx-edit`. |
| `allow` | Domaines autorisés en plus de `proxy/allowlist.txt`. Rempli par `sbx-allow`. |
| `packages` | Outils propres au projet (apt, uv, npm), ajoutés à l'image de base. Créé par `sbx-edit packages`. Voir ci-dessous. |
| `Dockerfile` | Cas avancé, prioritaire sur `packages` : image propre au projet (`FROM ai-sandbox:latest` + `RUN …`). Créé par `sbx-edit Dockerfile`. |
| `proxy-filter/` | Connexions refusées par le proxy, relevées en fin de session et par `sbx-denied`. Voir ci-dessous. |

### Outils propres au projet : `packages`

```text
# projects/<id>/packages : plusieurs paquets par ligne, # pour commenter
apt: ffmpeg poppler-utils
uv:  yt-dlp[default] trafilatura
npm: @mermaid-js/mermaid-cli
```

- Au lancement, le wrapper en tire une image `ai-sandbox:<projet>` = `ai-sandbox:latest` + ces paquets (outils uv et npm installés hors de `/home/dev`, dans le `PATH`).
- Elle n'est reconstruite que si ce fichier (ou le `Dockerfile` du projet) ou l'image de base change : les lancements suivants ne coûtent rien.
- Les noms sont validés (aucun caractère de shell) ; une ligne invalide bloque le lancement.

### Connexions refusées : `proxy-filter/`

À chaque fin de session (avant l'arrêt du proxy, qui efface son journal), le wrapper relève les refus du proxy dans `$SANDBOX_HOME/projects/<id>/proxy-filter/`, sans doublon même avec plusieurs sessions en parallèle :

| Fichier | Contenu |
| :--- | :--- |
| `denied.log` | Tous les refus, cumulés : `<horodatage UTC> <statut> <méthode> <hôte> <port> <URL>`. |
| `denied.txt` | Résumé par hôte et port : nombre de refus, dernier refus, motif. |
| `hosts.txt` | Hôtes de motif `domaine`, un par ligne, au format de l'allowlist. |

- Motif **`domaine`** : l'hôte n'est pas dans l'allowlist. Autorisez-le pour ce projet (`sbx-allow $(sbx-denied --hosts)`, après relecture) ou pour toutes les sandboxes dans `proxy/allowlist.txt`.
- Motif **`port`** : tunnel (`CONNECT`) vers un port autre que 443/22, ou HTTP en clair vers un port autre que 80/443, refusé même pour un domaine autorisé. L'allowlist n'y change rien.
- Seules les requêtes passées par le proxy sont relevées : avec `SBX_NET=open`, seuls les flux SSH y passent.

### Ajouter des répertoires avec `sbx-init`

```text
$ sbx-init
Fichier créé : /home/moi/Work/Sandbox/projects/mon-app-3fa2c1/sandbox.yml
Répertoire à monter (vide pour terminer) : ~/projets/shared-types
Accès [ro/rw] (défaut ro) :
  + /home/moi/projets/shared-types (ro)
Répertoire à monter (vide pour terminer) :
```

- **Refusés** :
  - chemins inexistants ou contenant `:` ou `"` ;
  - le projet lui-même et ses sous-dossiers ;
  - tout dossier contenant `$HOME` ou le dépôt de la sandbox ;
  - les dossiers cachés de `$HOME` (`~/.ssh`, `~/.config`…).
- **Relance** : un répertoire déjà présent voit seulement son mode mis à jour.
- **Migration** : si un ancien `./.sandbox.yml` existe, ses montages `"<chemin>:<chemin>:<mode>"` sont importés. Supprimez-le ensuite : il est **ignoré** au lancement.

Le fichier généré :

```yaml
services:
  agent:
    volumes:
      - ${PROJECT_DIR}:${PROJECT_DIR}
      # Exemple de masquage : - /dev/null:${PROJECT_DIR}/secrets.json:ro
      # --- sandbox-init: répertoires supplémentaires ---
      - "/home/moi/projets/shared-types:/home/moi/projets/shared-types:ro"
```

La ligne marqueur doit rester en place. Les modifications sont prises en compte au lancement suivant.

---

## Réseau

- `proxy/allowlist.txt` contient les domaines autorisés partout :
  - Claude Code ;
  - OpenCode et models.dev ;
  - GitHub ;
  - npm et PyPI ;
  - les dépôts Ubuntu.
- **Ajoutez-y les fournisseurs LLM configurés dans OpenCode et les domaines utilisés par Portctl** : `sbx-denied --hosts` en donne la liste (`sbx-netlog` pour suivre en direct).
- `.domaine` couvre le domaine et ses sous-domaines. Ne listez pas `x.com` et `.x.com` ensemble.
- Les outils passent par `HTTP(S)_PROXY`. Pour Node ≥ 24, `NODE_USE_ENV_PROXY=1` est défini. Un outil qui ignore ces variables échoue (aucune route) au lieu de contourner le proxy.
- **Garantie de passage par le proxy** : avant chaque lancement (sauf `SBX_NET=open`), le wrapper lit la configuration fusionnée (`docker compose config`, base + `sandbox.yml`) et refuse de démarrer si l'agent a un autre réseau que `sbx-internal`, un `network_mode`, si `sbx-internal` n'est plus `internal`, si le proxy n'y est pas branché, ou si `HTTP(S)_PROXY` ne pointe pas vers `http://proxy:3128`. Ce contrôle nécessite `jq` sur l'hôte. Le même contrôle vérifie, dans tous les cas, le durcissement (voir « Modèle de sécurité »).
- `sbx-doctor --smoke` le vérifie aussi de l'intérieur : refus émis par le squid de la sandbox (`X-Squid-Error`), aucune sortie directe (nom, IPv4, IPv6), aucune route par défaut, aucune résolution DNS externe.
- **Git en SSH** passe par le proxy via un `ProxyCommand` intégré à l'image (port 22 autorisé vers les domaines listés). Un `ProxyCommand` de votre `~/.ssh/config` reste prioritaire.
- Pour un projet sensible, retirez GitHub de l'allowlist globale et ajoutez-le uniquement par projet (`sbx-allow .github.com .githubusercontent.com`).

---

## Accès SSH et Git

- `~/.gitconfig` et `~/.ssh/config` sont en lecture seule. Les clés publiques (`*.pub`) sont montées pour `IdentitiesOnly`, les clés privées **jamais**.
- `known_hosts` est propre à la sandbox (`$SANDBOX_HOME/state/known_hosts`, copié de celui de l'hôte au premier lancement) : la sandbox ne peut pas modifier celui de l'hôte.
- Pour pousser en SSH :

  ```bash
  eval "$(ssh-agent -s)"
  ssh-add -t 3600 ~/.ssh/id_ed25519   # idéalement une clé dédiée ou une deploy key
  SBX_SSH=1 sbx-shell -c "ssh -T git@github.com"
  ```

---

## Maintenance et dépannage

- **Mettre à jour Claude Code, OpenCode ou Portctl** : faites la mise à jour sur WSL2. Les binaires sont montés depuis l'hôte, aucune reconstruction n'est nécessaire.
- **Modifier la config Claude Code / OpenCode** (settings, hooks, skills, plugins, MCP) : faites-le **sur WSL2** ; dans la sandbox, elle est en lecture seule.
- **Après une mise à jour de Claude Code**, comparez `ls -A ~/.claude` avec les listes en tête de `bash_fun.sh` (`_SBX_CLAUDE_RW_DIRS`, `_SBX_CLAUDE_RW_FILES`, `_SBX_CLAUDE_MASKED`). Une nouvelle entrée est montée en lecture seule par défaut. Les fichiers que Claude Code crée à la racine de `~/.claude` (verrous, fichiers temporaires) restent dans le conteneur. Si Claude Code échoue dans la sandbox, cherchez `EROFS` / `Read-only file system` dans `~/.claude/debug/`.
- **Ajouter des outils** :
  - à toutes les sandboxes : modifiez le `Dockerfile`, puis lancez `sbx-build` (le wrapper signale une image obsolète) ;
  - à un seul projet : `sbx-edit packages` (ou `sbx-edit Dockerfile` pour un besoin plus complexe) ;
  - ponctuellement : `sbx-root`.
- **Python** : créez le venv dans le projet (`uv venv`) ou déclarez l'outil dans `packages`. Ne montez pas un venv de l'hôte en rw : l'agent pourrait y modifier du code exécuté ensuite sur l'hôte (et la version de Python de l'hôte diffère souvent de celle de l'image).
- **Erreur `Is a directory` sur `.claude.json`** : Docker a créé un dossier à la place du fichier. Lancez `rmdir ~/.claude.json`, puis `sbx-doctor`.
- **Fichiers créés dans la sandbox appartenant à un autre utilisateur** : relancez `sbx-build` (`sbx-doctor` contrôle l'UID).
- **Une requête échoue avec une erreur 403 / `CONNECT tunnel failed`** : le domaine (ou le port) n'est pas autorisé. `sbx-denied` indique l'hôte, le port et le motif. Pour un motif `domaine`, ajoutez-le avec `sbx-allow <domaine>`, puis relancez.
