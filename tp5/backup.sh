#!/bin/sh

set -u

INTERVAL="${INTERVAL:-60}"
KEEP="${KEEP:-10}"
DB_HOST="${DB_HOST:-postgres}"
PGPASSWORD="$(cat /run/secrets/db_password)"
export PGPASSWORD

while true; do
  file="/backups/quickpoll-$(date +%Y%m%d-%H%M%S).dump"
  tmp="${file}.tmp"

  if pg_dump \
    -h "$DB_HOST" \
    -U "${PGUSER:-quickpoll}" \
    -d "${PGDATABASE:-quickpoll}" \
    -Fc \
    -f "$tmp"
  then
    mv "$tmp" "$file"
    echo "$(date +%T) saved $file ($(du -h "$file" | cut -f1))"
    ls -1t /backups/*.dump 2>/dev/null |
      tail -n +"$((KEEP + 1))" |
      xargs -r rm -f
  else
    rm -f "$tmp"
    echo "$(date +%T) backup FAILED" >&2
  fi

  sleep "$INTERVAL"
done
