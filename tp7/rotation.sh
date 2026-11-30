#!/bin/sh
# Rotation du mot de passe de la base QuickPoll, sans perte de vote.
# Usage (depuis quickpoll-tp, sur l'hôte du lab) : tp7/rotation.sh <ancien_secret> <nouveau_secret>
#   ex. tp7/rotation.sh quickpoll_db_password quickpoll_db_password_v2
# Le mot de passe n'est jamais affiché, ni passé en argument d'une commande docker.
set -eu
OLD="${1:?ancien secret}"; NEW="${2:?nouveau secret}"
M=swarm-tp-manager-1
LOG="tp7/sorties/etape2c-rotation.log"
mgr() { docker exec "$M" docker "$@"; }
log() { printf '%s  %s\n' "$(date -u +%H:%M:%S)" "$*" | tee -a "$LOG"; }
total() { curl -s -m 3 http://quickpoll.localhost:8080/api/results | grep -o '"count":[0-9]*' | cut -d: -f2 | awk '{s+=$1} END {print s+0}'; }
wait_job() { until mgr service ps "$1" --format '{{.CurrentState}}' | grep -qE '^(Complete|Failed|Rejected)'; do sleep 1; done; }
# job ponctuel sur le réseau de la base, avec les deux secrets montés : /run/secrets/old et /run/secrets/new
job() { # job <nom> <script sh>
  mgr service create -d --name "$1" --mode replicated-job --network quickpoll_backend \
    --secret source="$OLD",target=old --secret source="$NEW",target=new \
    --restart-condition none postgres:17-alpine sh -c "$2" >/dev/null
  wait_job "$1"; mgr service logs --raw "$1" 2>&1 | sed 's/^/          /' | tee -a "$LOG"; mgr service rm "$1" >/dev/null
}
update_secret() { # remplace le secret, même cible /run/secrets/db_password
  mgr service update -q --secret-rm "$OLD" --secret-add source="$NEW",target=db_password "$1" >/dev/null
}

log "=== rotation $OLD -> $NEW ; total avant : $(total) votes"

# 1. nouveau secret (aléatoire, généré dans le cluster)
if mgr secret inspect "$NEW" >/dev/null 2>&1; then log "secret $NEW déjà présent"
else docker exec "$M" sh -c "head -c 24 /dev/urandom | base64 | tr -d '\n/+=' | docker secret create $NEW -" >/dev/null; log "secret $NEW créé"; fi

# 2. changer le mot de passe dans PostgreSQL (connexion réseau avec l'ancien mot de passe)
log "ALTER ROLE quickpoll (connexion avec l'ancien mot de passe)"
job rot-alter 'export PGPASSWORD="$(cat /run/secrets/old)"; printf "%s\n" "ALTER ROLE quickpoll PASSWORD :'"'"'pw'"'"';" | psql -h postgres -U quickpoll -d quickpoll -v ON_ERROR_STOP=1 -v pw="$(cat /run/secrets/new)"'

# 3. clients : même chemin /run/secrets/db_password, contenu du nouveau secret
for s in quickpoll_api quickpoll_worker quickpoll_backup; do log "mise à jour de $s"; update_secret "$s"; done
log "clients à jour"

# 4. preuve : l'ancien est refusé, le nouveau accepté (connexion TCP, donc mot de passe exigé)
job rot-check 'for v in old new; do printf "%s : " $v; PGPASSWORD="$(cat /run/secrets/$v)" psql -h postgres -U quickpoll -d quickpoll -Atc "select '"'"'connexion OK, '"'"' || count(*) || '"'"' votes'"'"' from votes" 2>&1 | tail -1; done'

# 5. la base elle-même (le fichier ne sert qu'à un futur initdb, mais doit rester cohérent) : redémarrage
log "mise à jour de quickpoll_postgres (redémarre la base)"; update_secret quickpoll_postgres
until mgr service ps quickpoll_postgres --filter desired-state=running --format '{{.CurrentState}}' | grep -q '^Running'; do sleep 1; done
log "postgres relancé"

# 6. l'ancien secret n'est plus utilisé par personne
sleep 5
log "suppression de l'ancien secret : $(mgr secret rm "$OLD" 2>&1)"
log "=== fin ; total après : $(total) votes"
