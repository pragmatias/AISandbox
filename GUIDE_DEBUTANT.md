# Guide du débutant : utiliser la sandbox IA

Ce guide part de zéro : vous avez récupéré (cloné) ce projet, et rien d'autre. À la fin, vous ferez travailler **Claude Code**, un assistant de programmation, dans un environnement isolé de votre ordinateur.

Suivez les étapes dans l'ordre. Chacune se termine par une vérification : ne passez à la suivante que si elle réussit. En cas de problème, voyez [Dépannage](#dépannage). Les mots techniques sont expliqués dans le [lexique](#lexique).

**Il vous faut :**

- un PC sous Windows 11, ou Windows 10 version 2004 ou plus récente, avec les droits d'administrateur ;
- une connexion Internet et quelques gigaoctets libres ;
- un compte Claude qui donne accès à Claude Code.

Vous êtes déjà sous Linux (Ubuntu) ? Passez directement à l'[étape 2](#étape-2--placer-le-projet-au-bon-endroit).

---

## À quoi sert cette sandbox ?

Un assistant comme Claude Code peut lire vos fichiers, en modifier et lancer des commandes. C'est ce qui le rend utile, mais une erreur ou une instruction malveillante cachée dans un fichier peut faire des dégâts.

La **sandbox** (« bac à sable ») l'enferme dans un espace séparé :

| L'assistant peut | L'assistant ne peut pas |
| :--- | :--- |
| Lire et modifier **le dossier du projet** que vous ouvrez | Voir vos autres dossiers personnels |
| Aller sur quelques sites autorisés (GitHub, npm, PyPI, Claude…) | Aller ailleurs sur Internet |
| Utiliser votre connexion à Claude | Lire vos clés SSH privées ou les fichiers secrets courants du projet (`.env`, `*.key`…) |

> **À retenir : votre projet, lui, n'est pas protégé.** L'assistant travaille sur les vrais fichiers, il peut donc les modifier ou les supprimer. Gardez toujours une copie, par exemple avec Git (étape 6).

---

## Étape 1 : installer Linux dans Windows

La sandbox fonctionne sous Linux. Windows sait en faire tourner un grâce à **WSL**.

1. Dans le menu Démarrer, cherchez **PowerShell**, faites un clic droit, puis **Exécuter en tant qu'administrateur**.
2. Tapez cette commande, puis `Entrée` :

   ```powershell
   wsl --install
   ```

3. Redémarrez l'ordinateur.
4. Ouvrez **Ubuntu** depuis le menu Démarrer. À la première ouverture, choisissez un nom d'utilisateur (en minuscules, sans espace) et un mot de passe. **Rien ne s'affiche quand vous tapez le mot de passe : c'est normal.** Retenez-le, il sera redemandé.

La fenêtre qui s'ouvre est un **terminal** : on y tape des commandes, une par une, validées par `Entrée`.

> **Sauf indication contraire, toutes les commandes de la suite se tapent dans ce terminal Ubuntu**, pas dans PowerShell. Pour coller : clic droit, ou `Ctrl+Maj+V`.

**Vérification** : dans PowerShell, la ligne Ubuntu doit indiquer `2` dans la colonne `VERSION`.

```powershell
wsl --list --verbose
```

---

## Étape 2 : placer le projet au bon endroit

Le projet doit se trouver **dans Linux**, et non sur le disque Windows (`C:`), où il serait lent et où ses fichiers peuvent être altérés. Ce guide le place dans `~/AISandbox` ; `~` désigne votre dossier personnel Linux.

Installez d'abord quelques outils. `sudo` exécute une commande en administrateur et demande votre mot de passe Ubuntu.

```bash
sudo apt update
sudo apt install -y git jq curl ca-certificates nano
```

Choisissez ensuite **un seul** des deux cas.

**Cas A : le projet est sur le disque Windows.** Par exemple, `C:\Users\Marie\AISandbox` s'écrit `/mnt/c/Users/Marie/AISandbox` dans Ubuntu. Adaptez la première ligne :

```bash
SOURCE="/mnt/c/Users/Marie/AISandbox"
git clone "$SOURCE" ~/AISandbox
git -C ~/AISandbox remote set-url origin "$(git -C "$SOURCE" remote get-url origin)"
```

**Cas B : le projet est déjà dans Linux.** Déplacez-le, en adaptant le premier chemin (inutile s'il est déjà dans `~/AISandbox`) :

```bash
mv ~/chemin/actuel/AISandbox ~/AISandbox
```

**Vérification** : cette commande doit afficher le chemin du fichier, sans erreur.

```bash
ls ~/AISandbox/bash_fun.sh
```

---

## Étape 3 : installer Docker

**Docker** crée l'espace isolé, appelé **conteneur**. Copiez chaque bloc en entier.

1. Déclarez le site de téléchargement officiel de Docker :

   ```bash
   sudo install -m 0755 -d /etc/apt/keyrings
   sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
   sudo chmod a+r /etc/apt/keyrings/docker.asc
   ```

   ```bash
   sudo tee /etc/apt/sources.list.d/docker.sources <<EOF
   Types: deb
   URIs: https://download.docker.com/linux/ubuntu
   Suites: $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
   Components: stable
   Architectures: $(dpkg --print-architecture)
   Signed-By: /etc/apt/keyrings/docker.asc
   EOF
   ```

2. Installez Docker et autorisez votre utilisateur à s'en servir :

   ```bash
   sudo apt update
   sudo apt install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
   sudo usermod -aG docker "$USER"
   ```

   Cette autorisation équivaut à des droits d'administrateur sur votre Linux : ne la donnez pas à un autre utilisateur sans y réfléchir.

3. Pour qu'elle prenne effet, fermez Ubuntu, tapez ceci dans **PowerShell**, puis rouvrez Ubuntu :

   ```powershell
   wsl --shutdown
   ```

   Sous Linux sans Windows, déconnectez-vous puis reconnectez-vous.

**Vérification** : la première commande affiche « Hello from Docker! » ; la seconde, un numéro de version égal ou supérieur à 25.

```bash
docker run --rm hello-world
docker version --format '{{.Server.Version}}'
```

---

## Étape 4 : installer Claude Code et s'y connecter

La sandbox réutilise le Claude Code installé dans Ubuntu, avec votre connexion.

```bash
curl -fsSL https://claude.ai/install.sh | bash
```

Rien ne s'affiche pendant le téléchargement : patientez. **Ouvrez ensuite un nouveau terminal Ubuntu**, puis connectez-vous une première fois :

```bash
mkdir -p ~/projets/essai
cd ~/projets/essai
claude
```

Suivez les instructions à l'écran : une page web s'ouvre pour vous connecter à votre compte. Une fois la connexion faite, tapez `/exit` pour quitter.

**Vérification** :

```bash
claude --version
```

> Ce premier lancement se fait **hors** de la sandbox et ne sert qu'à vous connecter. Ensuite, utilisez toujours `aisbx-claude`.

---

## Étape 5 : activer et construire la sandbox

1. Ajoutez les commandes de la sandbox à votre terminal. Copiez ce bloc **une seule fois** :

   ```bash
   cat >> ~/.bashrc << 'EOF'

   # --- Sandbox IA ---
   export AISBX_HOME="$HOME/AISandbox"
   export AISBX_MODULES_DEFAULT="claude"
   export EDITOR=nano
   [ -f "$AISBX_HOME/bash_fun.sh" ] && source "$AISBX_HOME/bash_fun.sh"
   EOF
   source ~/.bashrc
   ```

   Ces lignes indiquent où se trouve la sandbox, quel outil elle propose (Claude Code seulement) et quel éditeur de texte utiliser.

2. Construisez l'environnement. Cela peut prendre plusieurs minutes, et n'est à refaire que si la sandbox vous le demande :

   ```bash
   aisbx-build
   ```

**Vérification** : lancez le diagnostic complet depuis le projet d'essai.

```bash
cd ~/projets/essai
aisbx-doctor --smoke
```

Une longue liste de tests défile. Cherchez cette ligne vers la fin, avec **0 échec** (le nombre de réussites peut varier) :

```text
Résultat : 35 réussi(s), 0 échec(s)
```

Une ligne `✓` est un succès, `✗` un problème à corriger, `-` une simple information.

---

## Étape 6 : votre première session

1. **Placez-vous dans le dossier du projet.** L'assistant ne voit que le dossier où vous vous trouvez au lancement ; c'est donc l'étape la plus importante.

   ```bash
   cd ~/projets/essai
   ```

2. **Faites une sauvegarde avec Git**, pour pouvoir revenir en arrière. La première fois, indiquez votre nom et votre adresse :

   ```bash
   git config --global user.name "Votre Nom"
   git config --global user.email "vous@example.com"
   git init
   echo "# Essai" > README.md
   git add README.md
   git commit -m "Point de départ"
   ```

3. **Lancez Claude Code dans la sandbox** :

   ```bash
   aisbx-claude
   ```

4. **Demandez quelque chose**, en français, par exemple :

   > Crée une page web `index.html` qui affiche l'heure.

   Claude demande votre accord avant les actions sensibles. Lisez, puis acceptez ou refusez.

5. **Quittez** en tapant `/exit`.

6. **Regardez ce qui a changé** :

   ```bash
   git status
   git diff
   ```

   `git status` liste les fichiers nouveaux ou modifiés ; `git diff` montre le détail des modifications (`q` pour en sortir). Un fichier tout juste créé n'apparaît que dans le premier.

   Pour ouvrir le dossier dans l'Explorateur Windows : `explorer.exe .` (avec le point).

7. **Conservez le résultat**, s'il vous convient :

   ```bash
   git add index.html
   git commit -m "Ajout de la page web"
   ```

### Constater l'isolation

`aisbx-shell` ouvre un terminal **dans** la sandbox. Son invite commence par `[aisbx:essai:shell:dev]`.

```bash
aisbx-shell
```

Tapez-y ces commandes :

```bash
ls ~/projets
curl https://example.com
exit
```

La première ne montre que `essai`, même si vous avez d'autres projets. La deuxième échoue avec une erreur `403`, car ce site n'est pas autorisé. La troisième vous ramène dans votre terminal habituel.

---

## Au quotidien

Une fois l'installation faite, deux commandes suffisent :

```bash
cd ~/projets/mon-projet
aisbx-claude
```

| Commande | Ce qu'elle fait |
| :--- | :--- |
| `aisbx-claude` | Lance Claude Code dans la sandbox |
| `aisbx-claude --continue` | Reprend la dernière conversation du projet |
| `aisbx-claude-all` | Comme `aisbx-claude`, mais **sans demander votre accord** (voir ci-dessous) |
| `aisbx-shell` | Ouvre un terminal dans la sandbox |
| `aisbx-denied` | Liste les sites que la sandbox a bloqués |
| `aisbx-allow site.com` | Autorise un site pour ce projet |
| `aisbx-init` | Donne accès à un dossier supplémentaire |
| `aisbx-edit packages` | Ajoute des logiciels à la sandbox de ce projet |
| `aisbx-doctor` | Vérifie que tout est en ordre |

**`aisbx-claude-all`** laisse l'assistant enchaîner les actions sans vous consulter. La sandbox est conçue pour cela, mais il peut toujours abîmer le projet ouvert. Attendez d'être à l'aise, et sauvegardez avec Git avant chaque utilisation.

### Autoriser un site bloqué

En fin de session, la sandbox liste les connexions refusées. Si l'une d'elles vous est utile et que vous connaissez ce site :

```bash
aisbx-allow docs.python.org
```

L'autorisation vaut pour ce projet, au lancement suivant. Pour inclure les sous-domaines, ajoutez un point devant : `aisbx-allow .python.org`. N'autorisez pas `example.com` : `aisbx-doctor --smoke` s'en sert pour vérifier que le filtrage fonctionne. N'autorisez pas un site inconnu seulement parce que l'assistant le demande : c'est par là que des données pourraient sortir.

### Donner accès à un autre dossier

Dans le dossier du projet, lancez `aisbx-init` et répondez aux questions. Choisissez `ro` (lecture seule) sauf si l'assistant doit modifier ce dossier (`rw`).

### Les messages de fin de session

- **Audit** : l'assistant a modifié un fichier que votre ordinateur pourrait exécuter hors de la sandbox. Relisez ce fichier avant de continuer.
- **Connexions refusées** : simple information. Il n'y a rien à faire si tout a fonctionné.

---

## Les bonnes habitudes

1. Lancez la sandbox depuis **le dossier d'un seul projet**. Elle refuse de démarrer depuis votre dossier personnel.
2. Faites un `git commit` **avant** chaque session.
3. Relisez les changements (`git diff`) **avant d'exécuter hors de la sandbox** un programme écrit ou modifié par l'assistant.
4. Ne mettez pas de mot de passe dans les fichiers du projet. Seuls certains noms sont masqués (`.env`, `.env.*`, `*.pem`, `*.key`, `*.p12`, `*.pfx`), jusqu'à trois niveaux de dossiers, et seulement s'ils existaient au lancement.
5. Évitez `AISBX_NET=open` et `AISBX_MASK=none`, que vous pourriez trouver dans la documentation : ils désactivent des protections.

---

## Mettre à jour

- **Claude Code** : `claude update`, dans le terminal Ubuntu (hors sandbox).
- **La sandbox** : récupérez la nouvelle version, puis reconstruisez et vérifiez. `git pull` demande d'avoir accès au dépôt d'origine.

  ```bash
  git -C ~/AISandbox pull
  source ~/.bashrc
  aisbx-build
  cd ~/projets/essai
  aisbx-doctor --smoke
  ```

---

## Dépannage

Commencez toujours par `aisbx-doctor`, depuis le dossier d'un projet : il indique souvent la solution.

| Message ou symptôme | Que faire |
| :--- | :--- |
| `aisbx-claude: command not found` | Vous êtes peut-être dans PowerShell : ouvrez Ubuntu. Sinon, ouvrez un nouveau terminal, puis vérifiez l'étape 5. |
| `AISBX_HOME doit pointer vers le dépôt de la sandbox` | Le projet n'est pas dans `~/AISandbox`. Reprenez l'étape 2, ou corrigez le chemin avec `nano ~/.bashrc`. |
| `permission denied` en parlant de Docker | Reprenez l'étape 3 à partir de `sudo usermod`, sans oublier `wsl --shutdown`. |
| `Cannot connect to the Docker daemon` | Docker est arrêté : `sudo systemctl start docker`. Si `systemctl` ne fonctionne pas, voir ci-dessous. |
| `image ai-sandbox:latest absente` ou `Image obsolète` | Lancez `aisbx-build`. |
| `binaire natif 'claude' introuvable` | Ouvrez un nouveau terminal. Si `claude --version` échoue aussi, reprenez l'étape 4. |
| `jq est requis sur l'hôte` | `sudo apt install -y jq` |
| `contient votre dossier personnel` ou `est dans le projet courant` | Vous n'êtes pas dans le dossier d'un projet : `cd ~/projets/mon-projet`. |
| `$'\r': command not found` | Les fichiers ont été altérés par Windows. Supprimez la copie de `~/AISandbox`, puis refaites le cas A de l'étape 2. |
| Erreur `403` ou `CONNECT tunnel failed` | Le site n'est pas autorisé : `aisbx-denied`, puis `aisbx-allow` si vous lui faites confiance. |

**`systemctl` ne fonctionne pas** : votre Ubuntu n'utilise pas *systemd*. Tapez `sudo nano /etc/wsl.conf` et ajoutez ces deux lignes. Enregistrez avec `Ctrl+O` puis `Entrée`, quittez avec `Ctrl+X`, lancez `wsl --shutdown` dans PowerShell et rouvrez Ubuntu.

```ini
[boot]
systemd=true
```

---

## Lexique

| Mot | Signification |
| :--- | :--- |
| **Clone** | Copie complète d'un projet Git sur votre ordinateur. |
| **Commit** | Sauvegarde de l'état du projet, à laquelle on peut revenir. |
| **Conteneur** | Espace isolé dans lequel tourne l'assistant. Il est supprimé à la fin de la session ; votre projet reste. |
| **Docker** | Logiciel qui crée les conteneurs. |
| **Git** | Outil qui garde l'historique des fichiers d'un projet. |
| **Hôte** | Votre système Ubuntu, hors de la sandbox. |
| **Image** | Modèle à partir duquel un conteneur est créé. `aisbx-build` la construit. |
| **Module** | Outil proposé dans la sandbox : `claude`, `opencode`, `portctl` ou `vscode`. |
| **Proxy** | Intermédiaire qui filtre l'accès à Internet de la sandbox. |
| **Terminal** | Fenêtre où l'on tape des commandes. |
| **WSL** | Fonction de Windows qui fait tourner un Linux. |

---

## Aller plus loin

Le [README](README.md) est la documentation complète. Une fois à l'aise, voyez notamment :

- [Modules](README.md#modules) : utiliser d'autres outils que Claude Code ;
- [VS Code dans la sandbox](README.md#vs-code-dans-la-sandbox) : travailler dans un éditeur graphique ;
- [Accès SSH et Git](README.md#accès-ssh-et-git) : envoyer votre code vers GitHub ;
- [Modèle de sécurité](README.md#modèle-de-sécurité) : ce qui est protégé, et les limites.
