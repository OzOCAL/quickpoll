# TP6 — Réseaux et reverse proxy

Traefik est désormais **le seul point d'entrée** du cluster : il reçoit tout le
HTTP sur le port 8080 du manager et route selon le nom de domaine ou le
chemin. QuickPoll n'est plus publié directement.

Toutes les sorties de commandes citées ci-dessous sont enregistrées dans
[sorties/](sorties/).

## Adaptations au cluster et à l'application

| Dans le sujet | Ici | Pourquoi |
|---|---|---|
| service `db`, réseau `back` | `postgres`, `backend` | noms de la stack depuis le TP2 |
| `api:8000` | `api:3000` | port de l'API QuickPoll |
| `/api/info` | `/api/version` | route existante de l'API (renvoie version et conteneur) |
| `worker1` | `worker-01` | nom des nœuds du lab |
| `scripts/hammer.sh URL 250` | [`scripts/probe.sh URL 250`](../scripts/probe.sh) | notre `hammer.sh` envoie des votes (POST) ; `probe.sh` fait N requêtes GET et compte les erreurs |
| `scripts/build-push.sh front 1.1` | `docker build` + `docker push` des tags `v1.1` à `v1.4` | pas de script générique de build dans le dépôt |

Dans le lab, le port 8080 du Mac est relayé vers le port 8080 du manager par
un conteneur `socat` (`quickpoll-access`, IP `172.20.0.5`). Les noms
`*.localhost` pointent vers `127.0.0.1`, donc `http://quickpoll.localhost:8080`
fonctionne sans configuration.

## Schéma des réseaux

```mermaid
flowchart LR
  B["Navigateur / curl<br/>:8080"] --> S["socat (lab)"] --> T["Traefik<br/>manager, mode host"]
  subgraph proxy["réseau proxy (externe, attachable)"]
    T
    F["front × 2"]
    W["whoami × 3"]
  end
  T -->|"quickpoll.localhost"| F
  T -->|"whoami.localhost<br/>quickpoll.localhost/whoami"| W
  subgraph front["réseau quickpoll_front (attachable)"]
    F
    A["api × 3"]
  end
  F --> A
  subgraph backend["réseau quickpoll_backend (chiffré IPsec)"]
    A
    D[("postgres")]
    R[("redis")]
    K["worker"]
    S2["backup"]
  end
  A --> D
  A --> R
  K --> R
  K --> D
  S2 --> D
```

**Qui voit qui** (deux services ne se voient, et ne se résolvent par DNS, que
s'ils partagent au moins un réseau) :

| Service | `proxy` | `quickpoll_front` | `quickpoll_backend` | Joint | Ne voit pas |
|---|:-:|:-:|:-:|---|---|
| `traefik` | ✅ | | | `front`, `whoami` | `api`, `postgres`, `redis` |
| `front` | ✅ | ✅ | | `api` (et Traefik) | `postgres`, `redis`, `worker` |
| `whoami` | ✅ | | | — | tout QuickPoll sauf `front` |
| `api` | | ✅ | ✅ | `front`, `postgres`, `redis` | `traefik`, `whoami` |
| `worker`, `backup` | | | ✅ | `postgres`, `redis` | `front`, `api` côté front |
| `postgres`, `redis` | | | ✅ | `api`, `worker`, `backup` | `front`, `traefik` |

Seul Traefik publie un port (`8080`, mode `host`, sur le manager). Le
registry du lab reste publié sur le port 5000 en mode ingress.

## Déploiement des deux stacks

```sh
# une seule fois
docker network create --driver overlay --attachable proxy
docker node update --label-add db=true worker-01
docker node update --label-add backup=true manager
printf '%s' 'mot-de-passe' | docker secret create quickpoll_db_password -

# application (le réseau proxy doit exister avant)
API_TAG=v2 docker stack deploy -c tp6/stack.yml quickpoll
# point d'entrée
docker stack deploy -c tp6/proxy.yml proxy

# vérifier
docker service ls
curl -s http://quickpoll.localhost:8080/api/version
```

Dans le lab, [redeploy.sh](redeploy.sh) copie `tp6/` dans le manager et
déploie (`tp6/redeploy.sh`), ou supprime d'abord la stack quand il faut
changer les options d'un réseau (`tp6/redeploy.sh --rm`).

Fichiers : [stack.yml](stack.yml) (QuickPoll + whoami),
[proxy.yml](proxy.yml) (Traefik), [backup.sh](backup.sh) (repris du TP5),
[.gitignore](.gitignore).

## Réponses aux questions

### 1. Le DNS interne

Sortie complète : [sorties/etape1-dns.txt](sorties/etape1-dns.txt).

```text
$ docker run --rm --network quickpoll_front alpine:3.20 nslookup api
Name:	api
Address: 10.0.2.2
$ docker run --rm --network quickpoll_front alpine:3.20 nslookup tasks.api
Name:	tasks.api   Address: 10.0.2.5
Name:	tasks.api   Address: 10.0.2.3
Name:	tasks.api   Address: 10.0.2.4
$ docker service inspect quickpoll_api --format '{{json .Endpoint.VirtualIPs}}'
[{"NetworkID":"ygcvmyy949mi…","Addr":"10.0.1.2/24"},{"NetworkID":"trrjbjf9roah…","Addr":"10.0.2.2/24"}]
```

- **`api` renvoie une seule adresse, `tasks.api` en renvoie trois.**
  `tasks.api` liste les adresses réelles des 3 conteneurs (une par tâche).
  `api` renvoie l'**adresse virtuelle (VIP)** du service : une adresse stable
  que Swarm équilibre lui-même (IPVS) vers les tâches saines. Elle ne change
  pas quand une tâche est remplacée.
- `10.0.2.2` est la VIP du service sur le réseau `quickpoll_front`
  (`trrjbjf9roah…`). Le service en a une par réseau : `10.0.1.2` sur
  `quickpoll_backend`.
- **`nslookup db`** (ici `postgres`) sur `quickpoll_front` : **aucune
  adresse**. Le DNS interne (`127.0.0.11`) ne résout que les services qui
  partagent un réseau avec le conteneur, et `postgres` n'est que sur
  `backend`.
- **`docker run --network quickpoll_backend …`** est refusé :
  `network quickpoll_backend not manually attachable`. Seul `front` a
  `attachable: true`. Un conteneur lancé à la main ne peut donc pas
  s'introduire sur le réseau de la base.

`attachable` ne peut pas être ajouté à un réseau existant : il a fallu
`docker stack rm quickpoll` puis redéployer. Les volumes, donc les votes,
sont conservés (1981 votes avant et après).

### 2. L'isolement

Depuis le conteneur `front` de `worker-02`
([sorties/etape2-isolement.txt](sorties/etape2-isolement.txt)) :

```text
$ wget -T 3 -qO- http://api:3000/api/health
{"status":"ok"}
$ nc -zv -w 3 postgres 5432
nc: bad address 'postgres'
```

- `front` et `api` partagent `quickpoll_front` : le nom `api` se résout en
  VIP, et la requête passe.
- `front` n'est pas sur `quickpoll_backend` : le nom `postgres` n'existe même
  pas dans son DNS (`bad address`), et aucune route ne mène au réseau de la
  base. L'isolement est double, par le nom et par le réseau. Même en
  devinant l'IP de la base, le conteneur `front` n'a aucune interface sur
  `10.0.1.0/24`. Ses interfaces étaient : `eth0` (ingress, avant l'étape 5),
  `eth1` (`docker_gwbridge`), `eth2` (`quickpoll_front`).

### 3. Chiffrer le réseau de la base

```yaml
backend:
  driver: overlay
  driver_opts:
    encrypted: "true"
```

Après `docker stack rm` et redéploiement
([sorties/etape3-chiffrement.txt](sorties/etape3-chiffrement.txt)) :

```text
$ docker network inspect quickpoll_backend --format '{{json .Options}}'
{"com.docker.network.driver.overlay.vxlanid_list":"4102","encrypted":"true"}
# associations IPsec sur worker-01 (nœud de la base)
src 172.20.0.4 dst 172.20.0.3   proto esp spi 0x2f2a3d23 … mode transport
nombre de SA: 8
```

- **Ce qu'elle protège :** le trafic VXLAN de ce réseau **entre deux nœuds**
  est chiffré et authentifié par IPsec (ESP, AES-GCM, clés renouvelées
  régulièrement par les managers). Quelqu'un qui écoute le réseau physique
  entre les nœuds ne voit plus les requêtes SQL, le mot de passe PostgreSQL
  ni les votes entre `api`/`worker` et `postgres`/`redis`.
- **Ce qu'elle ne protège pas :**
  - le trafic entre deux conteneurs **du même nœud**, qui ne sort pas de la
    machine ;
  - les autres réseaux : `quickpoll_front`, `proxy` et l'entrée HTTP passent
    toujours en clair ;
  - les données **au repos** : volume `pgdata`, dumps de `backups` ;
  - un attaquant **à l'intérieur** du réseau : un conteneur compromis attaché
    à `backend`, ou un nœud compromis, voit le trafic en clair. Ce n'est pas
    du TLS de bout en bout et cela n'authentifie pas les services entre eux.
  - Il y a aussi un coût en CPU et en débit.

### 4. VIP ou DNS round robin

[sorties/etape4-vip-dnsrr.txt](sorties/etape4-vip-dnsrr.txt)

```text
$ docker run --rm --network proxy alpine:3.20 nslookup rr
Name: rr  Address: 10.0.3.4
Name: rr  Address: 10.0.3.3
Name: rr  Address: 10.0.3.2
$ docker run --rm --network quickpoll_front alpine:3.20 nslookup api
Name: api  Address: 10.0.1.5
$ docker service inspect rr --format '{{json .Endpoint.VirtualIPs}} mode={{.Spec.EndpointSpec.Mode}}'
null mode=dnsrr
$ docker service update --publish-add published=8082,target=80 rr
Error response from daemon: rpc error: code = InvalidArgument desc = EndpointSpec: port published with ingress mode can't be used with dnsrr mode
```

- En `dnsrr`, il n'y a **pas de VIP** : `nslookup rr` renvoie directement les
  IP des 3 tâches, comme `tasks.api`. C'est le client qui choisit, et il garde
  souvent la réponse en cache : l'équilibrage est grossier, et une tâche
  remplacée peut rester visée. Avec la VIP (`api`), le client voit une seule
  adresse stable et Swarm répartit chaque connexion.
- Docker **refuse de publier** `rr` : le routing mesh (mode ingress) s'appuie
  sur la VIP pour répartir le trafic entrant, et un service `dnsrr` n'en a
  pas. Il ne pourrait publier qu'en `mode: host`.
- `rr` a ensuite été supprimé. Le réseau `proxy` est gardé pour Traefik.

(L'adresse de `api` a changé par rapport à l'étape 1 parce que la stack a été
supprimée puis recréée à l'étape 3.)

### 5. Traefik

[proxy.yml](proxy.yml) : point d'entrée `web` sur `:80`, fournisseur Swarm
sur le socket monté en lecture seule, `exposedByDefault=false`, réseau
`proxy` externe, tableau de bord, journaux d'accès, une réplique contrainte
sur `node.role == manager`, port `8080:80` en `mode: host`.

Le port `8080` a été retiré du front, puis les deux stacks ont été déployées
([sorties/etape5-traefik.txt](sorties/etape5-traefik.txt)). La première tâche
Traefik a échoué une fois (`failed to bind host port for 0.0.0.0:8080 …
address already in use`) : le port était encore tenu par l'ancienne
publication ingress du front. Swarm l'a relancée aussitôt avec succès.

### 6. Exposer QuickPoll

Le front rejoint `proxy` et porte les étiquettes Traefik sous `deploy.labels`.
Ce sont des étiquettes du **service**, celles que lit le fournisseur Swarm,
et non des conteneurs.

```text
$ curl -s http://quickpoll.localhost:8080/api/version
{"version":"v2","host":"b1702f10202c"}  [200]
$ curl -s http://localhost:8080/
404 page not found  [404]
```

`http://localhost:8080` arrive bien sur Traefik, mais **aucun routeur** ne
correspond à l'hôte `localhost` : le seul routeur QuickPoll exige
`Host(quickpoll.localhost)`, et `exposedByDefault=false` empêche toute route
implicite. Traefik répond donc son `404` par défaut. Le routage se fait sur
l'en-tête `Host`, pas sur l'adresse IP.

### 7. Un deuxième service

Service `whoami` (3 répliques, réseau `proxy`) avec deux routeurs :
`Host(whoami.localhost)`, et `Host(quickpoll.localhost) && PathPrefix(/whoami)`
avec le middleware `stripprefix`. La seconde règle est plus longue, donc
prioritaire sur le routeur `quickpoll`
([sorties/etape6-7-routage.txt](sorties/etape6-7-routage.txt)) :

```text
Hostname: 2867c59786b7 IP: 10.0.3.19 X-Forwarded-For: 172.20.0.5
Hostname: 635ed75eb7f4 IP: 10.0.3.18 X-Forwarded-For: 172.20.0.5
Hostname: 8f9aa5e65c3a IP: 10.0.3.20 X-Forwarded-For: 172.20.0.5
…
Hostname: 8f9aa5e65c3a GET /hello HTTP/1.1 X-Forwarded-Prefix: /whoami
```

- **Les 3 répliques répondent à tour de rôle** (`10.0.3.18`, `.19`, `.20` sur
  le réseau `proxy`). Traefik répartit lui-même les requêtes en round robin
  sur les IP des tâches qu'il a découvertes. `RemoteAddr` (`10.0.3.12`) est
  l'adresse de Traefik sur `proxy`.
- **`X-Forwarded-For`** contient l'adresse du client vu par Traefik :
  `172.20.0.5`, c'est-à-dire le relais `socat` du lab, pas le Mac. Comme
  Traefik est publié en `mode: host`, il n'y a pas de traduction d'adresse par
  le routing mesh : sur de vraies VM, on y lirait l'IP réelle du navigateur.
  Avec une publication ingress, on y verrait une adresse interne du réseau
  `ingress` (`10.0.0.x`).
- Via `quickpoll.localhost/whoami/hello`, whoami reçoit `GET /hello` : le
  préfixe a été retiré, et il est rappelé dans `X-Forwarded-Prefix`.

### 8. Le tableau de bord

Étiquettes sur le service `traefik` (dans `proxy.yml`) : routeur
`Host(traefik.localhost)` vers le service `api@internal`. Un port factice est
nécessaire, car le fournisseur Swarm en exige un
([sorties/etape8-dashboard.txt](sorties/etape8-dashboard.txt)).

```text
$ curl -s -o /dev/null -w "%{http_code}" http://traefik.localhost:8080/dashboard/
200
dashboard@swarm    Host(`traefik.localhost`)                              -> api@internal  enabled
quickpoll@swarm    Host(`quickpoll.localhost`)                            -> quickpoll     enabled
whoami-path@swarm  Host(`quickpoll.localhost`) && PathPrefix(`/whoami`)   -> whoami        enabled ['whoami-strip@swarm']
whoami@swarm       Host(`whoami.localhost`)                               -> whoami        enabled
```

Le tableau de bord est accessible sur `http://traefik.localhost:8080/dashboard/`.
Il n'a aucune authentification : en production, il faudrait au minimum un
middleware `basicauth` (bonus du sujet).

### 9. Mettre Traefik à l'épreuve

**Mise à jour du front sous charge** : 250 requêtes GET sur
`quickpoll.localhost:8080/api/version` (une toutes les 0,1 s), pendant
`docker service update --image …/quickpoll-front:v1.x quickpoll_front`
(2 répliques, `stop-first`, une à la fois). Deux essais pour chaque
configuration :

| Configuration | Serveurs vus par Traefik | Essai 1 | Essai 2 |
|---|---|---|---|
| par défaut | les IP des 2 tâches | **3 erreurs** (1 × 502, 2 × délai dépassé) | **5 erreurs** (1 × 502, 4 × délai dépassé) |
| `traefik.swarm.lbswarm: "true"` | la VIP du service (`10.0.3.14`) | **0 erreur** | **0 erreur** |

Détail : `sorties/etape9-1-defaut*.txt`, `etape9-4-defaut-bis*.txt`,
`etape9-2-lbswarm*.txt`, `etape9-3-lbswarm-bis*.txt`.

- **Par défaut**, Traefik envoie directement aux IP des tâches, qu'il apprend
  en interrogeant l'API Swarm toutes les 15 s (`refreshSeconds`). Pendant la
  mise à jour, une tâche arrêtée reste dans sa liste jusqu'au rafraîchissement
  suivant. Les requêtes qui lui sont envoyées échouent : `502`, ou délai
  dépassé quand l'IP ne répond plus du tout.
- **Avec `lbswarm`**, Traefik n'a plus qu'une cible, la VIP. C'est Swarm qui
  répartit, et il retire une tâche de l'équilibreur IPVS dès qu'elle s'arrête.
  Traefik n'a plus de liste périmée, d'où 0 erreur. En contrepartie, Traefik
  perd ses propres fonctions d'équilibrage par serveur : sessions collantes,
  vérifications de santé par serveur, pondération. L'étiquette est gardée
  dans `stack.yml`.

**Traefik à 2 répliques**
([sorties/etape9-replicas-et-mesh.txt](sorties/etape9-replicas-et-mesh.txt)) :

```text
proxy_traefik.2  Pending  "no suitable node (scheduling constraints not satisfied on 2 nodes; host-mode port already in use on 1 node)"
proxy_traefik 1/2
```

La deuxième réplique reste `Pending` indéfiniment :

- la contrainte `node.role == manager` exclut les 2 workers, et il n'y a qu'un
  manager ;
- sur ce manager, le port 8080 en `mode: host` est déjà pris par la première
  réplique. En mode host, on ne peut avoir qu'une tâche par nœud et par port.

Pour avoir plusieurs Traefik, il faudrait plusieurs managers (3 pour la
tolérance aux pannes de Raft), une réplique par manager (`mode: global` avec la
contrainte) et un équilibreur ou un DNS devant leurs IP. Le service a été
remis à 1 réplique.

**Depuis un worker** (`worker-02`) :

```text
$ wget -T 3 -qO- http://worker-01:8080/
wget: can't connect to remote host (172.20.0.3): Connection refused
$ wget -T 3 -qO- http://manager:8080/
wget: server returned error: HTTP/1.1 404 Not Found
$ wget -T 3 -qO- --header 'Host: whoami.localhost' http://manager:8080/
Hostname: 8f9aa5e65c3a
$ wget -qO- http://worker-01:5000/v2/_catalog        # registry, publié en ingress
{"repositories":["quickpoll-api","quickpoll-front","quickpoll-worker","redis"]}
```

La requête vers `worker-01:8080` **n'aboutit pas** : en `mode: host`, le port
n'est ouvert que sur le nœud qui exécute Traefik, ici le manager. Dans les TP
précédents, le front était publié en mode ingress : grâce au routing mesh, le
port 8080 était ouvert sur **tous** les nœuds et redirigé vers une tâche, où
qu'elle soit. Le registry, toujours publié en ingress, le montre : il répond
sur les trois nœuds. Le mode host perd cette propriété, mais conserve l'IP
réelle du client et évite un saut réseau.

## Vérification finale

[sorties/verification-finale.txt](sorties/verification-finale.txt)

```text
$ docker network ls --filter driver=overlay
ingress             overlay   swarm
proxy               overlay   swarm
quickpoll_backend   overlay   swarm
quickpoll_front     overlay   swarm
$ curl -s http://quickpoll.localhost:8080/api/version
{"version":"v2","host":"b1702f10202c"}
$ curl -s -o /dev/null -w '%{http_code}' http://localhost:8080/
404
$ docker service inspect quickpoll_front --format '{{json .Endpoint.Ports}}'
null
$ docker network inspect quickpoll_backend --format '{{json .Options}}'
{"com.docker.network.driver.overlay.vxlanid_list":"4102","encrypted":"true"}
```

- Seul Traefik est publié : le front n'a plus de port.
- `quickpoll_backend` est chiffré, et les associations IPsec existent entre
  les nœuds.
- Une mise à jour du front sous `probe.sh` donne 0 erreur avec `lbswarm`.
- Les votes ont été conservés pendant tout le TP (1981, puis de nouveaux votes
  via Traefik).
