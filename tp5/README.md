# TP5 — Données, sauvegardes et perte du nœud de la base

## Contexte du cluster

| Nœud | Conteneur (lab) | Label | Rôle TP5 |
|---|---|---|---|
| `manager` | `swarm-tp-manager-1` | `backup=true` | manager + sauvegardes (`quickpoll_backup`) |
| `worker-01` | `swarm-tp-worker-01-1` | `db=true` | PostgreSQL (`quickpoll_postgres`) |
| `worker-02` | `swarm-tp-worker-02-1` | — | nœud libre (cible des bascules) |

Dans cette stack, la base s'appelle `postgres` (et non `db`), le réseau interne
`backend` (et non `back`), et le secret Swarm `quickpoll_db_password` est monté
sous le nom `db_password`. Les commandes ci-dessous sont adaptées en
conséquence. Les commandes `docker service …` / `docker node …` se lancent sur
le manager (`docker exec swarm-tp-manager-1 …` dans le lab).

Toutes les heures sont en **UTC** (heure des logs du cluster). Les captures
prises dans le terminal du Mac (`hammer.sh`, `panne.log`) sont en heure
locale, soit UTC+1.

## Où vivent les données

| Donnée | Volume Swarm | Nœud | Remarque |
|---|---|---|---|
| Votes (PostgreSQL) | `quickpoll_pgdata` | `worker-01` (label `db=true`) | volume **local**, driver `local` |
| Sauvegardes `pg_dump` | `quickpoll_backups` | `manager` (label `backup=true`) | 10 derniers dumps conservés |
| File de votes en attente | aucun (mémoire Redis) | nœud de `quickpoll_redis` | perdue si Redis redémarre |

Un volume `local` n'existe que sur le nœud où une tâche l'a utilisé : Swarm le
crée à la volée au démarrage de la tâche, sur ce nœud-là, et ne le réplique
jamais.

## Fichiers

- [stack.yml](stack.yml) : stack complète avec le service `backup`
  (config `backup_script`, secret, volume `backups`, contrainte
  `node.labels.backup == true`, `INTERVAL=60`, `KEEP=10`).
- [backup.sh](backup.sh) : boucle `pg_dump -Fc` → `.tmp` → `mv`, rotation à
  `KEEP` fichiers.
- [bascule.sh](bascule.sh) : procédure de l'étape 5, automatisée et
  chronométrée (`tp5/bascule.sh <source> <cible>`).
- [mesures/](mesures/) : journaux horodatés des bascules et de `hammer.sh`.
- [../scripts/hammer.sh](../scripts/hammer.sh) : envoie des votes en boucle
  (`POST /api/vote`) et affiche le code HTTP de chaque requête.

Déploiement :

```sh
docker node update --label-add db=true worker-01
docker node update --label-add backup=true manager
docker stack deploy -c tp5/stack.yml quickpoll
```

## Runbook — sauvegarder et restaurer la base

### Vérifier que les sauvegardes tournent

```sh
docker service logs --tail 5 quickpoll_backup
docker exec swarm-tp-manager-1 ls -lt /var/lib/docker/volumes/quickpoll_backups/_data
docker exec swarm-tp-manager-1 sh -c 'docker exec $(docker ps -qf name=quickpoll_backup) sh -c "pg_restore --list \$(ls -1t /backups/*.dump | head -1) | head"'
```

### Sauvegarde à la demande (tâche ponctuelle)

```sh
docker service create --name dump-now --mode replicated-job \
  --network quickpoll_backend \
  --secret source=quickpoll_db_password,target=db_password \
  --constraint 'node.labels.backup == true' \
  --mount type=volume,source=quickpoll_backups,target=/backups \
  postgres:17-alpine sh -c '
    export PGPASSWORD="$(cat /run/secrets/db_password)"
    f=/backups/quickpoll-$(date +%Y%m%d-%H%M%S)-manual.dump
    pg_dump -h postgres -U quickpoll -d quickpoll -Fc -f "$f.tmp" && mv "$f.tmp" "$f" && echo "saved $f"'
docker service logs dump-now     # attendre "saved …", noter le nom du fichier
docker service rm dump-now
```

### Restaurer une sauvegarde

Sans `--env F=…`, le job restaure le dump le plus récent. Pendant une bascule
ou une panne, il faut **toujours nommer le dump** et mettre
`quickpoll_backup` à 0 : sinon, la sauvegarde automatique peut sauvegarder la
nouvelle base vide, et ce dump vide deviendrait « le plus récent ». C'est
arrivé à l'étape 2 : le dump de 14:05 (3070 octets, voir la
[capture 10](captures/10-backup-rotation.png)) est celui de la base vide.

```sh
docker exec swarm-tp-manager-1 ls -lt /var/lib/docker/volumes/quickpoll_backups/_data | head
docker service create --name restore --mode replicated-job \
  --network quickpoll_backend \
  --secret source=quickpoll_db_password,target=db_password \
  --constraint 'node.labels.backup == true' \
  --mount type=volume,source=quickpoll_backups,target=/backups \
  --env F=/backups/quickpoll-AAAAMMJJ-HHMMSS.dump \
  postgres:17-alpine sh -c '
    export PGPASSWORD="$(cat /run/secrets/db_password)"
    f="${F:-$(ls -1t /backups/*.dump | head -1)}"
    echo "restoring $f"
    pg_restore -h postgres -U quickpoll -d quickpoll --clean --if-exists "$f"
    rc=$?
    test "$rc" -eq 0 -o "$rc" -eq 1'
docker service ls --filter name=restore     # attendre "0/1 (1/1 completed)"
docker service logs restore
docker service rm restore
curl -s http://127.0.0.1:8080/api/results
```

Le code retour `1` est accepté parce que la base tourne en PostgreSQL 16
alors que `pg_dump`/`pg_restore` sont en version 17 : `pg_restore` signale le
paramètre `transaction_timeout`, inconnu du serveur 16, mais restaure bien les
tables. La base n'a pas été passée en `postgres:17-alpine` : le volume
`quickpoll_pgdata` contient des fichiers au format 16, et un serveur 17
refuserait de démarrer dessus. Pour migrer, il faudrait faire un dump, repartir
d'un volume vide en 17, puis restaurer.

## Réponses aux questions

### 1. Où sont les données ?

```sh
for n in manager-1 worker-01-1 worker-02-1; do
  echo "== $n"; docker exec swarm-tp-$n docker volume ls --filter name=quickpoll
done
docker exec swarm-tp-worker-01-1 docker volume inspect quickpoll_pgdata --format '{{.Mountpoint}}'
docker exec swarm-tp-worker-01-1 ls /var/lib/docker/volumes/quickpoll_pgdata/_data
```

- `quickpoll_pgdata` n'existe que sur `worker-01`, `quickpoll_backups` que sur
  `manager`, et `worker-02` n'a aucun volume. Un volume `local` est créé à la
  demande sur le nœud qui exécute la tâche qui le monte ; les autres nœuds n'en
  ont jamais eu besoin.
- `Mountpoint` vaut `/var/lib/docker/volumes/quickpoll_pgdata/_data`. Il
  contient le répertoire de données PostgreSQL (`PGDATA`) : `PG_VERSION`,
  `base/` (les fichiers des tables), `global/`, `pg_wal/` (journal des
  transactions), `pg_xact/`, `pg_hba.conf`, `postgresql.conf`…

![Volumes par nœud et contenu du Mountpoint](captures/05-volumes-et-mountpoint.png)

### 2. Le déménagement raté

```sh
curl -s http://127.0.0.1:8080/api/results
docker node update --label-rm db worker-01
docker node update --label-add db=true worker-02
docker service ps quickpoll_postgres
```

- La tâche sur `worker-01` ne respecte plus la contrainte : Swarm la rejette
  (`Shutdown`, erreur `assigned node no longer meets constraints`) et en crée
  une nouvelle, `Running` sur `worker-02`.
- QuickPoll affiche **0 vote** (`"results":[]`). Sur `worker-02`, Swarm a créé
  un **nouveau** volume `quickpoll_pgdata`, vide, et PostgreSQL s'y est
  initialisé. La table existe tout de même : à l'arrêt de l'ancienne base, les
  API ont très probablement planté (défaut décrit à l'étape 5) puis redémarré,
  et leur `init()` a recréé une table `votes` vide.
- Une fois l'étiquette remise sur `worker-01`, les votes **reviennent** :
  l'ancien volume n'a jamais été supprimé, et la nouvelle tâche le réutilise.
  On le voit dans la taille des dumps de la capture 10 : 3460 octets avant,
  **3070** à 14:05 (base vide sur `worker-02`), puis de nouveau **3460** à
  14:07 (retour sur `worker-01` avec les mêmes données). Les dumps de 14:04 et
  14:06 manquent dans les logs (capture 09) : ils ont échoué pendant que la
  base changeait de nœud.
- Les votes envoyés pendant le séjour sur `worker-02` restent dans le volume
  de `worker-02` : les deux volumes ont divergé, et aucun ne contient tout.

| Bascule de l'étiquette | Base vide sur `worker-02`, puis retour planifié sur `worker-01` |
|---|---|
| ![service ps](captures/07-rate-service-ps.png) | ![base vide](captures/08-rate-retour.png) |

### 3. Le service de sauvegarde

- **Pourquoi `.tmp` puis `mv` ?** Un `pg_dump` prend du temps. Si le conteneur
  meurt pendant l'écriture, il reste un fichier tronqué. En écrivant d'abord
  dans `.tmp`, les fichiers `*.dump` sont toujours complets, car `mv` sur le
  même système de fichiers est atomique. La restauration (`ls *.dump | head -1`)
  et la rotation ne voient donc jamais de dump partiel.
- **Pourquoi un autre nœud ?** Les volumes sont locaux. Si la base et les dumps
  sont sur le même nœud, la perte de ce nœud emporte à la fois les données et
  leurs sauvegardes. L'étape 6 le confirme : `worker-02` perdu, les dumps
  étaient intacts sur `manager`.
- Vérifié : une ligne `saved` par minute, exactement **10** fichiers conservés,
  et un dump lisible par `pg_restore --list` (format CUSTOM, base 16.16).

![Logs du service backup](captures/09-backup-logs.png)
![Rotation à 10 fichiers](captures/10-backup-rotation.png)
![Contenu du dernier dump](captures/11-pg-restore-list.png)

### 4. Une restauration

- Avant restauration : **11 votes** (kubernetes 4, nomad 2, swarm 5).
- Dump restauré : `quickpoll-20261104-160937.dump`.
- Après restauration : **6 votes** (kubernetes 2, nomad 1, swarm 3).
- Perdus : **5 votes**, ceux émis après le dump de 16:09:37.
- **RPO** : au pire 60 s (intervalle), plus la durée du `pg_dump`. Tout vote
  reçu après le dernier dump terminé est perdu.
- `docker service ls` affiche, pour un `replicated-job`, `0/1 (1/1 completed)` :
  aucune tâche ne tourne, et une tâche s'est terminée avec succès. Avec un
  service `replicated` classique, Swarm considère la sortie du conteneur comme
  une panne et le relance sans fin : la base serait restaurée en boucle,
  écrasant à chaque fois les nouveaux votes avec l'ancien dump.

| Avant | Après | Job |
|---|---|---|
| ![avant](captures/01-votes-avant-restauration.png) | ![après](captures/03-votes-apres-restauration.png) | ![job](captures/04-restore-job-completed.png) |

### 5. Le déménagement réussi

**Comment éviter qu'un vote arrive entre la sauvegarde et la bascule ?** Dans
QuickPoll, l'API n'écrit pas dans la base pour voter : elle pousse le vote
dans Redis (`LPUSH votes`) et c'est le worker qui l'insère. Avec le worker à 0
pendant toute la bascule, plus rien n'est écrit dans la base après le dump,
mais les votes restent **acceptés** (202) : ils attendent dans Redis et sont
insérés quand le worker revient. Couper l'API (`scale quickpoll_api=0`)
marcherait aussi, mais refuserait tous les votes.

Procédure (écrite avant d'être jouée, puis automatisée dans
[bascule.sh](bascule.sh)) :

1. `docker service scale quickpoll_worker=0 quickpoll_backup=0` (T0) ;
2. sauvegarde à la demande `dump-now` vers un fichier **nommé** ;
3. `--label-rm db <source>` puis `--label-add db=true <cible>` ;
4. attendre que `pg_isready` réponde sur la nouvelle base ;
5. job `restore` avec `F=<le fichier du point 2>`, puis vérifier que le nombre
   de votes en base est égal au total figé au point 1 ;
6. `docker service scale quickpoll_worker=1 quickpoll_backup=1`, attendre que
   la file Redis soit vide (T1).

**Mesures** (`hammer.sh` envoie environ 4 votes/s pendant toute l'opération,
journaux complets dans [mesures/](mesures/)) :

| | `worker-01` → `worker-02` | `worker-02` → `worker-01` |
|---|---|---|
| T0 (worker à 0) | 15:08:02 | 15:08:48 |
| Dump terminé | 15:08:11 | 15:08:57 |
| Nouvelle base saine | 15:08:19 | 15:09:04 |
| Restauration vérifiée | 15:08:22 (1795 = 1795) | 15:09:08 (1933 = 1933) |
| Votes en attente dans Redis | 70 | 37 |
| T1 (file vidée) | 15:08:24 | 15:09:10 |
| **Durée T1 − T0** | **22 s** | **22 s** |
| Votes acceptés par `hammer.sh` | 139 (`ko=0`) | 86 (`ko=5`) |
| Total avant + acceptés = total final | 1756 + 139 = **1895** ✅ | 1895 + 86 = **1981** ✅ |
| **Votes perdus** | **0** | **0** |
| **Votes refusés** | **0 s** de refus | **≈ 12 s** de refus (5 votes en 502) |

Les 5 refus du retour ne viennent pas de la procédure, mais d'un défaut de
l'API : quand l'ancienne base s'arrête, PostgreSQL coupe les connexions
inactives (`terminating connection due to administrator command`). Le `Pool`
de `pg` émet alors un événement `error` que l'API n'écoute pas
(`Unhandled 'error' event`) : le processus plante et Swarm le redémarre.
Pendant ce temps, le front renvoie 502. Ajouter `pool.on("error", …)` dans
`app/api/server.js` supprimerait ces refus. Le vote n'est pas perdu
silencieusement : le client reçoit une erreur.

**Première tentative, ratée** (captures 12 à 15) : faite à la main, elle a
perdu tous les votes antérieurs à la bascule. En base, les 669 votes restants
ont tous un `created_at` entre 14:23:24 et 14:23:46 : ce sont uniquement les
votes vidés de la file Redis par le worker. La restauration n'avait donc pas
remis le contenu du dump `142145-manual` (`F=` incorrect ou worker relancé
trop tôt), et le dump a depuis été supprimé par la rotation. D'où la
vérification ajoutée au point 5 : on compare le nombre de votes restaurés au
total figé, et on ne relance pas le worker en cas d'écart.

| Dump manuel | Base sur `worker-02` | `hammer.sh` | Total après |
|---|---|---|---|
| ![dump](captures/12-bascule-dump.png) | ![ps](captures/13-bascule-service-ps.png) | ![hammer](captures/14-bascule-hammer.png) | ![votes](captures/15-bascule-votes.png) |

### 6. La panne du nœud de la base

```sh
COUNT=0 ./scripts/hammer.sh http://127.0.0.1:8080
while :; do printf '%s %s\n' "$(date +%T)" "$(curl -s -m 2 -w ' %{http_code}' http://127.0.0.1:8080/api/results)"; sleep 1; done | tee panne.log
docker stop swarm-tp-worker-02-1
docker service scale quickpoll_backup=0 quickpoll_worker=0   # protéger les bons dumps
docker service ps quickpoll_postgres
docker node update --label-rm db worker-02
docker node update --label-add db=true worker-01
# attendre la base sur worker-01, puis restaurer le dernier BON dump (F=…)
docker service update --force quickpoll_api
docker service scale quickpoll_worker=1 quickpoll_backup=1
```

- **`docker service ps` après une minute** : `worker-02` est `Down`.
  L'ancienne tâche reste affichée `Running` (le manager n'a plus de nouvelles
  du nœud), puis passe `Orphaned`. Aucune nouvelle base ne démarre : le seul
  nœud `db=true` est éteint, et Swarm ne contourne pas une contrainte de
  placement. Même s'il le faisait, il ne saurait pas déplacer le volume local.
- **`/api/health`, `/api/version` et `/api/results` répondent tous `502`** :
  le site est **entièrement** en panne. On aurait pu s'attendre à ce que
  `/api/version`, qui ne touche pas la base, continue de répondre. Mais toutes
  les API ont planté : connexions coupées (défaut décrit à l'étape 5),
  `init()` impossible au redémarrage sans base, et **Redis**, qui tournait aussi
  sur `worker-02`, perdu.

| Nœud perdu | API en panne |
|---|---|
| ![node ls](captures/16-panne-service-ps.png) | ![502](captures/17-panne-api.png) |

**Remise en marche sans `worker-02`** : étiquette `db=true` sur `worker-01`,
restauration de `quickpoll-20261130-144130.dump` (le dernier dump avant la
panne), relance des API.

![Restauration](captures/18-panne-restore.png)

**Mesures** ([`mesures/panne.log`](mesures/panne.log), sonde d'une requête par seconde sur `/api/results`) :

| Mesure | Valeur |
|---|---|
| Dernier dump avant la panne | 14:41:30 |
| Dernier `200` avant la panne | 14:41:47, **809 votes** (270 + 269 + 270) |
| Début de la panne (premier `502`) | 14:41:48 |
| Retour (premier `200`) | 14:58:30, **739 votes** (246 + 246 + 247) |
| **RTO mesuré** | **16 min 42 s** |
| **RPO mesuré** | **70 votes perdus**, soit **18 s** de données (14:41:30 → 14:41:48), plus la file Redis |

![Sonde : 200 → 502 → 200](captures/19-panne-retour-200.png)

Les 70 votes perdus sont ceux insérés entre le dernier dump et la panne.
S'y ajoutent les votes en attente dans Redis au moment de la panne : Redis
tournait sur `worker-02`, n'a ni volume ni sauvegarde, et est reparti vide sur
`manager`. Leur nombre n'est pas mesurable après coup.

**Pourquoi un RTO aussi long ?** La procédure elle-même prend une
vingtaine de secondes (voir l'étape 5). Le reste vient d'incidents réels pendant la
reprise :

- les tâches replanifiées (`restore`, `redis`) ont échoué avec
  `No such image` : le Docker Hub refusait les téléchargements
  (`toomanyrequests`, limite pour les clients non authentifiés), et les nœuds
  du lab n'avaient plus les images en cache. Contournement : image retaguée
  localement pour `postgres:17-alpine`, et pour Redis, image récupérée via
  `mirror.gcr.io` puis poussée dans le registry privé
  (`127.0.0.1:5000/redis:7-alpine`) ;
- les API avaient épuisé leurs 10 tentatives de redémarrage
  (`max_attempts: 10`) pendant l'absence de la base. Il a fallu un
  `docker service update --force quickpoll_api`. Une première tentative,
  lancée avant la fin de la restauration, a même été annulée automatiquement
  (`rollback_completed`).

**Leçons** :

- toutes les images nécessaires à une reprise doivent être disponibles dans un
  registry interne, sinon le RTO dépend du Docker Hub ;
- il faut contraindre Redis sur un autre nœud que la base, ou lui donner un
  volume, pour qu'une seule panne n'emporte pas deux composants ;
- l'API doit tolérer une coupure de la base sans planter ;
- pendant la reprise, il faut mettre `quickpoll_backup` à 0 et restaurer un
  dump **nommé** ; sinon, des dumps de la base vide remplacent peu à peu les
  bons dumps (rotation à 10).

**Retour de `worker-02`** : sur une vraie VM, le disque survit, et l'ancien
volume `quickpoll_pgdata` serait toujours là, avec des données périmées. Si
l'étiquette `db=true` était encore sur `worker-02`, la base pourrait y être
replanifiée et repartir sur ces vieilles données, effaçant de fait tous les
votes reçus depuis. Nettoyage :

```sh
docker node update --label-rm db worker-02
docker exec swarm-tp-worker-02-1 docker volume rm quickpoll_pgdata
```

Dans ce lab, les nœuds sont des conteneurs `docker:dind` dont
`/var/lib/docker` est un `tmpfs`, donc stocké en mémoire. `docker stop` efface
tout l'état Docker du nœud : `worker-02` est revenu **sans volume** et sans
appartenance au Swarm (capture 20). Il a fallu supprimer l'ancienne entrée et
le rattacher :

```sh
docker node rm worker-02
docker exec swarm-tp-worker-02-1 docker swarm join --token "$(docker swarm join-token -q worker)" 172.20.0.2:2377
```

![worker-02 revenu vide](captures/20-worker02-ancien-volume.png)

### 7. Deux bases ?

Avec `replicas: 2` et `db=true` sur deux nœuds, Swarm lancerait deux
PostgreSQL **indépendants**, chacun sur son propre volume local, derrière le
même nom DNS `postgres` (VIP en round-robin). Les inserts du worker et les
lectures de l'API seraient répartis au hasard entre les deux. Les résultats
seraient incohérents d'une requête à l'autre et chaque base n'aurait qu'une
partie des votes. Swarm ne fait aucune réplication des données.

La bonne solution : de la réplication au niveau de PostgreSQL. On garde un
primaire et un ou plusieurs réplicas en streaming replication, avec une
bascule automatique (Patroni + etcd, ou repmgr) et un point d'accès qui suit
le primaire (HAProxy / PgBouncer). Autre option : un service managé (RDS,
Cloud SQL…). Les sauvegardes restent nécessaires en plus (une suppression
accidentelle est répliquée).

## État final

```text
manager map[backup:true]
worker-01 map[db:true]
worker-02 map[]
```

![État final](captures/21-etat-final.png)

Note : le service Redis utilise maintenant `127.0.0.1:5000/redis:7-alpine`,
l'image poussée dans le registry privé pendant l'incident de l'étape 6, alors
que [stack.yml](stack.yml) indique encore `redis:7-alpine`. Un nouveau
`docker stack deploy` le ramènerait sur l'image du Docker Hub.
