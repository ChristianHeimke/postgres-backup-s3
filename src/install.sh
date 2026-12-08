#! /bin/sh

set -eux
set -o pipefail

apk update

# install pg_dump / pg_restore of the requested major version
: "${PG_VERSION:?PG_VERSION build arg is required}"
apk add "postgresql${PG_VERSION}-client"
pg_dump --version | grep -q " ${PG_VERSION}\."

# install gpg
apk add gnupg

apk add python3

# awscli in its own venv (Alpine >= 3.19 forbids system-wide pip installs, PEP 668)
python3 -m venv /opt/awscli
/opt/awscli/bin/pip install --no-cache-dir awscli==1.36.40
ln -s /opt/awscli/bin/aws /usr/local/bin/aws

# install go-cron
apk add curl
curl -L https://github.com/ivoronin/go-cron/releases/download/v0.0.5/go-cron_0.0.5_linux_${TARGETARCH}.tar.gz -O
tar xvf go-cron_0.0.5_linux_${TARGETARCH}.tar.gz
rm go-cron_0.0.5_linux_${TARGETARCH}.tar.gz
mv go-cron /usr/local/bin/go-cron
chmod 755 /usr/local/bin/go-cron
apk del curl


# cleanup
rm -rf /var/cache/apk/*
