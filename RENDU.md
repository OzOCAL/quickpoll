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

![État des réplicas](<./capture replicas.png>)

![Accès à l'application depuis le poste physique](<./capture curl depuis post physique.png>)

### Rolling update v1 vers v2

![Rolling update v1 vers v2](<./capture v1-v2.png>)

![Sonde avec zéro erreur](<./capture ko=0.png>)

![Suivi des versions v1, v2 et v3](<./capture v1 v2 v3.png>)

### Rollback automatique v3 vers v2

![Rollback terminé](<./capture collback completed.png>)

### Test chaos

![Drain du worker](<./capture drain.png>)

![Redistribution pendant le chaos test](<./capture chaos.png>)
