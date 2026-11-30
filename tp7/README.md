# TP7 — Secrets et sécurité du cluster

Point de départ : la stack du TP6 (QuickPoll derrière Traefik, réseau de la base
chiffré). Chaque manipulation est précédée d'une **prédiction**, puis comparée
au résultat. Toutes les sorties de commandes sont dans [sorties/](sorties/).
Les heures sont en UTC.

**Aucun secret ni clé dans ce dépôt** : le mot de passe de la base n'est
jamais affiché (les scripts le gardent dans une variable et ne rapportent que
« trouvé » ou « absent »). La clé d'autolock est conservée hors du dépôt et
hors du cluster, sur la machine hôte (`~/swarm-tp/swarm-unlock-key.txt`, droits
`600`).

## Fichiers

| Fichier | Rôle |
|---|---|
| [stack.yml](stack.yml) | stack QuickPoll durcie (secret `_v2`, config nginx, utilisateurs, lecture seule, capacités, images épinglées) |
| [proxy.yml](proxy.yml) | Traefik (inchangé depuis le TP6) |
| [configs/front-nginx-v1.conf](configs/front-nginx-v1.conf), [configs/front-nginx-v2.conf](configs/front-nginx-v2.conf) | configuration nginx du front, sortie de l'image |
| [rotation.sh](rotation.sh) | runbook exécutable de rotation du mot de passe |
| [redeploy.sh](redeploy.sh) | déploiement dans le lab |
| [../app/api/Dockerfile](../app/api/Dockerfile), [../app/front/Dockerfile](../app/front/Dockerfile) | correctifs de l'étape 7 |

## Adaptations au lab

- Base `postgres`, réseau `backend`, nœuds `manager`, `worker-01`, `worker-02`.
- **Étape 5** : dans ce lab, chaque nœud est un conteneur `docker:dind` dont
  `/var/lib/docker` est un `tmpfs`. « Redémarrer Docker » sur l'unique
  manager effacerait tout l'état du Swarm, et non le verrouiller. On a donc
  ajouté un **2e manager temporaire** (`manager-2`, `/var/lib/docker` sur un
  vrai volume, en `drain`), redémarré lui, puis retiré proprement.
- Le Docker Hub limitait les téléchargements : les images manquantes ont été
  prises sur `mirror.gcr.io` ou `ghcr.io`, et recopiées dans le registry privé
  quand un nœud en avait besoin.

---

## 1. L'inventaire : qui peut lire quoi ?

**Prédiction** : absent partout, sauf dans le fichier
`/run/secrets/db_password` du conteneur de l'API.

[sorties/etape1-inventaire.txt](sorties/etape1-inventaire.txt)

| Endroit | Trouvé ? | Comment avez-vous vérifié ? |
|---|---|---|
| Le fichier de stack | **non** | `grep -cF "$PW" stack.yml` (secret `external: true`, seul le nom figure) |
| L'historique Git | **non** | `git log -p --all \| grep -cF "$PW"`. Aucun mot de passe en clair non plus dans l'historique : `git log -G 'POSTGRES_PASSWORD: '` ne renvoie rien, la stack utilisait déjà `*_PASSWORD_FILE` au premier commit |
| `docker service inspect` | **non** | il montre seulement la référence : `{"File":{"Name":"db_password","UID":"0","GID":"0","Mode":292},"SecretName":"quickpoll_db_password"}` |
| `docker secret inspect` | **non** | `Spec.Data` est vide (`[]`) : l'API Docker ne renvoie jamais la valeur |
| `docker inspect` du conteneur API | **non** | `grep -cF` sur toute la sortie |
| Variables d'environnement de l'API | **non** | `env` ne contient que `DB_PASSWORD_FILE=/run/secrets/db_password` |
| Système de fichiers de l'API | **OUI** | `cat /run/secrets/db_password`, en clair |
| Même endroit dans le front | **non** | `/run/secrets` n'existe pas : le front n'a pas reçu le secret |
| Disque du manager (`/var/lib/docker/swarm`) | **non** (en clair) | `grep -r` : l'état Raft est chiffré (`raft/wal-v3-encrypted`, `snap-v3-encrypted`) |

- **Où, comment, avec quels droits ?** Le secret est monté sur
  `/run/secrets/db_password`, dans un **`tmpfs`** (en mémoire, jamais écrit sur
  le disque du nœud), monté `ro`, fichier `-r--r--r--` (`0444`), propriétaire
  `root:root`. L'API, qui tourne en `node` (uid 1000), peut le lire grâce au
  mode `0444`.
- **Ce que protège un secret Docker :** le mot de passe n'est ni dans Git, ni
  dans l'image, ni dans les variables d'environnement (qu'on voit dans
  `docker inspect`, dans les journaux de plantage, ou avec `/proc/<pid>/environ`),
  ni dans l'API Docker. Il est chiffré au repos dans Raft et en transit
  (mTLS entre les nœuds). Il n'est envoyé **qu'aux nœuds** qui exécutent une
  tâche qui l'utilise, et seuls ces conteneurs le voient.
- **Ce qu'il ne protège pas :** quelqu'un qui entre dans le conteneur de
  l'API lit le fichier en clair, comme l'application. Il peut ensuite se
  connecter à la base par le réseau `backend`. Il en va de même pour quiconque
  est root sur le nœud qui exécute la tâche (`docker exec`, ou lecture du
  `tmpfs` du conteneur). Le secret limite **qui** reçoit la valeur, pas ce que
  fait un processus qui l'a reçue.

## 2. Changer le mot de passe de la base

### La solution évidente

**Prédiction** : refus, puisqu'un secret est immuable ; suppression refusée
tant qu'un service l'utilise.
[sorties/etape2a-modifier-secret.txt](sorties/etape2a-modifier-secret.txt)

```text
# stack de test, secret lu depuis pw.txt ; on modifie pw.txt et on redéploie
failed to update secret secrettest_pw: … only updates to Labels are allowed
$ docker secret rm quickpoll_db_password
… secret 'quickpoll_db_password' is in use by the following services: quickpoll_postgres, quickpoll_worker, quickpoll_backup, quickpoll_api
$ printf x | docker secret create quickpoll_db_password -
… AlreadyExists desc = secret quickpoll_db_password already exists
```

### Faire coexister deux versions

On crée un **nouveau secret** (`quickpoll_db_password_v2`) et chaque service
passe de l'un à l'autre en gardant la **même cible** :

```yaml
secrets:
  db_password:
    external: true
    name: quickpoll_db_password_v2   # le nom change à chaque rotation
# dans les services, rien ne change : /run/secrets/db_password
    secrets:
      - source: db_password
        target: db_password
```

En ligne de commande : `docker service update --secret-rm quickpoll_db_password
--secret-add source=quickpoll_db_password_v2,target=db_password <service>`.

### Dans quel ordre ?

L'image PostgreSQL **ne lit `POSTGRES_PASSWORD_FILE` qu'à l'initialisation**,
quand le dossier de données est vide. Vérifié dans
`/usr/local/bin/docker-entrypoint.sh` : `docker_setup_db` (qui fixe le mot de
passe) n'est appelé que `if [ -z "$DATABASE_ALREADY_EXISTS" ]`
([sorties/etape2b-entrypoint-postgres.txt](sorties/etape2b-entrypoint-postgres.txt)).
Changer le secret de la base ne change donc **pas** le mot de passe. Il faut
un `ALTER ROLE`.

Ordre retenu :

1. créer le nouveau secret ;
2. `ALTER ROLE` dans PostgreSQL. Les connexions déjà ouvertes restent
   authentifiées : l'authentification n'a lieu qu'à la connexion ;
3. mettre à jour les **clients** (API, worker, backup) : leurs nouvelles
   connexions utilisent le nouveau mot de passe ;
4. prouver que l'ancien est refusé ;
5. mettre à jour le service **postgres** (le fichier ne servirait qu'à un futur
   `initdb`, par exemple une base recréée vide sur un autre nœud comme au TP5,
   mais il doit rester cohérent). Cela redémarre la base ;
6. supprimer l'ancien secret, maintenant inutilisé.

### Runbook

```sh
tp7/rotation.sh quickpoll_db_password quickpoll_db_password_v2
```

Le script ([rotation.sh](rotation.sh)) fait les 6 étapes. Le mot de passe
n'apparaît jamais en argument d'une commande Docker : l'`ALTER ROLE` et la
vérification tournent dans des **tâches ponctuelles** (`replicated-job`) sur
`quickpoll_backend`, qui montent les deux secrets (`/run/secrets/old`,
`/run/secrets/new`) :

```sh
# 2. ALTER ROLE, connecté avec l'ancien mot de passe
export PGPASSWORD="$(cat /run/secrets/old)"
printf "%s\n" "ALTER ROLE quickpoll PASSWORD :'pw';" \
  | psql -h postgres -U quickpoll -d quickpoll -v ON_ERROR_STOP=1 -v pw="$(cat /run/secrets/new)"
# 4. preuve
for v in old new; do PGPASSWORD="$(cat /run/secrets/$v)" psql -h postgres -U quickpoll -d quickpoll -c "select count(*) from votes"; done
```

### Mesures

**Prédiction** : 0 erreur pendant `ALTER ROLE` et la mise à jour des clients ;
quelques secondes d'erreurs au redémarrage de postgres (base absente, et l'API
plante sur les connexions coupées, défaut vu au TP5).

Sonde : `scripts/probe.sh` sur `/api/results` (une route qui interroge la
base), 10 requêtes/s. Détail :
[sorties/etape2c-rotation.log](sorties/etape2c-rotation.log),
[sorties/etape2c-probe.txt](sorties/etape2c-probe.txt).

| Phase | Heure | Erreurs |
|---|---|---|
| Secret v2 créé, `ALTER ROLE` | 15:28:07 | 0 |
| Clients API, worker, backup mis à jour | 15:28:18 → 15:29:40 | **0** |
| Preuve ancien / nouveau | 15:29:40 | — |
| Redémarrage de postgres | 15:29:43 → 15:29:53 | **60 requêtes en 502 pendant environ 10,5 s** |
| Ancien secret supprimé | 15:29:58 | — |
| **Total des votes** | avant 1982, après **1982** | |

**Preuve que l'ancien mot de passe ne fonctionne plus.** Depuis le conteneur
de la base, `psql` passe sans mot de passe : `pg_hba.conf` met en `trust` le
socket local et `127.0.0.1`. On se connecte donc **par le réseau**
(`-h postgres`), où la règle est `host all all all scram-sha-256` :

```text
old : psql: error: connection to server at "postgres" (10.0.2.8), port 5432 failed: FATAL:  password authentication failed for user "quickpoll"
new : connexion OK, 1982 votes
```

Pour supprimer la coupure de 10 s, il faudrait que l'API supporte un
redémarrage de la base (`pool.on("error")`, voir TP5), ou ne pas redémarrer
postgres pendant la rotation et lui appliquer le nouveau secret plus tard, lors
d'une maintenance.

## 3. Sortir la configuration de l'image

La configuration nginx est montée par une **config Docker** sur
`/etc/nginx/conf.d/default.conf`, sans reconstruire l'image
([sorties/etape3-config.txt](sorties/etape3-config.txt)) :

```yaml
configs:
  front_nginx:
    name: quickpoll_front_nginx_v2      # nouvelle version = nouveau nom
    file: ./configs/front-nginx-v2.conf
```

**Prédiction** : l'en-tête apparaît sans reconstruction ; une modification
sous le même nom est refusée ; `rollback` revient à la v1.

| Action | Résultat |
|---|---|
| Avant (config de l'image) | `Server: nginx/1.27.5` |
| Config v1 (`add_header X-QuickPoll-Config v1`) | `Server: nginx/1.27.5`, `X-QuickPoll-Config: v1` |
| Fichier v1 modifié, **même nom** | `failed to update config quickpoll_front_nginx_v1: … only updates to Labels are allowed` |
| Config v2 (nouveau nom ; `server_tokens off` + en-tête v2) | `Server: nginx` (version masquée), `X-QuickPoll-Config: v2` |
| `docker service rollback quickpoll_front` | retour immédiat à `quickpoll_front_nginx_v1`, `X-QuickPoll-Config: v1` |
| Redéploiement de la stack | v2 |

- **Pourquoi Docker refuse-t-il de modifier une config ?** Une config est
  **immuable** : des tâches en cours l'utilisent, et Swarm garantit que toutes
  les tâches d'une même version du service voient exactement le même contenu.
  Modifier sur place changerait le comportement de conteneurs déjà lancés,
  sans mise à jour progressive ni historique.
- **L'avantage pour le retour arrière :** l'ancienne version existe toujours
  sous son nom. `docker service rollback` remet la spec précédente, qui
  pointe vers `quickpoll_front_nginx_v1`, sans rien reconstruire ni
  retrouver. Le retour arrière est instantané et sûr.
- **Config ou secret ?** Les deux sont immuables et distribués par Raft, mais
  une **config** est stockée et affichée en clair (`docker config inspect
  --pretty` montre le contenu) et peut être montée n'importe où. Un **secret**
  est chiffré, jamais renvoyé par l'API, et monté dans un `tmpfs`.
  - Config : `nginx.conf`, `backup.sh`, un fichier de routes Traefik, des
    paramètres d'application.
  - Secret : mot de passe de la base, clé privée TLS, jeton d'API, hash
    `basicauth` du tableau de bord.

## 4. L'identité des nœuds

[sorties/etape4-ca-avant.txt](sorties/etape4-ca-avant.txt),
[sorties/etape4-ca-rotation.txt](sorties/etape4-ca-rotation.txt)

- **Qui signe ?** L'autorité de certification du Swarm (`CN=swarm-ca`), créée
  au `docker swarm init` et portée par les **managers**. Chaque nœud a un
  certificat `OU=swarm-manager` ou `OU=swarm-worker`, avec `CN` égal à son ID
  de nœud et `O` égal à l'ID du cluster. Les certificats des nœuds durent
  **90 jours** (`docker info` : `CA Configuration: Expiry Duration: 3
  months`) et sont renouvelés automatiquement. Le certificat racine dure
  20 ans (`notAfter=Nov 25 2046`).
- **Rotation de la CA** (`docker swarm ca --rotate`, avec la sonde sur
  `/api/results`). **Prédiction** : les nœuds restent connectés, l'application
  répond.

| | Avant | Après (15:32:14, 4 s) |
|---|---|---|
| Empreinte de la CA racine | `74:A6:B8:0F:…:9A:45` | `2E:2D:4D:DB:…:0A:E9` |
| Certificats des 3 nœuds | émis le 30/11 à 13:48 | **réémis** à 15:32 par la nouvelle CA |
| Nœuds | Ready | **Ready** |
| Sonde | — | **0 erreur sur 133 requêtes** |

  La rotation est progressive : Swarm crée la nouvelle CA, lui fait signer
  par l'ancienne un certificat croisé, réémet le certificat de chaque nœud,
  puis bascule la racine de confiance une fois tous les nœuds à jour. Aucune
  connexion n'est coupée.
- **Le trafic API ↔ base est-il chiffré par ces certificats ? Non.** Ils
  servent au **plan de contrôle** : mTLS entre managers (Raft) et entre les
  managers et les workers (port 2377 : ordres de tâches, distribution des
  secrets et des clés). Le **plan de données** (VXLAN des réseaux overlay,
  port 4789) n'est pas protégé par ces certificats. Entre l'API et la base, le
  trafic est chiffré ici **seulement** parce que `quickpoll_backend` a
  `encrypted: "true"` (TP6) : c'est de l'IPsec, dont les clés sont distribuées
  par le plan de contrôle. Sur un réseau overlay sans cette option, le trafic
  passerait en clair, avec ou sans certificats.

## 5. Verrouiller les managers

```sh
docker swarm update --autolock=true    # clé copiée immédiatement hors du cluster et hors de Git
```

[sorties/etape5-autolock.txt](sorties/etape5-autolock.txt). `manager-2`
(manager temporaire) est redémarré pendant que la sonde tourne.

**Prédiction** : `manager-2` revient verrouillé. Avec 2 managers, `manager`
perd la majorité Raft et refuse les commandes d'administration. L'application
continue de répondre.

```text
15:33:59  # manager-2
$ docker node ls
Error response from daemon: Swarm is encrypted and needs to be unlocked before it can be used.
$ docker info | grep Swarm:
 Swarm: locked
15:33:59  # manager (l'autre)
$ docker node ls
… The swarm does not have a leader. It's possible that too few managers are online.
$ docker service scale quickpoll_whoami=4
… The swarm does not have a leader. …
15:33:59  # application
$ curl http://quickpoll.localhost:8080/api/results → 200
15:34:19 $ docker swarm unlock     → déverrouillé, tous les nœuds Ready à 15:34:33
```

Sonde pendant tout le test : **0 erreur sur 592 requêtes**. Prédiction
confirmée : un manager verrouillé ne participe plus à Raft. Avec 2 managers,
il n'y a plus de quorum et le **plan de contrôle est arrêté** (aucun
déploiement, aucune mise à l'échelle, aucun replanification après une panne).
Les conteneurs déjà lancés continuent de servir.

**Rotation de la clé** : `docker swarm unlock-key --rotate`, puis
redémarrage de `manager-2` :

```text
$ docker swarm unlock   (ancienne clé) → swarm could not be unlocked: invalid key provided
$ docker swarm unlock   (nouvelle clé) → déverrouillé ; Swarm: active
```

Le manager temporaire a ensuite été rétrogradé (`demote`), il a quitté le Swarm
et a été supprimé. L'autolock reste activé (`Autolock Managers: true`).

- **Contre quelle attaque ?** Le **vol du disque d'un manager**, ou de sa
  sauvegarde. Sans autolock, la clé qui chiffre l'état Raft est sur le même
  disque : l'attaquant déchiffre Raft et lit **tous les secrets**, les
  configs, la clé privée de la CA, et peut se faire passer pour un manager.
  Avec l'autolock, cette clé est elle-même chiffrée par la clé de
  déverrouillage, qui n'est **pas** sur le disque.
- **Son prix, un dimanche à 3 h :** après un redémarrage (mise à jour du
  noyau, coupure électrique, plantage de Docker), le manager reste verrouillé
  tant qu'un humain ne tape pas la clé. Rien ne redémarre automatiquement : il
  faut être joignable, avoir accès à la clé (coffre de mots de passe), et
  savoir quoi faire. Si plusieurs managers redémarrent en même temps, le
  cluster n'a plus de plan de contrôle jusqu'au déverrouillage.
- **Clé perdue avec un seul manager :** l'état Raft est indéchiffrable, et il
  n'existe aucune récupération. Il faut **recréer le Swarm** :
  `docker swarm leave --force`, puis `docker swarm init`, refaire rejoindre les
  workers, et recréer étiquettes, secrets (depuis leur source, d'où l'intérêt
  de les garder ailleurs), configs, réseaux et stacks. Les volumes des nœuds
  (votes, dumps) survivent. Avec plusieurs managers, il suffit qu'un seul
  manager déverrouillé soit encore en marche pour faire tourner la clé, puis
  retirer et réintégrer le manager bloqué.

## 6. Durcir les services

Un réglage à la fois, avec `docker service update`, en attendant la fin de
chaque mise à jour, puis vérification. Détail : `sorties/etape6-*.txt`.

### API

| Réglage | Prédiction | Résultat |
|---|---|---|
| état initial | — | déjà non root (`USER node` dans l'image), `CapEff=0`, `CapBnd=a80425fb` (14 capacités par défaut) |
| `--user 1000:1000` | aucun changement | ✅ `3/3`, `/api/results` 200 |
| `--read-only` | fonctionne, rien n'est écrit sur disque | ✅ racine `ro`, `touch /tmp/…` → `Read-only file system`, 0 erreur dans le journal |
| `--cap-drop ALL` | fonctionne (port 3000 non privilégié) | ✅ `CapBnd=0`, résultats et votes fonctionnels |

À noter : le `test -w` de busybox disait `/tmp` « inscriptible » alors que la
racine était en lecture seule. Il ne regarde que les droits. Une vraie
écriture (`touch`) a montré le contraire. Seul `/dev/shm` (tmpfs de 64 Mo,
`noexec`) reste inscriptible.

L'API n'a **besoin d'aucun dossier en écriture**.

### Front (nginx)

Initialement, le maître nginx tourne en **root** avec 14 capacités ; seuls ses
workers tournent en `nginx`.

| Réglage | Prédiction | Résultat |
|---|---|---|
| `--user 101:101` | casse (`Permission denied`) | ❌ `[emerg] mkdir() "/var/cache/nginx/client_temp" failed (13: Permission denied)` |
| `--read-only` | casse | ❌ `[emerg] mkdir() "/var/cache/nginx/client_temp" failed (30: Read-only file system)` ; retour arrière automatique, **0 erreur** (sonde, 82 requêtes) |
| `--read-only` + `tmpfs` sur `/var/cache/nginx` et `/run` | fonctionne | ✅ tout est en lecture seule sauf ces deux dossiers ; **0 erreur** (358 requêtes) |
| `--cap-drop ALL` | casse (`chown`, `setuid`, port 80) | ❌ `[emerg] chown("/var/cache/nginx/client_temp", 101) failed (1: Operation not permitted)` ; retour arrière automatique, **0 erreur** (134 requêtes) |
| `--cap-drop ALL` + `--cap-add CHOWN,SETUID,SETGID,NET_BIND_SERVICE` | fonctionne | ✅ maître `CapBnd=4c1` (4 capacités au lieu de 14), workers `CapEff=0` ; **0 erreur** (360 requêtes) |

**Réponses :**

- **Le service qui casse : le front.** L'image officielle `nginx` démarre son
  maître en root. Il crée et donne à `nginx` les dossiers temporaires
  (`CHOWN`), lance ses workers sous l'utilisateur `nginx` (`SETUID`, `SETGID`),
  et écoute sur le port 80 (`NET_BIND_SERVICE`).
- **Dossiers réellement nécessaires en écriture :** `/var/cache/nginx`
  (`client_temp`, `proxy_temp`…) et `/run` (`nginx.pid` ; `/var/run` pointe
  vers `/run`). Ils sont montés en `tmpfs`.
- **Ce qui a été abandonné :** le front reste **root** (avec 4 capacités et
  une racine en lecture seule). Le passer en non-root demande une autre image
  (`nginxinc/nginx-unprivileged`), qui écoute sur 8080. Il faudrait alors
  changer `listen`, l'étiquette Traefik `loadbalancer.server.port` et la
  config.

**Une leçon de mise à jour (incident réel).** Le premier test (`--user`) a mis
**les deux répliques** du front en panne (`0/2`, site en 502, rétabli par
`rollback` en 8 s). La réplique 2 a été mise à jour à 15:54:44 et a planté à
15:54:48, mais la réplique 1 avait déjà été lancée à 15:54:47. La fenêtre
`monitor` (5 s) surveille les pannes **en parallèle** : elle ne bloque pas la
tâche suivante, et avec `delay: 0`, Swarm passe à la réplique suivante dès que
la précédente est `Running`. Correctif, gardé dans `stack.yml` :
`update_config: {delay: 10s, monitor: 10s, failure_action: rollback}`. Tous
les tests qui ont échoué ensuite n'ont touché qu'une réplique, avec retour
arrière automatique et 0 erreur.

### Ce que `docker stack deploy` applique vraiment

Les réglages ont été reportés dans [stack.yml](stack.yml) et déployés
([sorties/etape6-stack-deploy.txt](sorties/etape6-stack-deploy.txt)) :

```text
$ docker stack deploy -c stack.yml quickpoll
Ignoring unsupported options: security_opt
…
front : read_only=true cap_drop=[ALL] cap_add=[CAP_CHOWN CAP_NET_BIND_SERVICE CAP_SETGID CAP_SETUID] mounts=tmpfs:/var/cache/nginx tmpfs:/run privileges={…"NoNewPrivileges":false}
api   : user="1000:1000" read_only=true cap_drop=[ALL] … "NoNewPrivileges":false
```

| Option Compose | Prise en compte par `stack deploy` ? |
|---|---|
| `user` | ✅ |
| `read_only` | ✅ |
| `cap_drop` / `cap_add` | ✅ |
| `volumes` de type `tmpfs` | ✅ |
| `security_opt` (`no-new-privileges`) | ❌ **ignoré**, avec un simple avertissement : le service garde `NoNewPrivileges: false` |

Il faut donc **lire la sortie** de `stack deploy` et vérifier la spec réelle
avec `docker service inspect` : un réglage de sécurité peut être absent sans
erreur.

**Autre piège rencontré** : à chaque `stack deploy`, Docker réinterroge le
registry pour connaître le digest des images. Pour `postgres:16-alpine`, la
réponse du Docker Hub (limite de téléchargement) arrivait ou non. L'image du
service passait de `…@sha256:…` à `postgres:16-alpine`, et Swarm
**redémarrait la base** à chaque déploiement. Les images PostgreSQL sont
maintenant **épinglées par digest** dans `stack.yml`. Au déploiement suivant,
la base n'a pas redémarré.

## 7. Scanner les images

Trivy 0.58.1 (`ghcr.io/aquasecurity/trivy`), sévérités HIGH et CRITICAL. Le
scan a été lancé sur la machine hôte, à partir des images exportées du
cluster : sur le manager, la base de vulnérabilités de Trivy saturait le
`tmpfs` de 1,9 Go (`no space left on device`, nettoyé immédiatement).

| Image | Base | HIGH + CRITICAL | Avec correctif | Où |
|---|---|---|---|---|
| `quickpoll-api:v2` | node 22, Alpine 3.24.4 | **10** (10 HIGH) | **10** | paquets **de npm lui-même** : `brace-expansion` (5), `pacote` (2), `ip-address`, `picomatch`, `sigstore`. Aucun dans les dépendances de QuickPoll (`npm ls` dans `/app` : rien) |
| `quickpoll-front:v1` | nginx 1.27, Alpine 3.21.3 (2025) | **77** (74 HIGH, 3 CRITICAL) | **77** | paquets Alpine : `libexpat` (13), `libxml2` (13), `libcrypto3` / `libssl3` (9+9), `libpng`, `curl`, `pcre2`… |

**Correctifs** (dans `app/`), reconstruits en `api:v2.1` et `front:v1.5` :

- **API** : `npm` et `corepack` ne servent qu'à `npm install`. Ils sont
  supprimés de l'image finale (`rm -rf /usr/local/lib/node_modules/npm …` dans
  le même `RUN`) : moins de code embarqué, moins de surface d'attaque.
- **Front** : `RUN apk upgrade --no-cache` applique les correctifs Alpine. La
  vraie solution serait de passer à une branche nginx maintenue :
  `nginx:1.27` ne reçoit plus de mises à jour.

| Image | HIGH + CRITICAL | MEDIUM / LOW |
|---|---|---|
| `quickpoll-api:v2.1` | **0** | 7 / 4 (toutes avec correctif) |
| `quickpoll-front:v1.5` | **0** | 0 |

Déploiement des images corrigées (`docker service update --image`) :
**0 erreur sur 831 requêtes** ; le durcissement de l'étape 6 est conservé.
Voir [sorties/etape7-*](sorties/).

**Une vulnérabilité sans correctif : que décider, et où l'écrire ?** Aucune
dans nos images aujourd'hui. Notre démarche serait :

1. **Évaluer** l'exposition réelle : le paquet est-il utilisé à l'exécution,
   la fonction vulnérable est-elle atteignable ? Par exemple, la faille de
   `pacote` n'est atteignable que si l'on exécute npm, et nous l'avons retiré.
2. **Réduire** l'impact en attendant : durcissement (lecture seule, aucune
   capacité, non root), isolement réseau (TP6), retrait du paquet s'il est
   inutile.
3. **Accepter le risque par écrit** : une entrée dans `.trivyignore` à la
   racine du projet, avec l'identifiant, la justification, le nom de la
   personne qui décide et une **date d'expiration** (Trivy accepte
   `exp:AAAA-MM-JJ`). Le scan échoue de nouveau à cette date, ce qui oblige à
   réévaluer. La même décision est notée dans le README (ou un registre des
   risques).
4. **Rescanner régulièrement** : un correctif peut sortir à tout moment.

## Vérification finale

[sorties/verification-finale.txt](sorties/verification-finale.txt)

| Critère | Résultat |
|---|---|
| Mot de passe absent de Git, des variables d'environnement et de ce que Docker affiche | ✅ absent partout (fichiers, historique, `env`, `service inspect`) |
| Ancien mot de passe refusé, total des votes inchangé | ✅ `password authentication failed` ; 1982 avant et après la rotation (1983 à la fin : un vote de test à l'étape 6) |
| Manager verrouillé après redémarrage, puis tous les nœuds `Ready` | ✅ `Swarm: locked`, puis `manager`, `worker-01`, `worker-02` Ready ; `Autolock Managers: true` |
| API non root, en lecture seule et sans capacité | ✅ `uid=1000`, racine `ro`, `CapBnd=0` |
| Aucun secret ni clé dans le dépôt | ✅ mot de passe et clé d'autolock : absents |

## Mesures avant / après

| Mesure | Avant | Après |
|---|---|---|
| Mot de passe de la base | `quickpoll_db_password` | `quickpoll_db_password_v2` ; l'ancien est refusé et son secret supprimé |
| Coupure pendant la rotation | — | 0 s pour les clients ; 10,5 s au redémarrage de postgres |
| CA du Swarm | `74:A6:…` | `2E:2D:…`, 0 erreur pendant la rotation |
| Autolock | désactivé | activé, clé tournée, hors dépôt |
| API : utilisateur / racine / capacités | node / rw / 14 dans `CapBnd` | node / **ro** / **0** |
| Front : utilisateur / racine / capacités | root / rw / 14 | root / **ro** (+2 tmpfs) / **4** |
| nginx : en-tête `Server` | `nginx/1.27.5` | `nginx` (version masquée) |
| Vulnérabilités HIGH+CRITICAL de l'API | 10 | **0** |
| Vulnérabilités HIGH+CRITICAL du front | 77 | **0** |

## À l'oral

1. **« Je supprime l'ancien secret juste après avoir créé le nouveau. »**
   Docker refuse tant qu'un service le référence (`secret … is in use by the
   following services`). Et s'il n'est plus référencé alors que la base
   utilise encore l'ancien mot de passe (pas d'`ALTER ROLE`), les nouvelles
   connexions échouent. Surtout, un `docker service rollback` vers la version
   précédente échouerait : elle pointe vers un secret qui n'existe plus. On ne
   supprime l'ancien secret qu'**après** avoir vérifié que plus aucun service
   ne l'utilise et que le retour arrière n'est plus nécessaire.
2. **Erreur d'authentification après la rotation, deux premières
   vérifications :**
   - le conteneur lit-il le bon secret ? `docker service inspect` → la tâche
     en cours utilise-t-elle `SecretName: …_v2` ? `docker service ps` → les
     tâches ont-elles bien été remplacées ?
   - la base a-t-elle le nouveau mot de passe ? Test **par le réseau**
     (`psql -h postgres`, pas en local où tout est en `trust`) avec le nouveau
     secret, comme le job `rot-check`. Si ça échoue, l'`ALTER ROLE` n'a pas été
     appliqué (ou l'a été sur une autre base, par exemple une base recréée
     vide).
3. **Vol du disque d'un manager.** Sans autolock : l'état Raft est chiffré,
   mais sa clé est sur le même disque. L'attaquant lit tous les secrets (mot
   de passe de la base…), les configs, la clé de la CA, et peut rejoindre le
   cluster en se faisant passer pour un manager. Avec autolock : la clé Raft
   est chiffrée par la clé de déverrouillage, absente du disque, donc Raft est
   illisible. Dans les deux cas, ce qui n'est pas dans Raft reste lisible : les
   volumes locaux (`pgdata`, dumps de `backups` s'ils sont sur ce nœud), les
   images, les journaux.
4. **Réglage auquel j'ai renoncé :**
   - le **front en non-root**, car l'image `nginx` officielle doit démarrer en
     root pour `chown` ses dossiers, changer d'utilisateur et écouter sur le
     port 80. Je l'ai remplacé par une racine en lecture seule et 4 capacités
     au lieu de 14 ;
   - **`no-new-privileges`**, non pris en charge par `docker stack deploy`
     (ignoré avec un simple avertissement).
