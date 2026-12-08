ARG ALPINE_VERSION
FROM alpine:${ALPINE_VERSION}
ARG TARGETARCH
ARG PG_VERSION

ADD src/install.sh install.sh
RUN PG_VERSION=${PG_VERSION} TARGETARCH=${TARGETARCH} sh install.sh && rm install.sh

ENV POSTGRES_DATABASE=''
ENV POSTGRES_HOST=''
ENV POSTGRES_PORT=5432
ENV PGDUMP_EXTRA_OPTS=''
ENV S3_BUCKET=''
ENV S3_REGION='us-west-1'
ENV S3_ENDPOINT=''
ENV S3_S3V4='no'
ENV SCHEDULE=''
ENV BACKUP_KEEP_DAYS=''

# Writable paths. With these defaults a single writable mount at /tmp
# (e.g. an emptyDir) is enough to run with readOnlyRootFilesystem: true.
# GNUPGHOME defaults to $HOME/.gnupg.
ENV HOME=/tmp/home
ENV WORK_DIR=/tmp/work
ENV PYTHONDONTWRITEBYTECODE=1

WORKDIR /app
COPY src/run.sh src/env.sh src/backup.sh src/restore.sh ./

# 65534 = nobody. Numeric so that Kubernetes can verify runAsNonRoot.
USER 65534:65534

CMD ["sh", "run.sh"]
