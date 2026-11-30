# Rendu — QuickPoll sur Docker Swarm

## Étape 2 — Problèmes du `stack.yml` initial

| Ligne fautive dans le `stack.yml` initial | Symptôme ou risque | Correction |
|---|---|---|
| `front.build` / `api.build` / `worker.build` (lignes 5, 12 et 30) | Swarm ignore la construction locale et les nœuds ne disposent pas nécessairement de l'image | Construire et pousser les images dans le registry, puis utiliser uniquement `image:` |
| `api.environment.DB_PASSWORD` (ligne 18), `worker.environment.DB_PASSWORD` (ligne 36) et `postgres.environment.POSTGRES_PASSWORD` (ligne 48) | Le secret apparaît dans le fichier, l'inspection de service et l'historique shell | Créer `quickpoll_db_password` avec `docker secret` et utiliser `*_PASSWORD_FILE` |
| `postgres.ports` (lignes 49-50) | La base est accessible depuis le réseau des nœuds, alors qu'elle ne doit être joignable que par les services internes | Supprimer la publication du port ; PostgreSQL reste accessible via le réseau overlay `backend` |
| Absence de `postgres.deploy.placement` (après la ligne 55) | La base peut démarrer sur un autre nœud et le volume local peut devenir inaccessible ou vide | Ajouter le label `db=true`, une contrainte de placement et un volume persistant |
| `api.deploy.restart_policy.condition: none` (ligne 28) et `depends_on` (lignes 22-24) | `depends_on` est ignoré par Swarm et l'API ne redémarre pas après une base indisponible | Ajouter un retry applicatif, un healthcheck et une politique `on-failure` |

La séparation des réseaux est une correction complémentaire de l'étape 3 :
`front` est uniquement connecté au réseau `front`, tandis que `redis`,
`postgres` et `worker` sont uniquement connectés à `backend`. L'API est
connectée aux deux réseaux pour faire le lien entre le front et les services
internes.

## Question 1.1

Le port publié par un service Swarm utilise le routing mesh. Le port `5000` est donc exposé sur chaque nœud et le trafic est routé vers la tâche qui héberge le registry, même si le conteneur ne tourne que sur un seul nœud.

## Question 3.1

`depends_on` ne doit pas être utilisé comme mécanisme de disponibilité dans Swarm. L'API doit être conçue pour tolérer les dépendances indisponibles : elle réessaie avec un backoff exponentiel, expose un healthcheck et redémarre en cas d'échec. Architecturalement, chaque service doit être autonome au démarrage et les dépendances doivent être découvertes et vérifiées au moment où elles sont utilisées. En production, PostgreSQL devrait en outre être fourni par un service stateful adapté, avec réplication, sauvegardes et supervision.

## Question 4.1

Avec `stop-first` et une seule réplique, Swarm arrête l'ancien conteneur avant de démarrer le nouveau. La capacité disponible tombe donc à zéro pendant le remplacement : les requêtes échouent ou restent indisponibles jusqu'à ce que le nouveau conteneur soit prêt. `start-first` conserve l'ancien conteneur pendant le démarrage du nouveau et limite cette interruption.

## Étape 5 — Chaos

Le worker est idempotent pour un vote rejoué : la colonne `vote_id` est unique et l'insertion utilise `ON CONFLICT (vote_id) DO NOTHING`. Une nouvelle consommation du même message ne crée donc pas de doublon. Le traitement n'est cependant pas parfaitement transactionnel entre Redis et PostgreSQL : un crash à un moment précis peut nécessiter une nouvelle livraison du message.

Si le nœud portant `db=true` est drainé, la contrainte de placement empêche PostgreSQL de migrer vers un autre nœud. Le service devient indisponible, et un volume local ne suit pas automatiquement la tâche. Cela illustre les limites de Swarm pour les services stateful : il faut prévoir réplication, stockage distribué, sauvegardes et une stratégie de restauration.

## Commandes principales

```sh
docker swarm init --advertise-addr <IP_DU_NOEUD>
docker node update --label-add db=true <NOM_DU_NOEUD>
printf '%s' 'mot-de-passe' | docker secret create quickpoll_db_password -
docker service create --name registry --publish 5000:5000 registry:2
./scripts/build-and-push.sh
docker stack deploy -c stack.yml quickpoll
docker stack services quickpoll
docker service ps quickpoll_api --no-trunc
```

Pour tester une mise à jour :

```sh
API_TAG=v2 docker stack deploy -c stack.yml quickpoll
API_TAG=v3 docker stack deploy -c stack.yml quickpoll
docker service inspect quickpoll_api --format '{{.UpdateStatus.State}}'
```

## Résultats des tests réalisés

Les tests ont été exécutés sur un cluster Swarm de trois nœuds :

```text
manager     Ready   Active   Leader
worker-01   Ready   Active
worker-02   Ready   Active
```

Le service registry a été déployé avec une seule réplique et les images
applicatives ont été construites puis poussées dans le registry privé.

### Déploiement initial

Après création du secret `quickpoll_db_password` et déploiement de la stack,
les cinq services étaient opérationnels :

```text
quickpoll_api       3/3
quickpoll_front     2/2
quickpoll_postgres  1/1
quickpoll_redis     1/1
quickpoll_worker    1/1
```

Vérifications effectuées :

```sh
curl http://127.0.0.1:8080/api/health
```

Résultat :

```json
{"status":"ok"}
```

Un vote a été envoyé avec succès et retrouvé dans les résultats :

```json
{"version":"v2","results":[{"option":"swarm","count":1}]}
```

### Rolling update v1 vers v2

La commande suivante a été exécutée :

```sh
API_TAG=v2 docker stack deploy -c stack.yml quickpoll
```

Les trois réplicas ont été remplacés progressivement avec `parallelism: 1`
et `order: start-first`. La sonde a continué à recevoir des réponses HTTP
200 pendant le remplacement et a terminé avec :

```text
TOTAL ok=... ko=0
```

La version servie après la mise à jour était :

```json
{"version":"v2","host":"..."}
```

### Rollback v3 vers v2

La version volontairement cassée a été déployée avec :

```sh
API_TAG=v3 docker stack deploy -c stack.yml quickpoll
```

Le healthcheck a détecté l'échec de v3 et Swarm a déclenché le rollback
automatique. Résultat vérifié :

```text
image=127.0.0.1:5000/quickpoll-api:v2@sha256:...
update=rollback_completed
```

L'API est donc revenue automatiquement en v2 avec trois réplicas actifs.

### Test chaos avec drain

Le nœud `worker-02`, qui ne portait pas PostgreSQL, a été drainé :

```sh
docker node update --availability drain worker-02
```

Les tâches ont été redistribuées vers `manager` et `worker-01`. PostgreSQL
est resté sur `worker-01`, le nœud portant le label `db=true`. Pendant le
drain, les vérifications suivantes ont continué à fonctionner :

```json
{"status":"ok"}
```

```json
{"version":"v2","results":[{"option":"swarm","count":1}]}
```

Le nœud a ensuite été remis en fonctionnement :

```sh
docker node update --availability active worker-02
```

État final vérifié :

```text
quickpoll_api       3/3
quickpoll_front     2/2
quickpoll_postgres  1/1
quickpoll_redis     1/1
quickpoll_worker    1/1
```

## Captures d'écran

### Déploiement et réplicas

![État des réplicas](<./captures-tp4/capture replicas.png>)

![Accès à l'application depuis le poste physique](<./captures-tp4/capture curl depuis post physique.png>)

### Rolling update v1 vers v2

![Rolling update v1 vers v2](<./captures-tp4/capture v1-v2.png>)

![Sonde avec zéro erreur](<./captures-tp4/capture ko=0.png>)

![Suivi des versions v1, v2 et v3](<./captures-tp4/capture v1 v2 v3.png>)

### Rollback automatique v3 vers v2

![Rollback terminé](<./captures-tp4/capture collback completed.png>)

### Test chaos

![Drain du worker](<./captures-tp4/capture drain.png>)

![Redistribution pendant le chaos test](<./captures-tp4/capture chaos.png>)

## TP5 — Données, sauvegardes et perte du nœud de la base

### Mise en place du service de sauvegarde

Le fichier [backup.sh](./backup.sh) réalise un `pg_dump` PostgreSQL au format
custom toutes les 60 secondes. Le dump est d'abord écrit dans un fichier
`.tmp`, puis renommé une fois terminé. Ce renommage évite qu'une restauration
puisse sélectionner un fichier partiellement écrit. Les 10 sauvegardes les
plus récentes sont conservées.

Le service `backup` utilise l'image `postgres:17-alpine`, le réseau `backend`,
le secret `quickpoll_db_password` et le volume `backups`. Il est placé sur un
nœud différent de PostgreSQL avec :

```sh
docker node update --label-add backup=true <NOM_D_UN_NOEUD_NON_DB>
docker stack deploy -c stack.yml quickpoll
```

Le service doit être vérifié avec :

```sh
docker service logs -f quickpoll_backup
docker service ps quickpoll_backup
docker exec "$(docker ps -qf name=quickpoll_backup)" ls -l /backups
docker exec "$(docker ps -qf name=quickpoll_backup)" sh -c \
  'pg_restore --list "$(ls -1t /backups/*.dump | head -1)" | head'
```

La sauvegarde doit tourner sur un autre nœud que la base : un volume Docker
local n'est pas partagé entre les nœuds. Une panne du nœud PostgreSQL ne doit
donc pas supprimer à la fois la base et toutes les sauvegardes.

Dans le cluster utilisé, PostgreSQL tourne sur `worker-01` et le service
`backup` sur `worker-02`, grâce aux labels `db=true` et `backup=true`. Le
premier dump a été vérifié sur `worker-02` :

```text
/backups/quickpoll-20261104-160636.dump
Archive format: CUSTOM
Dumped from database version: 16.15
```

### Restauration ponctuelle

Le script [hammer.sh](./scripts/hammer.sh) envoie des votes à l'API actuelle
(`/api/vote`). Il peut être lancé avec un nombre limité de votes :

```sh
COUNT=5 ./scripts/hammer.sh http://127.0.0.1:8080
```

Pour restaurer le dernier dump, créer une tâche ponctuelle sur le réseau
backend et le nœud portant `backup=true` :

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
    test "$rc" -eq 0 -o "$rc" -eq 1
  '
docker service ls --filter name=restore
docker service logs restore
docker service rm restore
```

Le nom réel du volume de sauvegarde doit être confirmé avec :

```sh
docker volume ls --filter name=backups
```

Avec une sauvegarde toutes les 60 secondes, le RPO théorique maximal est de
60 secondes, auquel s'ajoute le temps nécessaire à l'écriture du dump.

Dans l'environnement de test, `pg_dump` 17 a été utilisé avec un serveur
PostgreSQL 16. `pg_restore` 17 a signalé l'option `transaction_timeout`,
inconnue du serveur 16, mais a restauré les tables correctement ; le code
retour `1` correspondant à cet avertissement est donc accepté explicitement
dans la tâche ponctuelle. `pg_restore` 16 ne peut pas lire le format de dump
1.16 produit par `pg_dump` 17.

Le scénario réalisé a donné :

- état avant restauration : 11 votes ;
- dump restauré : `quickpoll-20261104-160937.dump` ;
- état après restauration : 6 votes ;
- votes perdus : 5, ceux ajoutés après le dump.

### Procédure de déplacement sans perte volontaire

Avant le déplacement, il faut arrêter l'arrivée de nouveaux votes ou mettre
l'API en maintenance afin qu'aucun vote ne soit accepté entre la sauvegarde et
la bascule. La procédure est :

1. lancer une sauvegarde ponctuelle ;
2. attendre sa réussite dans les logs ;
3. retirer le label `db` du nœud source ;
4. ajouter `db=true` au nœud cible ;
5. attendre que PostgreSQL soit sain sur le nœud cible ;
6. restaurer le dernier dump ;
7. vérifier `/api/health` et `/api/results` ;
8. réactiver les votes et mesurer le premier vote accepté.

Le temps entre l'arrêt des votes et le premier vote accepté constitue le temps
d'indisponibilité observé.

### Perte du nœud PostgreSQL

Le test de panne doit être exécuté uniquement après avoir vérifié qu'une
sauvegarde existe sur le nœud `backup=true`. Pendant le test, lancer :

```sh
./scripts/hammer.sh http://127.0.0.1:8080
```

Puis arrêter le nœud qui porte PostgreSQL. Avec le volume local actuel,
Swarm peut recréer la tâche ailleurs mais ne peut pas déplacer les données du
volume. La base ne redémarre donc pas automatiquement avec les données
présentes.

Pour rétablir le service sans l'ancien nœud :

```sh
docker node update --label-add db=true <NOUVEAU_NOEUD>
docker stack deploy -c stack.yml quickpoll
```

Attendre que PostgreSQL soit sain, restaurer le dernier dump avec la tâche
`restore`, puis noter :

- l'heure de la panne ;
- l'heure du premier retour HTTP 200 de `/api/health` ;
- l'heure du premier vote accepté ;
- le nombre de votes perdus.

Le temps entre panne et retour est le RTO mesuré. Les votes absents du dernier
dump représentent le RPO réellement mesuré. Au retour de l'ancien nœud, son
ancien volume reste local à ce nœud : il ne faut pas remettre le label `db`
dessus sans vérifier explicitement quel volume contient les données les plus
récentes.

La restauration et la perte réelle du nœud PostgreSQL doivent être jouées et
chronométrées séparément : elles arrêtent volontairement le service de base et
ne sont pas déclenchées automatiquement par le déploiement.

### Rendu détaillé du TP5

Le rendu complet du TP5 (stack, script de sauvegarde, runbook, réponses aux
questions, captures et tableau RPO/RTO) se trouve dans
[tp5/README.md](./tp5/README.md).
