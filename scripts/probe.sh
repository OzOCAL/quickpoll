#!/bin/sh
# Envoie N requêtes GET (une toutes les 0,1 s) et compte les codes HTTP.
# Usage : scripts/probe.sh http://quickpoll.localhost:8080/api/version 250
set -u
URL="${1:?Usage: $0 URL [N]}"
N="${2:-250}"
ok=0; ko=0; i=0
trap 'printf "TOTAL ok=%s ko=%s (interrompu)\n" "$ok" "$ko"; exit 0' TERM INT
while [ "$i" -lt "$N" ]; do
  i=$((i + 1))
  code=$(curl -s -m 3 -o /dev/null -w '%{http_code}' "$URL" || true)
  [ -z "$code" ] && code=000
  if [ "$code" = "200" ]; then ok=$((ok + 1)); else ko=$((ko + 1)); printf '%s req=%s http=%s\n' "$(date +%T)" "$i" "$code"; fi
  sleep 0.1
done
printf 'TOTAL ok=%s ko=%s\n' "$ok" "$ko"
