#!/bin/sh
# Bascule de la base QuickPoll d'un nœud à un autre, sans perte de vote.
# Usage (depuis le dossier quickpoll-tp, sur la machine hôte du lab) :
#   tp5/bascule.sh worker-01 worker-02
# Tout est horodaté (UTC) dans tp5/mesures/bascule-<src>-<dst>.log
#
# Principe : le worker est mis à 0 → les votes restent acceptés (202) par l'API
# mais s'accumulent dans Redis ; la base ne bouge plus pendant dump → bascule →
# restauration ; on relance le worker qui vide la file.
set -eu

SRC="${1:?nœud source}"
DST="${2:?nœud cible}"
URL="${URL:-http://127.0.0.1:8080}"
MANAGER=swarm-tp-manager-1
LOG="tp5/mesures/bascule-$SRC-$DST.log"
mkdir -p tp5/mesures

mgr() { docker exec "$MANAGER" docker "$@"; }
now() { date -u +%H:%M:%S; }
log() { printf '%s  %s\n' "$(now)" "$*" | tee -a "$LOG"; }
container_of() { echo "swarm-tp-$1-1"; }   # manager -> swarm-tp-manager-1, worker-01 -> swarm-tp-worker-01-1
total() { curl -s -m 3 "$URL/api/results" | grep -o '"count":[0-9]*' | cut -d: -f2 | awk '{s+=$1} END {print s+0}'; }
node_of() { mgr service ps "$1" --filter desired-state=running --format '{{.Node}} {{.CurrentState}}' | awk '$2=="Running"{print $1; exit}'; }
in_task() { # in_task <service> <commande sh>
  n=$(node_of "$1"); c=$(container_of "$n")
  docker exec "$c" sh -c "docker exec \$(docker ps -qf name=$1 | head -1) $2"
}
wait_job() { # wait_job <nom> → attend la fin d'un replicated-job, échoue s'il a raté
  i=0
  while :; do
    st=$(mgr service ps "$1" --format '{{.CurrentState}}' | head -1)
    case "$st" in Complete*) return 0 ;; Failed*|Rejected*) log "ÉCHEC $1 : $st"; mgr service logs "$1" 2>&1 | tee -a "$LOG"; return 1 ;; esac
    i=$((i + 1)); [ "$i" -gt 120 ] && { log "TIMEOUT $1"; return 1; }
    sleep 1
  done
}

: > "$LOG"
log "=== bascule de la base $SRC -> $DST ==="
log "labels : $(mgr node ls -q | xargs docker exec $MANAGER docker node inspect --format '{{.Description.Hostname}}={{.Spec.Labels}}' | tr '\n' ' ')"
[ "$(node_of quickpoll_postgres)" = "$SRC" ] || { log "la base ne tourne pas sur $SRC"; exit 1; }
log "total avant : $(total) votes"

# 1. geler les écritures dans la base
T0=$(date +%s); log "T0 : worker et backup mis à 0 (les votes s'accumulent dans Redis)"
mgr service scale -d quickpoll_worker=0 quickpoll_backup=0 >/dev/null
workers_running() { for c in swarm-tp-manager-1 swarm-tp-worker-01-1 swarm-tp-worker-02-1; do docker exec "$c" docker ps -qf name=quickpoll_worker; done; }
until [ -z "$(workers_running)" ]; do sleep 1; done
sleep 2
FROZEN=$(total); log "worker arrêté, total figé dans la base : $FROZEN votes"

# 2. sauvegarde à la demande
F="/backups/quickpoll-$(date -u +%Y%m%d-%H%M%S)-bascule.dump"
mgr service create -d --name dump-now --mode replicated-job \
  --network quickpoll_backend \
  --secret source=quickpoll_db_password,target=db_password \
  --constraint 'node.labels.backup == true' \
  --mount type=volume,source=quickpoll_backups,target=/backups \
  --env F="$F" \
  postgres:17-alpine sh -c 'export PGPASSWORD="$(cat /run/secrets/db_password)"; pg_dump -h postgres -U quickpoll -d quickpoll -Fc -f "$F.tmp" && mv "$F.tmp" "$F" && echo "saved $F ($(du -h "$F" | cut -f1))"' >/dev/null
wait_job dump-now; mgr service logs dump-now 2>&1 | sed 's/^/          /' | tee -a "$LOG"; mgr service rm dump-now >/dev/null
log "dump terminé : $F"

# 3. bascule de l'étiquette
log "bascule de l'étiquette db : $SRC -> $DST"
mgr node update --label-rm db "$SRC" >/dev/null
mgr node update --label-add db=true "$DST" >/dev/null
until [ "$(node_of quickpoll_postgres)" = "$DST" ] && in_task quickpoll_postgres "pg_isready -U quickpoll -d quickpoll" >/dev/null 2>&1; do sleep 1; done
log "base saine sur $DST ($(in_task quickpoll_postgres 'pg_isready -U quickpoll -d quickpoll'))"

# 4. restauration du dump de l'étape 2
mgr service create -d --name restore --mode replicated-job \
  --network quickpoll_backend \
  --secret source=quickpoll_db_password,target=db_password \
  --constraint 'node.labels.backup == true' \
  --mount type=volume,source=quickpoll_backups,target=/backups \
  --env F="$F" \
  postgres:17-alpine sh -c 'export PGPASSWORD="$(cat /run/secrets/db_password)"; echo "restoring $F"; pg_restore -h postgres -U quickpoll -d quickpoll --clean --if-exists "$F"; rc=$?; test $rc -eq 0 -o $rc -eq 1' >/dev/null
wait_job restore; mgr service logs restore 2>&1 | sed 's/^/          /' | tee -a "$LOG"; mgr service rm restore >/dev/null
RESTORED=$(in_task quickpoll_postgres "psql -U quickpoll -d quickpoll -Atc 'select count(*) from votes'")
log "restauration terminée : $RESTORED votes dans la base sur $DST (attendu : $FROZEN)"
[ "$RESTORED" = "$FROZEN" ] || { log "ÉCART : restauration incomplète, on s'arrête (worker toujours à 0)"; exit 1; }

# 5. relancer le worker et la sauvegarde
QUEUE=$(in_task quickpoll_redis "redis-cli llen votes")
log "votes en attente dans Redis : $QUEUE ; relance du worker et du backup"
mgr service scale -d quickpoll_worker=1 quickpoll_backup=1 >/dev/null
until [ "$(in_task quickpoll_redis 'redis-cli llen votes' 2>/dev/null)" = "0" ]; do sleep 1; done
T1=$(date +%s); log "T1 : file Redis vidée, votes de nouveau écrits en base"
log "durée de la bascule (T1 - T0) : $((T1 - T0)) s"
log "total après : $(total) votes"
