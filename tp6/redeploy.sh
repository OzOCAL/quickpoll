#!/bin/sh
# Redéploie la stack quickpoll du TP6 dans le lab (copie tp6/ dans le manager).
#   tp6/redeploy.sh        → docker stack deploy (mise à jour)
#   tp6/redeploy.sh --rm   → supprime d'abord la stack (nécessaire pour changer les options d'un réseau)
set -eu
M=swarm-tp-manager-1
if [ "${1:-}" = "--rm" ]; then
  docker exec $M docker stack rm quickpoll
  until [ -z "$(docker exec $M docker network ls -q --filter name=quickpoll_)" ]; do sleep 2; done
fi
docker exec $M rm -rf /root/quickpoll/tp6
docker cp "$(dirname "$0")" $M:/root/quickpoll/tp6
docker exec -w /root/quickpoll/tp6 -e API_TAG="${API_TAG:-v2}" -e FRONT_TAG="${FRONT_TAG:-v1}" $M \
  docker stack deploy -d -c stack.yml quickpoll 2>&1 | grep -v "^Since\|^In a future" || true
for i in $(seq 1 80); do
  n=$(docker exec $M docker service ls --filter name=quickpoll_ --format '{{.Replicas}}' | awk -F'[/ ]' '$1!=$2' | wc -l)
  [ "$n" -eq 0 ] && break; sleep 3
done
docker exec $M docker service ls --filter name=quickpoll_ --format '{{.Name}} {{.Replicas}}'
