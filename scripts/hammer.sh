#!/usr/bin/env sh

set -u

URL="${1:?Usage: $0 http://host:8080}"
COUNT="${COUNT:-0}"
ok=0
ko=0
i=0

while [ "$COUNT" -eq 0 ] || [ "$i" -lt "$COUNT" ]; do
  i=$((i + 1))
  option=$(printf '%s\n' swarm kubernetes nomad | awk "NR == (($i - 1) % 3) + 1")
  code=$(curl -sS -m 5 -o /dev/null -w '%{http_code}' \
    -X POST \
    -H 'Content-Type: application/json' \
    -d "{\"option\":\"$option\"}" \
    "$URL/api/vote" || printf '000')

  if [ "$code" = "202" ]; then
    ok=$((ok + 1))
  else
    ko=$((ko + 1))
  fi
  printf '%s option=%s http=%s ok=%s ko=%s\n' \
    "$(date +%T)" "$option" "$code" "$ok" "$ko"
  sleep 0.2
done

printf 'TOTAL ok=%s ko=%s\n' "$ok" "$ko"
