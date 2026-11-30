# TP5 — Données, sauvegardes et perte du nœud de la base

> Les champs marqués **⏱ À MESURER** doivent être remplis à partir d'une
> manipulation réelle sur le cluster (le sujet exige des valeurs mesurées,
> pas estimées).

## Contexte du cluster

| Nœud | Conteneur (lab) | Label | Rôle TP5 |
|---|---|---|---|
| `manager` | `swarm-tp-manager-1` | — | manager |
| `worker-01` | `swarm-tp-worker-01-1` | `db=true` | PostgreSQL (`quickpoll_postgres`) |
| `worker-02` | `swarm-tp-worker-02-1` | `backup=true` | sauvegardes (`quickpoll_backup`) |

Dans cette stack, la base s'appelle `postgres` (et non `db`), le réseau interne
`backend` (et non `back`), et le secret Swarm `quickpoll_db_password` est monté
sous le nom `db_password`. Les commandes ci-dessous sont adaptées en
conséquence. Les commandes `docker service …` / `docker node …` se lancent sur
le manager (`docker exec swarm-tp-manager-1 …` dans le lab).

## Où vivent les données

| Donnée | Volume Swarm | Nœud | Remarque |
|---|---|---|---|
| Votes (PostgreSQL) | `quickpoll_pgdata` | `worker-01` (label `db=true`) | volume **local**, driver `local` |
| Sauvegardes `pg_dump` | `quickpoll_backups` | `worker-02` (label `backup=true`) | 10 derniers dumps conservés |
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
- [../scripts/hammer.sh](../scripts/hammer.sh) : envoie des votes en boucle
  (`POST /api/vote`) et affiche le code HTTP de chaque requête.

Déploiement :

```sh
docker node update --label-add backup=true worker-02
docker stack deploy -c tp5/stack.yml quickpoll
```

## Runbook — sauvegarder et restaurer la base

### Vérifier que les sauvegardes tournent

```sh
docker service logs --tail 5 quickpoll_backup
# sur le nœud backup (worker-02) :
docker exec "$(docker ps -qf name=quickpoll_backup)" ls -l /backups
docker exec "$(docker ps -qf name=quickpoll_backup)" sh -c \
  'pg_restore --list "$(ls -1t /backups/*.dump | head -1)" | head'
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
docker service logs dump-now     # attendre "saved …"
docker service rm dump-now
```

### Restaurer la dernière sauvegarde

```sh
docker service create --name restore --mode replicated-job \
  --network quickpoll_backend \
  --secret source=quickpoll_db_password,target=db_password \
  --constraint 'node.labels.backup == true' \
  --mount type=volume,source=quickpoll_backups,target=/backups \
  postgres:17-alpine sh -c '
    export PGPASSWORD="$(cat /run/secrets/db_password)"
    f="$(ls -1t /backups/*.dump | head -1)"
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
docker volume ls --filter name=quickpoll
docker volume inspect quickpoll_pgdata --format '{{.Mountpoint}}'
```

- `quickpoll_pgdata` n'existe que sur `worker-01`, le seul nœud où une tâche
  `postgres` a démarré. Un volume `local` est créé à la demande sur le nœud qui
  exécute la tâche ; les autres nœuds n'en ont jamais eu besoin.
- `Mountpoint` vaut `/var/lib/docker/volumes/quickpoll_pgdata/_data`. Il
  contient le répertoire de données PostgreSQL : `PG_VERSION`, `base/`,
  `global/`, `pg_wal/`, `pg_xact/`, `postgresql.conf`, `pg_hba.conf`,
  `postmaster.pid`…
- **⏱ À MESURER** : capture de `docker volume ls` sur chaque nœud.

### 2. Le déménagement raté

```sh
curl -s http://127.0.0.1:8080/api/results        # total avant
docker node update --label-rm db worker-01
docker node update --label-add db=true worker-02
docker service ps quickpoll_postgres
```

- La tâche sur `worker-01` ne respecte plus la contrainte : Swarm l'arrête
  (`Shutdown`) et en crée une nouvelle sur `worker-02`.
- Sur `worker-02`, un **nouveau** volume `quickpoll_pgdata`, vide, est créé et
  PostgreSQL s'y initialise : 0 vote. Comme la table `votes` n'est créée qu'au
  démarrage de l'API (`CREATE TABLE IF NOT EXISTS` dans `init()`),
  `/api/results` renvoie une erreur 500 tant que l'API n'a pas redémarré. Le
  worker plante aussi à chaque `INSERT`, et le vote qu'il venait de dépiler de
  Redis est perdu.
- Si l'on remet `db=true` sur `worker-01`, les votes **reviennent** : l'ancien
  volume n'a jamais été supprimé, il est resté sur `worker-01`, et la nouvelle
  tâche le réutilise. En revanche, les votes envoyés pendant le séjour sur
  `worker-02` restent dans le volume de `worker-02` : les deux volumes ont
  divergé.
- **⏱ À MESURER** : total avant, total pendant, total au retour.

### 3. Le service de sauvegarde

- **Pourquoi `.tmp` puis `mv` ?** Un `pg_dump` prend du temps. Si le conteneur
  meurt pendant l'écriture, il reste un fichier tronqué. En écrivant d'abord
  dans `.tmp`, les fichiers `*.dump` sont toujours complets, car `mv` sur le
  même système de fichiers est atomique. La restauration (`ls *.dump | head -1`)
  et la rotation ne voient donc jamais de dump partiel.
- **Pourquoi un autre nœud ?** Les volumes sont locaux. Si la base et les dumps
  sont sur le même nœud, la perte de ce nœud emporte à la fois les données et
  leurs sauvegardes.
- Preuve : un dump par minute sur `worker-02`
  ([capture](captures/02-logs-backup.png)).

![Logs du service backup](captures/02-logs-backup.png)

### 4. Une restauration

- Avant restauration : **11 votes** (kubernetes 4, nomad 2, swarm 5).
- Dump restauré : `quickpoll-20261104-160937.dump`.
- Après restauration : **6 votes** (kubernetes 2, nomad 1, swarm 3).
- Perdus : **5 votes**, ceux émis après le dump de 16:09:37.
- **RPO théorique** : 60 s (intervalle), plus la durée du `pg_dump`. Tout vote
  reçu après le dernier dump terminé est perdu.
- `docker service ls` affiche, pour un `replicated-job`, `0/1 (1/1 completed)` :
  aucune tâche ne tourne, et une tâche s'est terminée avec succès. Avec un
  service `replicated` classique, Swarm considère la sortie du conteneur comme
  une panne et le relance sans fin : la base serait restaurée en boucle,
  écrasant à chaque fois les nouveaux votes avec l'ancien dump.

| Avant | Après | Job |
|---|---|---|
| ![avant](captures/01-votes-avant-restauration.png) | ![après](captures/03-votes-apres-restauration.png) | ![job](captures/04-restore-job-completed.png) |

### 5. Le déménagement réussi (`worker-01` → `worker-02`)

Procédure (écrite avant de la jouer) :

```sh
# 0. geler les écritures dans la base : les votes restent acceptés (202) par
#    l'API mais s'accumulent dans Redis au lieu d'être insérés
date +%T                                   # T0
docker service scale quickpoll_worker=0
# 1. sauvegarde à la demande (voir runbook « dump-now »), attendre « saved »
# 2. bascule de l'étiquette
docker node update --label-rm db worker-01
docker node update --label-add db=true worker-02
# 3. attendre une base vide et saine sur worker-02
docker service ps quickpoll_postgres       # Running sur worker-02
# 4. restaurer le dump manuel (voir runbook « restore »)
# 5. relancer les API (pour qu'elles se reconnectent) puis le worker, qui
#    vide la file Redis
docker service update --force quickpoll_api
docker service scale quickpoll_worker=1
date +%T                                   # T1
curl -s http://127.0.0.1:8080/api/results  # total = avant + votes en file
```

- **Comment éviter un vote entre la sauvegarde et la bascule ?** Dans
  QuickPoll, l'API ne parle pas à la base pour voter : elle pousse le vote dans
  Redis (`LPUSH votes`) et c'est le worker qui l'insère. Avec le worker à 0
  pendant toute la bascule, aucun vote n'est écrit dans la base après le dump.
  Les votes ne sont pas refusés : ils attendent dans Redis et sont insérés
  après la restauration. L'alternative la plus brutale serait
  `docker service scale quickpoll_api=0`, qui refuse tous les votes.
- Durée de la bascule (T1 − T0) : **⏱ À MESURER**.
- Durée pendant laquelle les votes ont été refusés : **⏱ À MESURER** (0 s
  attendu avec la méthode « worker à 0 », sinon la durée de l'arrêt de l'API).

### 6. La panne du nœud de la base

```sh
COUNT=0 ../scripts/hammer.sh http://127.0.0.1:8080 | tee hammer.log
docker stop swarm-tp-worker-02-1          # panne, noter l'heure
docker service ps quickpoll_postgres
curl -s http://127.0.0.1:8080/api/health ; curl -s http://127.0.0.1:8080/api/results
docker node update --label-add db=true worker-01
docker node update --label-rm db worker-02
# attendre la base sur worker-01, puis restaurer (runbook « restore »)
docker service update --force quickpoll_api
```

- **`docker service ps` après une minute** : l'ancienne tâche est vue
  `Running` puis passe en `Shutdown`/`Orphaned` une fois le nœud `Down`. La
  nouvelle tâche reste `Pending` avec `no suitable node (scheduling
  constraints not satisfied)` : le seul nœud `db=true` est éteint. Swarm
  respecte la contrainte et ne déplacera pas la base ailleurs. Il ne saurait
  de toute façon pas déplacer le volume.
- **`/api/health`** renvoie 500 (il fait `SELECT 1`). **`/api/results`**
  renvoie 500. **`/api/version`** et le front répondent toujours. **`POST
  /api/vote`** répond 202 tant que Redis vit : le site n'est pas entièrement
  en panne, mais les résultats sont indisponibles. Le worker plante à chaque
  vote (le vote qu'il avait dépilé est perdu) et les autres s'accumulent dans
  Redis.
- Point important pour la mesure : `hammer.sh` mesure `POST /api/vote`, qui
  reste à 202. Pour le RTO, il faut donc mesurer le retour de `/api/health` ou
  de `/api/results` en 200, par exemple :
  `while :; do printf '%s %s\n' "$(date +%T)" "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/api/results)"; sleep 1; done`.
- Attention : la restauration utilise `--clean`. Elle supprime et recrée la
  table `votes` : les votes que le worker aurait insérés dans la nouvelle base
  vide **avant** la restauration sont effacés. Il faut donc garder le worker à
  0 jusqu'à la fin de la restauration.

| Mesure | Valeur |
|---|---|
| Heure de la panne | **⏱ À MESURER** |
| Heure du retour (premier 200 sur `/api/results`) | **⏱ À MESURER** |
| **RTO mesuré** | **⏱ À MESURER** |
| Votes avant la panne / après la restauration | **⏱ À MESURER** |
| **RPO mesuré** (votes perdus, âge du dump) | **⏱ À MESURER** |

- **Au redémarrage de `worker-02`** (`docker start swarm-tp-worker-02-1`), son
  ancien volume `quickpoll_pgdata` est toujours là, avec des données
  périmées. Si l'étiquette `db=true` y est encore, la base peut être replanifiée
  dessus (ou, avec deux nœuds étiquetés, au mauvais endroit) et repartir sur
  ces vieilles données, effaçant de fait tous les votes reçus depuis.
  Nettoyage :

```sh
docker node update --label-rm db worker-02
docker exec swarm-tp-worker-02-1 docker volume rm quickpoll_pgdata
```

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
