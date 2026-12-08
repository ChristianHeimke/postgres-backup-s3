# Introduction
This project provides Docker images to periodically back up a PostgreSQL database to AWS S3, and to restore from the backup as needed.

# Usage
## Backup
```yaml
services:
  postgres:
    image: postgres:17
    environment:
      POSTGRES_USER: user
      POSTGRES_PASSWORD: password

  backup:
    image: loumaris/postgres-backup-s3:17
    environment:
      SCHEDULE: '@weekly'     # optional
      BACKUP_KEEP_DAYS: 7     # optional
      GPG_PUBLIC_KEY: /path/to/public.key  # optional
      PING_UPTIME_URL: https://.... # optional uptimerobot heartbeat url
      S3_REGION: region
      S3_ACCESS_KEY_ID: key
      S3_SECRET_ACCESS_KEY: secret
      S3_BUCKET: my-bucket
      S3_PREFIX: backup
      POSTGRES_HOST: postgres
      POSTGRES_DATABASE: dbname
      POSTGRES_USER: user
      POSTGRES_PASSWORD: password
```

- Images are tagged by the major PostgreSQL version supported: `14`, `15`, `16`, `17`, or `18`. Use the tag matching your server version (pg_restore must not be older than the dump). These tags move with every build (including a nightly rebuild).
- For reproducible deployments use an immutable tag or a digest:
  - `<pg>-sha-<commit>` (e.g. `17-sha-1a2b3c4`) for every build,
  - `<pg>-<YYYYMMDD>` (e.g. `17-20261208`) for the nightly rebuild,
  - `<pg>-<version>` (e.g. `17-1.2.0`) for releases (git tag `v1.2.0`),
  - or `loumaris/postgres-backup-s3@sha256:...` (the digest of every build is listed in the GitHub Actions run summary).
- The `SCHEDULE` variable determines backup frequency. See go-cron schedules documentation [here](http://godoc.org/github.com/robfig/cron#hdr-Predefined_schedules). Omit to run the backup immediately and then exit.
- If `GPG_PUBLIC_KEY` is provided, the backup will be encrypted using GPG.
- Run `docker exec <container name> sh backup.sh` to trigger a backup ad-hoc.
- If `BACKUP_KEEP_DAYS` is set, backups older than this many days will be deleted from S3.
- Set `S3_ENDPOINT` if you're using a non-AWS S3-compatible storage provider.
- If `PING_UPTIME_URL` is set, it is requested after a successful backup. The result is logged (only scheme and host of the URL, the token is not logged). If the ping fails, `backup.sh` exits with the `wget` exit code, so a Kubernetes Job / CronJob is marked as failed. `PING_TIMEOUT` (seconds, default `30`) sets the request timeout.

### Credentials from files (`*_FILE`)

As with the official Postgres image, these variables can be read from a file by appending `_FILE`,
e.g. a mounted Kubernetes secret: `POSTGRES_USER`, `POSTGRES_PASSWORD`, `S3_ACCESS_KEY_ID`,
`S3_SECRET_ACCESS_KEY`, `PASSPHRASE`, `PING_UPTIME_URL`. Setting both `VAR` and `VAR_FILE` is an error.

The scripts do not pass secrets to child processes via the environment: the Postgres password is
written to a temporary pgpass file and the S3 keys to a temporary AWS credentials file (both mode
`0600`, deleted after each run).

### Non-root / read-only root filesystem

The image runs as `nobody` (UID/GID `65534`) and only writes to these paths:

| Variable    | Default            | Used for                                  |
|-------------|--------------------|-------------------------------------------|
| `HOME`      | `/tmp/home`        | home directory                            |
| `GNUPGHOME` | `$HOME/.gnupg`     | GPG keyring                               |
| `WORK_DIR`  | `/tmp/work`        | dump files, temporary credentials, config |

With the defaults a single `emptyDir` at `/tmp` is enough:

```yaml
spec:
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    fsGroup: 65534
  containers:
    - name: backup
      image: loumaris/postgres-backup-s3:17-sha-1a2b3c4
      securityContext:
        readOnlyRootFilesystem: true
        allowPrivilegeEscalation: false
        capabilities:
          drop: ["ALL"]
      env:
        - name: POSTGRES_PASSWORD_FILE
          value: /secrets/postgres-password
        - name: S3_SECRET_ACCESS_KEY_FILE
          value: /secrets/s3-secret-access-key
        # ...
      volumeMounts:
        - { name: tmp, mountPath: /tmp }
        - { name: secrets, mountPath: /secrets, readOnly: true }
  volumes:
    - name: tmp
      emptyDir: {}
    - name: secrets
      secret:
        secretName: postgres-backup
        defaultMode: 0440
```

Files mounted into the container (secrets, `GPG_PUBLIC_KEY`, `PGSSLKEY`, ...) must be readable by UID
65534 (e.g. via `fsGroup`). libpq accepts an SSL key owned by root only with mode `0640` or stricter.

### IONOS Example ENV

If you want to use ionos s3 storage, you need to set the following variables:

```
S3_SECRET_ACCESS_KEY=<your s3 secret>
S3_ACCESS_KEY_ID=<your s3 access key>
S3_REGION=s3-eu-central-1
S3_ENDPOINT=https://s3-eu-central-1.ionoscloud.com
S3_BUCKET=<your bucket name>
```

### postgres ssl configuration

if your postgres server is using ssl, you need to set the following variables:

```
PGSSLMODE=require
PGSSLKEY=/mnt/psql/postgres.key
PGSSLCERT=/mnt/psql/postgres.crt
```
(please update the path to the certifcates).

## Restore
> **WARNING:** DATA LOSS! All database objects contained in the backup are dropped and re-created.

```sh
docker exec <container name> sh restore.sh --list                    # list backups (oldest first)
docker exec <container name> sh restore.sh                           # restore the latest backup
docker exec <container name> sh restore.sh 2026-12-08T08:11:28       # restore by timestamp
docker exec <container name> sh restore.sh mydb_2026-12-08T08:11:28.dump.gpg  # restore by file name
```

- Only backups of `POSTGRES_DATABASE` in `S3_BUCKET`/`S3_PREFIX` are considered.
- Encrypted backups (`*.dump.gpg`) are detected by their file name. Set `GPG_PRIVATE_KEY` to the path
  of the private key (e.g. a mounted secret) and, if the key is protected, `PASSPHRASE` or `PASSPHRASE_FILE`.
- `PGRESTORE_EXTRA_OPTS` is passed to `pg_restore`, e.g. `--no-owner --no-privileges` when restoring
  as a different user, or `--single-transaction --exit-on-error` for all-or-nothing restores.
- The script exits with a non-zero code if the backup is not found or the download, decryption or
  `pg_restore` fails. `pg_restore` also fails on single object errors (e.g. missing roles); its output
  shows which objects are affected.
- In Kubernetes, run the restore as a one-off Job with the same image, env and secrets as the backup
  and the command `sh restore.sh [<timestamp>]`.

# Development
## Build the image locally
`PG_VERSION` selects the Postgres client, `ALPINE_VERSION` must be a release that ships `postgresql<PG_VERSION>-client`. See [`build-and-push-images.yml`](.github/workflows/build-and-push-images.yml) for the current mapping.
```sh
DOCKER_BUILDKIT=1 docker build --build-arg ALPINE_VERSION=3.23 --build-arg PG_VERSION=17 .
```
## Run a simple test environment with Docker Compose
```sh
cp template.env .env
# fill out your secrets/params in .env
docker compose up -d
```

# Acknowledgements
This project is a fork and re-structuring of @schickling's [postgres-backup-s3](https://github.com/schickling/dockerfiles/tree/master/postgres-backup-s3) and [postgres-restore-s3](https://github.com/schickling/dockerfiles/tree/master/postgres-restore-s3).

## Fork goals
These changes would have been difficult or impossible merge into @schickling's repo or similarly-structured forks.
  - dedicated repository
  - automated builds
  - support multiple PostgreSQL versions
  - backup and restore with one image

## Other changes and features
  - some environment variables renamed or removed
  - uses `pg_dump`'s `custom` format (see [docs](https://www.postgresql.org/docs/10/app-pgdump.html))
  - drop and re-create all database objects on restore
  - backup blobs and all schemas by default
  - no Python 2 dependencies
  - filter backups on S3 by database name
  - support encrypted (password-protected) backups
  - support for restoring from a specific backup by timestamp
  - support for auto-removal of old backups
