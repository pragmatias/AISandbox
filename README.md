# AI Sandbox (WSL2 + Docker ou Podman)

Environnement Docker isolé sur **Ubuntu 24.04** pour exécuter **Claude Code**, **OpenCode V2**, **Portctl** ou **VS Code** en réutilisant les binaires natifs, les sessions et la configuration de l'hôte **WSL2**, sans permettre à l'agent d'agir hors de la sandbox.

Chaque outil est un **module** optionnel (`modules/<nom>/`) : n'activez que ceux que vous utilisez, globalement ou par projet, et ajoutez les vôtres (voir « Modules »).

L'objectif : pouvoir lancer `--dangerously-skip-permissions` / `--auto` sereinement.

**Vous débutez ?** Suivez le [guide du débutant](GUIDE_DEBUTANT.md), de l'installation de WSL2 à la première session.

## Vue d'ensemble

Chaque projet a son agent et son proxy. L'agent n'a pas de route vers l'extérieur : il ne sort que par le proxy, qui filtre les domaines.

```mermaid
flowchart LR
    subgraph hote["Hôte WSL2"]
        cmd["Commandes aisbx-*<br/>(bash_fun.sh)"]
        projet["Projet courant"]
        cfg["~/.gitconfig,<br/>~/.ssh/config, *.pub"]
        mods["Modules actifs<br/>claude, opencode, portctl, vscode :<br/>binaires, configs, domaines"]
        conf["Config du projet<br/>$AISBX_HOME/projects/ID"]
    end

    subgraph dock["Docker : projet Compose aisbx-ID"]
        subgraph interne["Réseau aisbx-internal, sans route vers l'extérieur"]
            agent["agent<br/>utilisateur dev, sans capability"]
            proxy["proxy squid<br/>allowlist"]
        end
        vol[("Volumes du projet<br/>cache, npm (+ vscode)")]
    end

    internet(("Internet"))

    cmd -- "docker compose run" --> agent
    projet -- "rw, secrets masqués,<br/>.git/hooks en ro" --> agent
    cfg -- "ro" --> agent
    mods -- "binaires ro, configs ro<br/>sauf l'état des sessions" --> agent
    mods -. "allowlist.txt" .-> proxy
    conf -. "sandbox.yml, allow, modules,<br/>packages, Dockerfile" .-> dock
    vol --- agent
    agent -- "HTTP(S)_PROXY :3128" --> proxy
    proxy -- "réseau aisbx-egress,<br/>domaines autorisés" --> internet
```

---

## Contenu du dépôt

```text
~/Work/Perso/AISandbox/
├── GUIDE_DEBUTANT.md         # Prise en main pas à pas, sans prérequis
├── Dockerfile                # Image Ubuntu 24.04 (outils, Node LTS, uv, utilisateur dev aligné sur l'UID/GID WSL2, sans sudo)
├── docker-compose.base.yml   # Services "agent" (outil lancé) et "proxy" (seule sortie réseau)
├── docker-compose.podman.yml # Override AISBX_ENGINE=podman : Podman rootless
├── docker-compose.open.yml   # Override AISBX_NET=open : Internet sans filtrage
├── bash_fun.sh               # Commandes aisbx-* à sourcer dans ~/.bashrc
├── modules/                  # Un module par outil (voir « Modules »)
│   ├── claude/               #   module.sh, compose.yml, allowlist.txt, smoke.sh
│   ├── opencode/
│   ├── portctl/
│   └── vscode/
├── proxy/
│   ├── squid.conf            # Configuration du proxy allowlist
│   ├── allowlist.txt         # Domaines autorisés pour toutes les sandboxes (hors modules)
│   └── empty.txt             # Allowlist vide (projet sans domaine propre)
├── tests/smoke.sh            # Tests d'isolation du cœur (aisbx-doctor --smoke)
├── projects/<projet>-<hash>/ # Config par projet : sandbox.yml, allow, modules, packages, Dockerfile, proxy-filter/ (créé à l'usage, ignoré par Git)
└── state/known_hosts         # known_hosts propre à la sandbox (créé au premier lancement)
```

### Modèle de sécurité

| Menace | Protection |
| :--- | :--- |
| Un projet reçoit les identifiants d'un outil dont il n'a pas besoin | Seuls les **modules actifs** sont montés (binaire, configs, domaines). La commande d'un module inactif est refusée (voir « Modules »). |
| L'agent installe du code exécuté plus tard **sur l'hôte** (hooks, skills, plugins, statusline, MCP) | `~/.config/opencode` en **lecture seule**. Dans le conteneur, `~/.claude` est un `tmpfs` (créations éphémères) où chaque entrée de l'hôte est montée en **lecture seule**, sauf l'état des sessions (écriture). `local-tools/` et `config.json` de Portctl sont en lecture seule. |
| L'agent pilote les **sessions Claude de l'hôte** (sockets, registre de sessions, jetons IDE) | `daemon/`, `sessions/`, `ide/`, `bridge-spawn/`, `ssh/`, `seed-admin/`, `.cc-writes/` et `shell-snapshots/` ne sont jamais montés : la sandbox n'en voit que ses propres versions, vides et éphémères. |
| L'agent élargit sa propre sandbox | La config par projet est stockée dans `$AISBX_HOME/projects/`, **hors du projet**. Le lancement est refusé si le projet contient `$HOME` ou le dépôt de la sandbox. |
| Pièges dans le projet (`.git/hooks`, `core.fsmonitor`, `.mcp.json`, `.claude/settings.json`, `.vscode/tasks.json` et `launch.json`, `.devcontainer/`, `.envrc`, `mcpServers` / `allowedTools` / `hasTrustDialogAccepted` de `~/.claude.json`, mémoire Claude du projet) | `.git/hooks` est en lecture seule, et un **audit de fin de session** signale toute modification de ces fichiers, quels que soient les modules actifs de la session. |
| Vol des **clés SSH** | Les clés privées ne sont jamais montées (seulement `~/.ssh/config` et les `*.pub`). L'agent SSH n'est relayé qu'avec `AISBX_SSH=1`. |
| **Exfiltration** réseau | Réseau Docker interne sans route vers l'extérieur ; seule sortie : un proxy squid qui n'autorise que les domaines listés (impossible à contourner, même en root). Avant chaque lancement, la configuration Compose résolue est vérifiée : un `sandbox.yml` qui donnerait une autre sortie à l'agent bloque le lancement. |
| Lecture des **secrets** du projet | `.env`, `.env.*`, `*.pem`, `*.key`, `*.p12` et `*.pfx` sont masqués par `/dev/null` au lancement. |
| **VS Code** (`aisbx-code`) relaie l’hôte dans le conteneur (identifiants git/Docker, ports) | Relais désactivés par les réglages Dev Containers requis. Serveur VS Code en **lecture seule** ; extensions recopiées de WSL à chaque session ; le reste de `~/.vscode-server/data` n’est jamais monté. Limites : voir « VS Code dans la sandbox ». |
| Élévation de privilèges, emballement | Pas de sudo, `cap_drop: ALL`, `no-new-privileges`, limites mémoire/CPU/processus, `init`. Un `sandbox.yml` qui lève ces protections (`privileged`, `cap_add`, `pid: host`, socket Docker, montage de `$HOME` ou du dépôt de la sandbox…) bloque le lancement, même avec `AISBX_NET=open`. |

**Limites** :

- Un domaine autorisé qui accepte des écritures avec n'importe quel compte (GitHub, API LLM) reste un canal d'exfiltration pour un attaquant déterminé.
- Un fichier secret créé après le lancement n'est pas masqué.
- L'agent peut modifier les scripts du projet (`package.json`, `Makefile`…) : relisez le diff avant de les exécuter sur l'hôte.

---

## Installation

### 1. Préparer l'hôte WSL2

Placez vos projets et `~/Work/Perso/AISandbox` dans le système de fichiers Linux de WSL2 (pas dans `/mnt/c`, qui dégrade fortement les performances de Docker). Le dépôt de la sandbox ne doit pas se trouver dans un projet que vous ouvrez avec elle.

Installez sur WSL2 les outils que vous utilisez (`claude`, `opencode`, `portctl`, VS Code avec Dev Containers) et connectez-vous-y une fois sur l'hôte. Seul le binaire de la commande lancée est exigé : un module dont l'outil est absent ne gêne pas les autres. Pour ne pas monter ses configurations, retirez-le de la liste des modules (§ 2).

### 2. Charger les commandes dans `~/.bashrc`

Les commandes `aisbx-*` sont des fonctions shell, définies dans `bash_fun.sh`. Il faut les charger dans chaque terminal WSL2 (et non sous Windows), à l'aide de deux lignes :

- `export AISBX_HOME=…` : chemin absolu du dépôt Sandbox, c'est-à-dire le dossier qui contient `docker-compose.base.yml`. Adaptez `$HOME/Work/Perso/AISandbox` à votre emplacement. Ne redéfinissez pas `HOME`. Sans `AISBX_HOME`, toute commande `aisbx-*` s'arrête avec « AISBX_HOME doit pointer vers le dépôt de la sandbox ».
- `source …/bash_fun.sh` : charge les fonctions `aisbx-*`. La garde `[ -f … ]` évite une erreur à chaque ouverture de terminal si le dépôt est déplacé.
- `export AISBX_MODULES_DEFAULT=…` : modules actifs par défaut, `all` ou une liste (`"claude vscode"`). Sans elle, chaque lancement affiche une alerte et active tous les modules (voir « Modules »).

Ajoutez-les à la fin de `~/.bashrc`, **une seule fois** :

```bash
cat >> ~/.bashrc << 'EOF'

# --- Sandbox IA ---
export AISBX_HOME="$HOME/Work/Perso/AISandbox"
export AISBX_MODULES_DEFAULT=all   # ou une liste : "claude vscode"
[ -f "$AISBX_HOME/bash_fun.sh" ] && source "$AISBX_HOME/bash_fun.sh"
EOF
```

Rechargez ensuite le shell (`source ~/.bashrc`, ou ouvrez un nouveau terminal WSL2), puis vérifiez :

```bash
echo "$AISBX_HOME"              # chemin du dépôt Sandbox
type aisbx-doctor                   # « aisbx-doctor is a function »
grep -n AISBX_HOME ~/.bashrc    # le bloc ne doit apparaître qu'une fois
```

Sous zsh, faites la même chose dans `~/.zshrc`.

### 3. Construire l'image et vérifier

```bash
aisbx-build             # construit ai-sandbox:latest avec votre UID/GID (options transmises à docker build, ex. --no-cache)
cd ~/projets/mon-app
aisbx-doctor --smoke    # vérifie l'installation, crée les fichiers montés manquants, puis lance tests/smoke.sh dans la sandbox
```

Pour une image reproductible, épinglez la base : `aisbx-build --build-arg BASE_IMAGE=ubuntu:24.04@sha256:<digest>` (de même `NODE_IMAGE` et `UV_IMAGE`, ex. `--build-arg UV_IMAGE=ghcr.io/astral-sh/uv:<version>`). Le proxy peut aussi être épinglé : `export AISBX_PROXY_IMAGE=ubuntu/squid@sha256:<digest>`.

Docker Engine ≥ 25 est requis (`start_interval` du healthcheck du proxy, qui évite d'attendre 2 s au lancement). Pour Podman, voir ci-dessous.

### 4. Utiliser Podman à la place de Docker (facultatif)

Le moteur est choisi par `AISBX_ENGINE` : `docker` (défaut) ou `podman`. Podman est pris en charge en **rootless** seulement, avec les mêmes protections. Prérequis :

- `podman`, et le binaire autonome `docker-compose` ≥ 2 (Docker lui-même est inutile ; `podman-compose` ne convient pas, le contrôle de sécurité avant lancement dépend de la sortie JSON de `docker-compose`) ;
- le socket utilisateur de Podman : `systemctl --user enable --now podman.socket` (systemd doit être actif dans WSL2) ;
- les contrôleurs cgroup `cpu`, `memory` et `pids` délégués à votre utilisateur. Sans eux, les limites de ressources seraient inapplicables et le lancement est refusé. C'est le cas par défaut sur openSUSE ; pour les déléguer :

  ```bash
  sudo mkdir -p /etc/systemd/system/user@.service.d
  printf '[Service]\nDelegate=cpu cpuset io memory pids\n' | sudo tee /etc/systemd/system/user@.service.d/90-aisbx-delegate.conf
  sudo systemctl daemon-reload   # puis, depuis Windows : wsl --shutdown
  ```

Ajoutez ensuite `export AISBX_ENGINE=podman` à `~/.bashrc`, rechargez le shell, puis :

```bash
aisbx-build             # les images de Docker ne sont pas visibles de Podman
aisbx-doctor --smoke
```

- Images, caches et volumes sont propres à chaque moteur : rien n'est repris de l'un à l'autre.
- Un `sandbox.yml` qui monte le socket de Podman, ou change `userns_mode`, bloque le lancement.
- VS Code : ajoutez `"dev.containers.dockerPath": "podman"` à vos réglages utilisateur.

---

## Utilisation au quotidien

Placez-vous à la racine d'un projet (`cd ~/projets/mon-app`). Les commandes d'un outil exigent que son module soit actif pour le projet (voir « Modules ») :

| Commande | Action |
| :--- | :--- |
| `aisbx-claude` | Lance **Claude Code** (module `claude`). |
| `aisbx-claude-all` | Lance **Claude Code** avec `--dangerously-skip-permissions` (les arguments s'ajoutent : `aisbx-claude-all --continue`). |
| `aisbx-opencode` | Lance **OpenCode V2** (module `opencode`). |
| `aisbx-opencode-all` | Lance **OpenCode V2** avec `--auto`. |
| `aisbx-portctl` | Lance **Portctl** (`portctl run terminal`, module `portctl`). |
| `aisbx-shell` | Ouvre un terminal `bash` dans la sandbox, avec les outils des modules actifs (`aisbx-shell -c "git status"` pour une commande ponctuelle). |
| `aisbx-code` | Ouvre un shell dans la sandbox et y **attache VS Code**, avec votre configuration (module `vscode`, voir « VS Code dans la sandbox »). Quitter le shell ferme la session. |
| `aisbx-root` | Ouvre un shell **root éphémère** (ex. `apt-get install`), dont les installations sont perdues à la sortie. |
| `aisbx-join [session\|conteneur]` | Depuis un second terminal, reprend l'écran d'une session ouverte sur le projet (voir « Rejoindre une session »). |
| `aisbx-init` | Ajoute des répertoires supplémentaires à monter (`ro`/`rw`) et importe un ancien `./.sandbox.yml`. |
| `aisbx-allow [domaine…]` | Autorise des domaines pour ce projet. Sans argument, affiche la liste. |
| `aisbx-modules [module…\|all\|none\|--reset]` | Choisit les modules actifs pour ce projet. Sans argument, affiche les modules actifs et la source du choix. |
| `aisbx-edit [sandbox.yml\|allow\|modules\|packages\|Dockerfile]` | Ouvre un fichier de configuration du projet dans `$EDITOR`. |
| `aisbx-netlog` | Affiche en direct les requêtes vues par le proxy du projet. |
| `aisbx-denied [--hosts\|--clear]` | Affiche toutes les connexions refusées par le proxy pour ce projet (cumulées sur toutes les sessions) ; `--hosts` : hôtes à autoriser, un par ligne ; `--clear` : vide l'historique. |
| `aisbx-build` / `aisbx-doctor [--smoke]` | Construction de l'image / diagnostic. |

### Rejoindre une session

`aisbx-join` affiche dans un second terminal le même écran qu'une session déjà ouverte sur le projet, par exemple la conversation Claude en cours. S'il y en a plusieurs, il les liste : précisez le type (`aisbx-join claude`) ou le nom du conteneur.

- Le clavier est partagé : quitter l'outil depuis le second terminal ferme aussi la session d'origine. Pour quitter seulement le second terminal, tapez `Ctrl-]` puis `d`.
- Le terminal d'origine doit rester ouvert (pas de mode détaché) ; l'audit et le rapport des refus s'y affichent.
- Les deux terminaux partagent une seule taille d'écran : le dernier redimensionnement l'emporte.
- L'historique antérieur n'est pas rejoué. Un outil plein écran se redessine ; un shell peut rester vide jusqu'à `Entrée`.
- Rejoindre une session `aisbx-root` donne ce même shell root.

### Options par commande (variables d'environnement)

```bash
AISBX_SSH=1 aisbx-claude          # relaie l'agent SSH (git push en SSH) ; chargez vos clés avant : ssh-add -t 3600 ~/.ssh/id_ed25519
AISBX_NET=open aisbx-shell        # Internet direct, sans filtrage (annoncé au lancement)
AISBX_MASK=none aisbx-claude      # désactive le masquage des secrets ; ou AISBX_MASK=".env *.key secrets.json"
AISBX_MEM=16g AISBX_CPUS=8 aisbx-claude
AISBX_ENGINE=podman aisbx-shell   # Podman rootless au lieu de Docker (voir Installation § 4)
AISBX_MODULES="opencode" aisbx-shell   # modules actifs pour cette session seulement (voir « Modules »)
```

### Invite du shell

Chaque conteneur a sa propre invite, `[aisbx:<projet>:<session>:<utilisateur>]`, par exemple `[aisbx:ppt:code:dev]`. La session vaut `shell`, `code`, `root`, `claude`, `opencode` ou `portctl` ; l'utilisateur est celui du conteneur (`dev`, ou `root` sous `aisbx-root`). Deux sessions identiques sur le même projet ont la même invite.

### Déroulement d'une session

```mermaid
flowchart TD
    A["aisbx-claude, aisbx-shell, aisbx-code…"] --> A2{"Modules actifs ?<br/>AISBX_MODULES, projet,<br/>AISBX_MODULES_DEFAULT"}
    A2 -- "module de la commande inactif" --> X
    A2 -- oui --> B["Contrôles de l'hôte<br/>AISBX_HOME, fichiers à monter, image à jour"]
    B --> C["Configuration Compose<br/>base + modules actifs + sandbox.yml<br/>(+ open si AISBX_NET=open)"]
    C --> D["Image du projet<br/>packages ou Dockerfile"]
    D --> E{"Configuration résolue sûre ?<br/>durcissement, montages, réseau"}
    E -- non --> X["Lancement refusé"]
    E -- oui --> F["Montages dynamiques<br/>SSH, secrets masqués,<br/>modules : binaires, ~/.claude, VS Code"]
    F --> G["Empreinte des fichiers surveillés"]
    G --> H["Session dans le conteneur"]
    H --> I["Audit : fichiers lus ou exécutés<br/>par l'hôte modifiés ?"]
    I --> J["Rapport des connexions refusées<br/>cumulé dans proxy-filter/"]
    J --> K{"Autre session ouverte<br/>sur le projet ?"}
    K -- non --> L["Arrêt du proxy"]
    K -- oui --> M["Proxy conservé"]
```

### En fin de session

Le wrapper affiche automatiquement :

- **l'audit**, si un fichier exécuté ou lu par l'hôte a changé (hooks git, `.git/config`, `.mcp.json`, `.claude/settings*.json`, `.vscode/tasks.json`, `settings.json` et `launch.json`, `.devcontainer.json`, `.devcontainer/`, `.envrc`, `mcpServers` / `allowedTools` / `hasTrustDialogAccepted` de `~/.claude.json`, mémoire Claude du projet) ;
- **les connexions refusées** par le proxy pendant la session (hôte, port, nombre, dernier refus, motif), à autoriser au besoin avec `aisbx-allow`. Elles sont aussi cumulées dans `proxy-filter/` (voir ci-dessous).

Le proxy s'arrête quand plus aucune session n'est ouverte sur le projet.

---

## Modules

Le **cœur** (proxy, durcissement, audit, config par projet, SSH et git, images) est toujours présent. Chaque outil est un module, dans `modules/<nom>/` :

| Module | Commandes | Monte dans la sandbox | Domaines (`allowlist.txt`) |
| :--- | :--- | :--- | :--- |
| `claude` | `aisbx-claude`, `aisbx-claude-all` | binaire `claude` ; `~/.claude.json` ; `~/.claude` en `tmpfs` avec chaque entrée de l'hôte en ro, sauf l'état des sessions | `.anthropic.com`, `.claude.ai`, `.claude.com` |
| `opencode` | `aisbx-opencode`, `aisbx-opencode-all` | binaire `opencode` ; `~/.config/opencode` en ro ; données et état en rw | `.opencode.ai`, `models.dev` |
| `portctl` | `aisbx-portctl` | binaire `portctl` ; `~/.config/portctl` en rw, sauf `local-tools/` et `config.json` en ro. **Requiert `opencode`**, activé avec lui | à compléter (ceux d'OpenCode viennent de son module) |
| `vscode` | `aisbx-code` | volume `~/.vscode-server` du projet ; serveur de WSL en ro (sessions `aisbx-code`) | serveur et marketplace VS Code (secours) |

### Choisir les modules actifs

Seuls les modules **actifs** d'une session sont montés (binaire, configs, fragment Compose, domaines). La première source définie l'emporte :

1. `AISBX_MODULES="claude vscode" <commande>` : pour cette commande seulement ;
2. `projects/<id>/modules` : le choix du projet, écrit par `aisbx-modules` ;
3. `AISBX_MODULES_DEFAULT` (dans `~/.bashrc`) : le défaut ;
4. à défaut, **alerte** à chaque lancement (et ✗ dans `aisbx-doctor`), puis tous les modules.

Chaque source accepte une liste de modules, `all` (tous) ou `none` (aucun : sandbox du cœur seul). Un nom inconnu bloque le lancement. Un module entraîne ceux qu'il requiert : `aisbx-modules portctl` active aussi `opencode`.

```bash
aisbx-modules                   # modules existants, actifs pour ce projet, et source du choix
aisbx-modules opencode          # ce projet n'aura qu'OpenCode
aisbx-modules --reset           # retour à AISBX_MODULES_DEFAULT
```

La commande d'un module inactif est **refusée**, avec la marche à suivre : un projet tenu à l'écart d'un outil ne reçoit pas ses identifiants par mégarde.

```text
$ aisbx-claude
[aisbx] Erreur : module claude non actif pour ce projet (opencode ; source : projet, …/modules).
   Pour ce projet : aisbx-modules opencode claude
   Pour cette commande seulement : AISBX_MODULES="opencode claude" <commande>
```

**Limite** : comme pour `aisbx-allow`, le proxy est partagé par les sessions ouvertes d'un même projet. Une session lancée avec d'autres modules garde l'allowlist du proxy déjà démarré, jusqu'à ce qu'aucune session ne soit ouverte.

L'audit de fin de session surveille les fichiers de **tous** les modules présents, actifs ou non : ce qui compte, c'est ce que l'hôte exécute ensuite.

### Écrire un module

Créez `modules/<nom>/` (nom en `[a-z][a-z0-9_]*`). Il est chargé avec `bash_fun.sh` ; ajoutez-le à `AISBX_MODULES_DEFAULT` si ce n'est pas `all`.

| Fichier | Rôle |
| :--- | :--- |
| `module.sh` | Obligatoire. Commandes publiques et hooks (ci-dessous). Variables préfixées `_AISBX_<NOM>_`. Dépendances : `_AISBX_MODULE_REQUIRES[<nom>]="<module>…"`. |
| `compose.yml` | Fragment fusionné avec `docker-compose.base.yml` : montages statiques, `environment`, `tmpfs`, volumes. Soumis au même contrôle de durcissement qu'un `sandbox.yml`. |
| `allowlist.txt` | Domaines nécessaires à l'outil, au format de `proxy/allowlist.txt`. |
| `smoke.sh` | Tests ajoutés à `tests/smoke.sh` par `aisbx-doctor --smoke` (fonctions `check`, `deny`, `can_write`, `try_create`, `is_tmpfs`, `tool_present`). |

Hooks de `module.sh`, tous optionnels, nommés `_aisbx_mod_<nom>_<hook>` :

| Hook | Rôle |
| :--- | :--- |
| `prepare` | Crée sur l'hôte les sources montées manquantes (sinon Docker crée un dossier root à leur place). |
| `args <outil lancé>` | Ajoute des options `-v` / `-e` à `extra_args` (binaire, montages dynamiques). `_aisbx_bin_arg <outil> "$1"` monte le binaire en ro et n'échoue que si c'est l'outil lancé. |
| `fingerprint` | Écrit des lignes d'empreinte pour l'audit, en plus des fichiers ajoutés à `_AISBX_WATCHED`. |
| `doctor` | Lignes `✓` / `✗` / `-` de `aisbx-doctor` ; retour 1 = échec. `_aisbx_doctor_bin <outil>` signale le binaire. |
| `smoke_args` | Options de `docker compose run` pour ses tests (ex. `-e`, `VAR=valeur`), une par ligne. |

Une commande publique passe par `_aisbx_mod_run <module> <outil> [arguments…]`, qui la refuse si le module est inactif :

```bash
aisbx-montool() { _aisbx_mod_run montool montool "$@"; }
_aisbx_mod_montool_prepare() { mkdir -p "$HOME/.config/montool"; }
_aisbx_mod_montool_args()    { _aisbx_bin_arg montool "$1"; }
_aisbx_mod_montool_doctor()  { _aisbx_doctor_bin montool; }
```

---

## Configuration par projet

Elle est stockée dans `$AISBX_HOME/projects/<dossier>-<hash>/`, hors du projet, pour que l'agent ne puisse pas la modifier. `aisbx-doctor` affiche le chemin.

| Fichier | Rôle |
| :--- | :--- |
| `sandbox.yml` | Montages supplémentaires (fusionnés avec `docker-compose.base.yml`). Créé par `aisbx-init` ou `aisbx-edit`. |
| `allow` | Domaines autorisés en plus de `proxy/allowlist.txt`. Rempli par `aisbx-allow`. |
| `modules` | Modules actifs pour ce projet. Écrit par `aisbx-modules` ou `aisbx-edit modules`. Absent : `AISBX_MODULES_DEFAULT`. |
| `allow.modules` | Domaines des modules actifs, réécrit à chaque lancement (ne pas modifier). |
| `packages` | Outils propres au projet (apt, uv, npm), ajoutés à l'image de base. Créé par `aisbx-edit packages`. Voir ci-dessous. |
| `Dockerfile` | Cas avancé, prioritaire sur `packages` : image propre au projet (`FROM ai-sandbox:latest` + `RUN …`). Créé par `aisbx-edit Dockerfile`. |
| `proxy-filter/` | Connexions refusées par le proxy, relevées en fin de session et par `aisbx-denied`. Voir ci-dessous. |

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

À chaque fin de session (avant l'arrêt du proxy, qui efface son journal), le wrapper relève les refus du proxy dans `$AISBX_HOME/projects/<id>/proxy-filter/`, sans doublon même avec plusieurs sessions en parallèle :

| Fichier | Contenu |
| :--- | :--- |
| `denied.log` | Tous les refus, cumulés : `<horodatage UTC> <statut> <méthode> <hôte> <port> <URL>`. |
| `denied.txt` | Résumé par hôte et port : nombre de refus, dernier refus, motif. |
| `hosts.txt` | Hôtes de motif `domaine`, un par ligne, au format de l'allowlist. |

- Motif **`domaine`** : l'hôte n'est pas dans l'allowlist. Autorisez-le pour ce projet (`aisbx-allow $(aisbx-denied --hosts)`, après relecture) ou pour toutes les sandboxes dans `proxy/allowlist.txt`.
- Motif **`port`** : tunnel (`CONNECT`) vers un port autre que 443/22, ou HTTP en clair vers un port autre que 80/443, refusé même pour un domaine autorisé. L'allowlist n'y change rien.
- Seules les requêtes passées par le proxy sont relevées : avec `AISBX_NET=open`, seuls les flux SSH y passent.

### Ajouter des répertoires avec `aisbx-init`

```text
$ aisbx-init
Fichier créé : /home/moi/Work/Perso/AISandbox/projects/mon-app-3fa2c1/sandbox.yml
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

```mermaid
flowchart LR
    outil["Outil dans l'agent"] -- "HTTP(S)_PROXY" --> squid{"proxy squid"}
    ssh["git en SSH"] -- "ProxyCommand, port 22" --> squid
    direct["Connexion directe<br/>(outil qui ignore le proxy)"] -. "aucune route" .-> echec["Échec"]
    squid -- "domaine autorisé<br/>et port autorisé" --> net(("Internet"))
    squid -- "motif domaine :<br/>hors allowlist" --> refus["Refusé par squid"]
    squid -- "motif port :<br/>CONNECT hors 443/22,<br/>HTTP hors 80/443" --> refus
    refus -- "fin de session,<br/>aisbx-denied" --> log["proxy-filter/<br/>denied.log, denied.txt, hosts.txt"]
    log -. "après relecture :<br/>aisbx-allow" .-> allow["allow du projet"]
    allow -.-> squid
    global["proxy/allowlist.txt<br/>(toutes les sandboxes)"] -.-> squid
    modallow["allowlist.txt<br/>des modules actifs"] -.-> squid
```

- Domaines autorisés, cumulés :
  - `proxy/allowlist.txt`, pour toutes les sandboxes : GitHub, npm et PyPI, les dépôts Ubuntu ;
  - `modules/<nom>/allowlist.txt`, pour les modules actifs de la session (Claude Code, OpenCode et models.dev, VS Code…) ;
  - `projects/<id>/allow`, pour le projet (`aisbx-allow`).
- **Ajoutez les fournisseurs LLM configurés dans OpenCode à `modules/opencode/allowlist.txt`, et les domaines utilisés par Portctl à `modules/portctl/allowlist.txt`** : `aisbx-denied --hosts` en donne la liste (`aisbx-netlog` pour suivre en direct).
- `.domaine` couvre le domaine et ses sous-domaines. Ne listez pas `x.com` et `.x.com` ensemble.
- Les outils passent par `HTTP(S)_PROXY`. Pour Node ≥ 24, `NODE_USE_ENV_PROXY=1` est défini. Un outil qui ignore ces variables échoue (aucune route) au lieu de contourner le proxy.
- **Garantie de passage par le proxy** : avant chaque lancement (sauf `AISBX_NET=open`), le wrapper lit la configuration fusionnée (`docker compose config` : base, modules actifs et `sandbox.yml`) et refuse de démarrer si l'agent a un autre réseau que `aisbx-internal`, un `network_mode`, si `aisbx-internal` n'est plus `internal`, si le proxy n'y est pas branché, ou si `HTTP(S)_PROXY` ne pointe pas vers `http://proxy:3128`. Ce contrôle nécessite `jq` sur l'hôte. Le même contrôle vérifie, dans tous les cas, le durcissement (voir « Modèle de sécurité »).
- `aisbx-doctor --smoke` le vérifie aussi de l'intérieur : refus émis par le squid de la sandbox (`X-Squid-Error`), aucune sortie directe (nom, IPv4, IPv6), aucune route par défaut, aucune résolution DNS externe.
- **Git en SSH** passe par le proxy via un `ProxyCommand` intégré à l'image (port 22 autorisé vers les domaines listés). Un `ProxyCommand` de votre `~/.ssh/config` reste prioritaire.
- Pour un projet sensible, retirez GitHub de l'allowlist globale et ajoutez-le uniquement par projet (`aisbx-allow .github.com .githubusercontent.com`).

---

## VS Code dans la sandbox

`aisbx-code` (module `vscode`) démarre la sandbox du projet (conteneur `aisbx-<id>-code`), garde un shell `[aisbx:<projet>:code:dev]` dans le terminal et ouvre une fenêtre VS Code **attachée au conteneur** : terminal, extensions, debug et tâches s'exécutent dans la sandbox, avec les mêmes protections que `aisbx-claude`. Quitter le shell ferme la session (VS Code est déconnecté, puis audit et rapport habituels). Une seule session `aisbx-code` par projet.

```mermaid
sequenceDiagram
    actor U as Vous
    participant W as Terminal WSL2
    participant C as Conteneur aisbx-ID-code
    participant V as Client VS Code
    U->>W: aisbx-code
    W->>C: démarre la sandbox, shell au premier plan
    Note over W,C: en arrière-plan, dès que le conteneur tourne
    W->>C: recopie extensions, réglages Remote et listes des profils
    W->>V: ouvre une fenêtre attachée au conteneur (profil AISBX_VSCODE_PROFILE)
    V->>C: lance le serveur VS Code (bin/ de WSL, en lecture seule)
    U->>W: exit
    W->>C: arrêt du conteneur, audit et rapport
    C--xV: déconnexion
```

**Votre configuration est reprise** :

- réglages utilisateur, raccourcis, thèmes, extensions d'interface : fournis par le client VS Code, comme pour WSL ;
- serveur VS Code : `~/.vscode-server/bin` de WSL, monté en **lecture seule** (aucun téléchargement) ;
- extensions WSL (`~/.vscode-server/extensions`) et réglages « Remote » (`data/Machine`) : **recopiés à l'identique** à chaque lancement dans un volume propre au projet. Pour ajouter une extension, installez-la sur WSL : elle apparaît à la session suivante (une extension installée dans la sandbox est retirée). La liste par défaut de WSL (`extensions/extensions.json`) n'est pas recopiée : le serveur la reconstruit à partir des dossiers, sans quoi il supprime les extensions qui n'y figurent pas.
- profils VS Code : la liste des extensions de chaque profil WSL (`data/User/profiles/*/extensions.json`) est recopiée, avec les chemins adaptés au conteneur ;
- profil actif : ajoutez `export AISBX_VSCODE_PROFILE="<nom du profil de vos fenêtres WSL>"` à `~/.bashrc` pour que `aisbx-code` ouvre la fenêtre avec ce profil. Indiquez le nom exact : un nom inconnu crée un profil vide.

Le reste de `~/.vscode-server/data` (`globalStorage`, jetons d'extensions, journaux) n'est jamais monté.

**Mise en place (une fois)** : installez l'extension **Dev Containers**, puis ajoutez à vos réglages utilisateur :

```json
"dev.containers.executeInWSL": true,
"dev.containers.gitCredentialHelperConfigLocation": "none",
"dev.containers.copyGitConfig": false,
"dev.containers.dockerCredentialHelper": false,
"remote.autoForwardPorts": false
```

Avec Podman, ajoutez aussi `"dev.containers.dockerPath": "podman"`. Ci-dessus, la première ligne fait utiliser le Docker (ou le Podman) de WSL ; les autres empêchent VS Code de transmettre vos identifiants git et Docker à la sandbox, et d'exposer ses ports sur l'hôte.

**Connexion** : `aisbx-code` ouvre la fenêtre automatiquement. À défaut, depuis une fenêtre VS Code connectée à WSL : `Ctrl+Shift+P` → « Dev Containers: Attach to Running Container… » → `aisbx-<id>-code`, puis *File → Open Folder* → dossier du projet. La barre d'état affiche alors « Container aisbx-<id>-code ».

**Vérification**, dans un terminal VS Code de la sandbox : invite `[aisbx:<projet>:code:dev]`, `curl https://example.com` refusé par squid, `ssh-add -l` en échec (sauf `AISBX_SSH=1`), `printf 'protocol=https\nhost=github.com\n\n' | git credential fill` sans identifiant.

**Après une mise à jour de VS Code**, ouvrez d'abord une fenêtre WSL (elle installe le nouveau serveur), puis relancez `aisbx-code` : le wrapper le signale sinon.

**Diagnostic** : `aisbx-doctor` vérifie `code` dans le `PATH`, le serveur de la version courante sur WSL, l'extension Dev Containers et `AISBX_VSCODE_PROFILE`. La première session d'un projet annonce la recopie des extensions (environ 1 min). Si elle échoue, `aisbx-code` en affiche la cause ; si le volume `~/.vscode-server` n'est pas inscriptible par `dev` (volume créé par une ancienne image), il affiche la commande de réparation.

**Limites** :

- le conteneur peut ouvrir des URL dans le navigateur de l'hôte (`$BROWSER`, `code --openExternal`) : canal de sortie hors proxy ;
- le serveur VS Code de la sandbox dialogue avec le client VS Code de l'hôte ;
- les extensions n'atteignent que les domaines autorisés (`aisbx-denied --hosts` pour les identifier) ;
- les modifications de `.vscode/tasks.json`, `settings.json`, `launch.json` et de `.devcontainer/` déclenchent l'audit de fin de session : c'est attendu, relisez-les avant d'ouvrir le projet hors sandbox (un « Reopen in Container » sur l'hôte peut monter le socket Docker ou passer en `privileged`).

---

## Accès SSH et Git

- `~/.gitconfig` et `~/.ssh/config` sont en lecture seule. Les clés publiques (`*.pub`) sont montées pour `IdentitiesOnly`, les clés privées **jamais**.
- `known_hosts` est propre à la sandbox (`$AISBX_HOME/state/known_hosts`, copié de celui de l'hôte au premier lancement) : la sandbox ne peut pas modifier celui de l'hôte.
- Pour pousser en SSH :

  ```bash
  eval "$(ssh-agent -s)"
  ssh-add -t 3600 ~/.ssh/id_ed25519   # idéalement une clé dédiée ou une deploy key
  AISBX_SSH=1 aisbx-shell -c "ssh -T git@github.com"
  ```

---

## Maintenance et dépannage

- **Mettre à jour Claude Code, OpenCode ou Portctl** : faites la mise à jour sur WSL2. Les binaires sont montés depuis l'hôte, aucune reconstruction n'est nécessaire.
- **Modifier la config Claude Code / OpenCode** (settings, hooks, skills, plugins, MCP) : faites-le **sur WSL2** ; dans la sandbox, elle est en lecture seule.
- **Après une mise à jour de Claude Code**, comparez `ls -A ~/.claude` avec les listes en tête de `modules/claude/module.sh` (`_AISBX_CLAUDE_RW_DIRS`, `_AISBX_CLAUDE_RW_FILES`, `_AISBX_CLAUDE_MASKED`). Une nouvelle entrée est montée en lecture seule par défaut. Les fichiers que Claude Code crée à la racine de `~/.claude` (verrous, fichiers temporaires) restent dans le conteneur. Si Claude Code échoue dans la sandbox, cherchez `EROFS` / `Read-only file system` dans `~/.claude/debug/`.
- **Ajouter des outils** :
  - à toutes les sandboxes : modifiez le `Dockerfile`, puis lancez `aisbx-build` (le wrapper signale une image obsolète) ;
  - à un seul projet : `aisbx-edit packages` (ou `aisbx-edit Dockerfile` pour un besoin plus complexe) ;
  - ponctuellement : `aisbx-root`.
- **Python** : créez le venv dans le projet (`uv venv`) ou déclarez l'outil dans `packages`. Ne montez pas un venv de l'hôte en rw : l'agent pourrait y modifier du code exécuté ensuite sur l'hôte (et la version de Python de l'hôte diffère souvent de celle de l'image).
- **Erreur `Is a directory` sur `.claude.json`** : Docker a créé un dossier à la place du fichier. Lancez `rmdir ~/.claude.json`, puis `aisbx-doctor`.
- **Volumes de l'ancien nommage (`*_sbx-*`)** : plus utilisés depuis le renommage en `aisbx`. `aisbx-doctor` les liste avec leur taille et la commande de suppression ; rien n'est supprimé automatiquement.
- **Fichiers créés dans la sandbox appartenant à un autre utilisateur** : relancez `aisbx-build` (`aisbx-doctor` contrôle l'UID).
- **Une requête échoue avec une erreur 403 / `CONNECT tunnel failed`** : le domaine (ou le port) n'est pas autorisé. `aisbx-denied` indique l'hôte, le port et le motif. Pour un motif `domaine`, ajoutez-le avec `aisbx-allow <domaine>`, puis relancez.
- **Erreur `proxyconnect tcp: dial tcp 172.x.x.x:3128: connect: no route to host`** : l'agent ne joint pas le proxy (`aisbx-doctor --smoke` échoue sur « proxy joignable »). Cause habituelle : le pare-feu de l'hôte (firewalld, actif par défaut sur openSUSE/Fedora) rejette le trafic des bridges Docker, dont le réseau interne `br-<id>` créé à chaque projet. En root :

  ```bash
  firewall-cmd --permanent --zone=docker --add-interface='br-+'
  firewall-cmd --permanent --zone=docker --add-interface=docker0
  firewall-cmd --reload
  ```

  Si aucun bridge n'apparaît dans la zone (`firewall-cmd --zone=docker --list-interfaces`), redémarrez Docker et faites-le démarrer après firewalld (`systemctl edit docker` : `[Unit]` `After=firewalld.service`). L'isolation du réseau `internal` n'est pas affaiblie : elle repose sur les règles propres de Docker. Vérifiez avec `aisbx-doctor --smoke`.
