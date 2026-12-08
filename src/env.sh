# shellcheck shell=sh
# Sourced by backup.sh and restore.sh.

# --- writable paths ----------------------------------------------------------
# Everything the scripts write goes below HOME, GNUPGHOME and WORK_DIR. With the
# image defaults a single writable mount at /tmp (e.g. an emptyDir) is enough,
# so the container runs with readOnlyRootFilesystem: true.
export HOME="${HOME:-/tmp/home}"
export GNUPGHOME="${GNUPGHOME:-$HOME/.gnupg}"
WORK_DIR="${WORK_DIR:-/tmp/work}"

if ! mkdir -p "$HOME" "$WORK_DIR" "$GNUPGHOME"; then
  echo "Cannot create HOME ($HOME), GNUPGHOME ($GNUPGHOME) or WORK_DIR ($WORK_DIR)." >&2
  echo "Mount a writable volume (e.g. an emptyDir) there or point the variables to a writable path." >&2
  exit 1
fi
chmod 700 "$GNUPGHOME" 2>/dev/null || true

# Dumps and generated credential files are only readable by the current user
# and live in a per-run directory that is removed on exit.
umask 077
if ! RUN_DIR=$(mktemp -d "$WORK_DIR/run.XXXXXX"); then
  echo "Cannot create a temporary directory in WORK_DIR ($WORK_DIR)." >&2
  exit 1
fi
cleanup() {
  rm -rf "$RUN_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- secrets from files (*_FILE) ---------------------------------------------
# file_env VAR: if VAR_FILE is set, read VAR from that file (e.g. a mounted
# Kubernetes secret). Setting both VAR and VAR_FILE is an error. Afterwards VAR
# is a plain shell variable that is NOT exported, so child processes (pg_dump,
# aws, gpg, ...) do not inherit it via their environment.
file_env() {
  _fe_var="$1"
  _fe_file_var="${_fe_var}_FILE"
  eval "_fe_val=\${$_fe_var:-}"
  eval "_fe_file=\${$_fe_file_var:-}"

  if [ -n "$_fe_val" ] && [ -n "$_fe_file" ]; then
    echo "Both $_fe_var and $_fe_file_var are set, but they are mutually exclusive." >&2
    exit 1
  fi
  if [ -n "$_fe_file" ]; then
    if [ ! -r "$_fe_file" ]; then
      echo "$_fe_file_var: file '$_fe_file' does not exist or is not readable." >&2
      exit 1
    fi
    _fe_val=$(cat "$_fe_file")
  fi

  unset "$_fe_var" "$_fe_file_var"
  eval "$_fe_var=\$_fe_val"
  unset _fe_var _fe_file_var _fe_val _fe_file
}

for _var in POSTGRES_USER POSTGRES_PASSWORD S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY PASSPHRASE PING_UPTIME_URL; do
  file_env "$_var"
done
unset _var

# --- validation --------------------------------------------------------------
if [ -z "${S3_BUCKET:-}" ]; then
  echo "You need to set the S3_BUCKET environment variable."
  exit 1
fi

if [ -z "${POSTGRES_DATABASE:-}" ]; then
  echo "You need to set the POSTGRES_DATABASE environment variable."
  exit 1
fi

POSTGRES_PORT="${POSTGRES_PORT:-5432}"
if [ -z "${POSTGRES_HOST:-}" ]; then
  # https://docs.docker.com/network/links/#environment-variables
  if [ -n "${POSTGRES_PORT_5432_TCP_ADDR:-}" ]; then
    POSTGRES_HOST=$POSTGRES_PORT_5432_TCP_ADDR
    POSTGRES_PORT=$POSTGRES_PORT_5432_TCP_PORT
  else
    echo "You need to set the POSTGRES_HOST environment variable."
    exit 1
  fi
fi

if [ -z "$POSTGRES_USER" ]; then
  echo "You need to set the POSTGRES_USER or POSTGRES_USER_FILE environment variable."
  exit 1
fi

if [ -z "$POSTGRES_PASSWORD" ]; then
  echo "You need to set the POSTGRES_PASSWORD or POSTGRES_PASSWORD_FILE environment variable."
  exit 1
fi

S3_PREFIX="${S3_PREFIX:-${S3_PATH:-backup}}"
PGDUMP_EXTRA_OPTS="${PGDUMP_EXTRA_OPTS:-}"
BACKUP_KEEP_DAYS="${BACKUP_KEEP_DAYS:-}"
GPG_PUBLIC_KEY="${GPG_PUBLIC_KEY:-}"

# --- postgres credentials ----------------------------------------------------
# Passed via a pgpass file instead of PGPASSWORD (see file_env above).
export PGPASSFILE="$RUN_DIR/pgpass"
printf '*:*:*:*:%s\n' "$(printf '%s' "$POSTGRES_PASSWORD" | sed -e 's/\\/\\\\/g' -e 's/:/\\:/g')" > "$PGPASSFILE"

# --- aws configuration -------------------------------------------------------
if [ -z "${S3_ENDPOINT:-}" ]; then
  aws_args=""
else
  aws_args="--endpoint-url $S3_ENDPOINT"
fi

# Per-run config file, so `aws configure set` never writes into the image.
if [ -n "${AWS_CONFIG_FILE:-}" ] && [ -r "$AWS_CONFIG_FILE" ]; then
  cp "$AWS_CONFIG_FILE" "$RUN_DIR/aws-config"
fi
export AWS_CONFIG_FILE="$RUN_DIR/aws-config"
touch "$AWS_CONFIG_FILE"

if [ "${S3_S3V4:-no}" = "yes" ]; then
  aws configure set default.s3.signature_version s3v4
fi
aws configure set default.s3.disable_multipart_trailing_checksum true

if [ -n "$S3_ACCESS_KEY_ID" ] || [ -n "$S3_SECRET_ACCESS_KEY" ]; then
  export AWS_SHARED_CREDENTIALS_FILE="$RUN_DIR/aws-credentials"
  printf '[default]\naws_access_key_id = %s\naws_secret_access_key = %s\n' \
    "$S3_ACCESS_KEY_ID" "$S3_SECRET_ACCESS_KEY" > "$AWS_SHARED_CREDENTIALS_FILE"
fi

export AWS_MAX_ATTEMPTS="${S3_MAX_ATTEMPTS:-8}"
export AWS_RETRY_MODE="${S3_RETRY_MODE:-standard}"
export AWS_DEFAULT_REGION="${S3_REGION:-us-west-1}"
