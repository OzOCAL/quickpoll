# Rendu — QuickPoll sur Docker Swarm

## Étape 2 — Problèmes du `stack.yml` initial

| Problème | Symptôme ou risque | Correction |
|---|---|---|
| `build:` est utilisé avec `docker stack deploy` | Swarm ignore la construction locale et les nœuds ne disposent pas nécessairement de l'image | Construire et pousser les images dans le registry, puis utiliser uniquement `image:` |
| Le mot de passe PostgreSQL est écrit dans `environment` | Le secret apparaît dans le fichier, l'inspection de service et l'historique shell | Créer `quickpoll_db_password` avec `docker secret` et utiliser `*_PASSWORD_FILE` |
| Un seul réseau `quickpoll` relie tous les services | Le front peut atteindre directement Redis et PostgreSQL | Séparer les réseaux `front` et `backend` ; le front n'est présent que sur `front` |
| PostgreSQL n'a ni contrainte de placement ni stockage adapté au placement | La base peut démarrer sur un autre nœud et le volume local peut devenir inaccessible ou vide | Ajouter le label `db=true`, une contrainte de placement et un volume persistant |
| `depends_on` et `restart_policy.condition: none` ne garantissent pas la disponibilité | `depends_on` est ignoré par Swarm et l'API ne redémarre pas après une base indisponible | Ajouter un retry applicatif, un healthcheck et une politique `on-failure` |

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
