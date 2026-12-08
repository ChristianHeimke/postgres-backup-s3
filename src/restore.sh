#! /bin/sh
# Restore a backup from S3 into POSTGRES_DATABASE.
# WARNING: all database objects contained in the dump are dropped and re-created.

set -eu
set -o pipefail

usage() {
  cat <<'EOF'
Usage: sh restore.sh [--list | <timestamp> | <file name>]

  (no argument)   restore the latest backup of POSTGRES_DATABASE
  <timestamp>     restore a specific backup, e.g. 2026-12-08T08:11:28
  <file name>     restore a specific backup, e.g. mydb_2026-12-08T08:11:28.dump.gpg
  -l, --list      list available backups of POSTGRES_DATABASE (oldest first)
  -h, --help      show this help

Encrypted backups (*.dump.gpg) need the private key:
  GPG_PRIVATE_KEY   path to the (armored) private key, e.g. a mounted secret
  PASSPHRASE        passphrase of the private key (or PASSPHRASE_FILE)
Additional pg_restore options: PGRESTORE_EXTRA_OPTS, e.g. "--no-owner --exit-on-error"
EOF
}

mode=restore
selector=""
if [ $# -gt 1 ]; then
  usage >&2
  exit 2
fi
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  -l|--list) mode=list ;;
  -*)        usage >&2; exit 2 ;;
  *)         selector="${1:-}" ;;
esac

. "$(dirname "$0")/env.sh"

cd "$RUN_DIR"

GPG_PRIVATE_KEY="${GPG_PRIVATE_KEY:-}"
PGRESTORE_EXTRA_OPTS="${PGRESTORE_EXTRA_OPTS:-}"
s3_dir="s3://${S3_BUCKET}/${S3_PREFIX}/"

# Prints the backup file names of POSTGRES_DATABASE, oldest first. Only exact
# matches: backups of a database "foo_bar" are not listed for "foo".
list_backups() {
  ls_rc=0
  listing=$(aws $aws_args s3 ls "${s3_dir}${POSTGRES_DATABASE}_") || ls_rc=$?
  # `aws s3 ls` exits with 1 if nothing matches the prefix; anything else is an error.
  if [ "$ls_rc" -ne 0 ] && [ "$ls_rc" -ne 1 ]; then
    echo "Listing ${s3_dir} failed (aws exit code $ls_rc)." >&2
    exit "$ls_rc"
  fi
  printf '%s\n' "$listing" | awk -v p="${POSTGRES_DATABASE}_" '
    index($4, p) == 1 &&
    substr($4, length(p) + 1) ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\.dump(\.gpg)?$/ \
      { print $4 }' | sort
}

backups=$(list_backups)

if [ "$mode" = "list" ]; then
  if [ -z "$backups" ]; then
    echo "No backups of database $POSTGRES_DATABASE found in $s3_dir" >&2
    exit 1
  fi
  printf '%s\n' "$backups"
  exit 0
fi

if [ -z "$selector" ]; then
  echo "Finding latest backup..."
  key=$(printf '%s\n' "$backups" | tail -n 1)
else
  key=$(printf '%s\n' "$backups" | awk -v s="$selector" -v db="$POSTGRES_DATABASE" '
    $0 == s || $0 == db "_" s ".dump" || $0 == db "_" s ".dump.gpg"' | tail -n 1)
fi

if [ -z "$key" ]; then
  if [ -z "$selector" ]; then
    echo "No backups of database $POSTGRES_DATABASE found in $s3_dir" >&2
  else
    echo "Backup '$selector' of database $POSTGRES_DATABASE not found in $s3_dir" >&2
    echo "Use 'sh restore.sh --list' to show available backups." >&2
  fi
  exit 1
fi

echo "Fetching ${s3_dir}${key} ..."
case "$key" in
  *.gpg)
    aws $aws_args s3 cp "${s3_dir}${key}" db.dump.gpg

    echo "Decrypting backup..."
    if [ -n "$GPG_PRIVATE_KEY" ]; then
      if [ ! -r "$GPG_PRIVATE_KEY" ]; then
        echo "GPG_PRIVATE_KEY: file '$GPG_PRIVATE_KEY' does not exist or is not readable." >&2
        exit 1
      fi
      gpg --batch --import "$GPG_PRIVATE_KEY"
    fi
    gpg_rc=0
    if [ -n "$PASSPHRASE" ]; then
      # Passphrase via stdin, not argv (would be visible in `ps`).
      printf '%s' "$PASSPHRASE" \
        | gpg --batch --pinentry-mode loopback --passphrase-fd 0 --output db.dump --decrypt db.dump.gpg \
        || gpg_rc=$?
    else
      gpg --batch --output db.dump --decrypt db.dump.gpg || gpg_rc=$?
    fi
    gpgconf --kill gpg-agent >/dev/null 2>&1 || true
    if [ "$gpg_rc" -ne 0 ]; then
      echo "Decryption FAILED (gpg exit code $gpg_rc). Set GPG_PRIVATE_KEY and, if the key is protected, PASSPHRASE or PASSPHRASE_FILE." >&2
      exit "$gpg_rc"
    fi
    rm db.dump.gpg
    ;;
  *)
    aws $aws_args s3 cp "${s3_dir}${key}" db.dump
    ;;
esac

echo "Restoring $key into database $POSTGRES_DATABASE on $POSTGRES_HOST:$POSTGRES_PORT ..."
restore_rc=0
pg_restore -h "$POSTGRES_HOST" -p "$POSTGRES_PORT" -U "$POSTGRES_USER" -d "$POSTGRES_DATABASE" \
  --clean --if-exists $PGRESTORE_EXTRA_OPTS db.dump || restore_rc=$?

if [ "$restore_rc" -ne 0 ]; then
  echo "Restore FAILED (pg_restore exit code $restore_rc). See the pg_restore errors above." >&2
  exit "$restore_rc"
fi

echo "Restore complete."
