#! /bin/sh

set -eu

cd "$(dirname "$0")"

if [ -z "${SCHEDULE:-}" ]; then
  # One-shot mode (e.g. Kubernetes CronJob): the exit code of backup.sh is the
  # exit code of the container, so a failed backup or uptime ping fails the job.
  exec sh backup.sh
else
  exec go-cron "$SCHEDULE" /bin/sh backup.sh
fi
