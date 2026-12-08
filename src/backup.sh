#!/bin/sh

set -eu
set -o pipefail

. "$(dirname "$0")/env.sh"

cd "$RUN_DIR"

echo "Creating backup of $POSTGRES_DATABASE database..."
pg_dump --format=custom \
        -h "$POSTGRES_HOST" \
        -p "$POSTGRES_PORT" \
        -U "$POSTGRES_USER" \
        -d "$POSTGRES_DATABASE" \
        $PGDUMP_EXTRA_OPTS \
        > db.dump

backup_size=$(du -h db.dump | cut -f1)
echo "Backup created: size = $backup_size"

timestamp=$(date +"%Y-%m-%dT%H:%M:%S")
s3_uri_base="s3://${S3_BUCKET}/${S3_PREFIX}/${POSTGRES_DATABASE}_${timestamp}.dump"

if [ -n "$GPG_PUBLIC_KEY" ]; then
  echo "Encrypting backup..."
  gpg --batch --import "$GPG_PUBLIC_KEY"
  gpg --batch --always-trust --encrypt --recipient webmaster@fodjan.de db.dump

  encrypted_backup_size=$(du -h db.dump.gpg | cut -f1)
  echo "Encrypted backup created: size = $encrypted_backup_size"

  rm db.dump
  local_file="db.dump.gpg"
  s3_uri="${s3_uri_base}.gpg"
else
  local_file="db.dump"
  s3_uri="$s3_uri_base"
fi

echo "Uploading backup to $S3_BUCKET..."
aws $aws_args s3 cp "$local_file" "$s3_uri"

rm "$local_file"

echo "Backup complete."

if [ -n "$BACKUP_KEEP_DAYS" ]; then
  sec=$((86400*BACKUP_KEEP_DAYS))
  date_from_remove=$(date -d "@$(($(date +%s) - sec))" +%Y-%m-%d)
  backups_query="Contents[?LastModified<='${date_from_remove} 00:00:00'].{Key: Key}"

  echo "Removing old backups from $S3_BUCKET..."
  aws $aws_args s3api list-objects \
    --bucket "${S3_BUCKET}" \
    --prefix "${S3_PREFIX}" \
    --query "${backups_query}" \
    --output text \
    | xargs -n1 -t -I 'KEY' aws $aws_args s3 rm s3://"${S3_BUCKET}"/'KEY'
  echo "Removal complete."
fi

if [ -n "$PING_UPTIME_URL" ]; then
  # Only log scheme and host: the path usually contains the heartbeat token.
  ping_target=$(printf '%s' "$PING_UPTIME_URL" | sed -E 's#^([A-Za-z]+://[^/?#]+).*#\1/...#')
  echo "Pinging uptime monitor $ping_target ..."
  ping_rc=0
  ping_output=$(wget -q --spider -T "${PING_TIMEOUT:-30}" "$PING_UPTIME_URL" 2>&1) || ping_rc=$?
  if [ "$ping_rc" -eq 0 ]; then
    echo "Uptime ping succeeded."
  else
    echo "Uptime ping FAILED (wget exit code $ping_rc): $ping_output" >&2
    exit "$ping_rc"
  fi
else
  echo "PING_UPTIME_URL not set, skipping uptime ping."
fi
