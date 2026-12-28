##
## Copyright (c) 2026 The Johns Hopkins University Applied Physics
## Laboratory LLC.
##
## This file is part of the Asynchronous Network Management System (ANMS).
##
## Licensed under the Apache License, Version 2.0 (the "License");
## you may not use this file except in compliance with the License.
## You may obtain a copy of the License at
##     http://www.apache.org/licenses/LICENSE-2.0
## Unless required by applicable law or agreed to in writing, software
## distributed under the License is distributed on an "AS IS" BASIS,
## WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
## See the License for the specific language governing permissions and
## limitations under the License.
##
## This work was performed for the Jet Propulsion Laboratory, California
## Institute of Technology, sponsored by the United States Government under
## the prime contract 80NM0018D0004 between the Caltech and NASA under
## subcontract 1658085.
##

# The base image is just RHEL-9 OS with configuration for all ANMS containers.
#
FROM registry.access.redhat.com/ubi9/ubi:9.2 AS anms-base

# ----- optional internal CA -------------------------------------------------
ARG INTERNAL_CERT_URL           # <-- build‑time variable
RUN if [ -n "$INTERNAL_CERT_URL" ]; then \
        echo "🔐 Pulling internal root‑CA from $INTERNAL_CERT_URL …" && \
        curl -fsSL "$INTERNAL_CERT_URL" \
          -o /etc/pki/ca-trust/source/anchors/internal-root-ca.crt && \
        update-ca-trust && \
        echo "✅ Internal root CA added"; \
    else \
        echo "⚙️  INTERNAL_CERT_URL not set – skipping internal CA import"; \
    fi
# ---------------------------------------------------------------------------

ENV PIP_CERT=/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem
ENV PIP_DEFAULT_TIMEOUT=300

# Explicit User (top of file to avoid conflicts down the line with IDs)
ENV APP_USER=anms
RUN groupadd -r -g 99 "${APP_USER}" && \
    useradd -m -r -g "${APP_USER}" -u 99 "${APP_USER}"


# This image includes common libraries used by the aricodec and anms-core
# containers.
# Sets environment:
#  PY_WHEEL_DIR to local PIP wheel search path
#
FROM anms-base AS dtnma-acelib

# Install System Level Dependencies
RUN --mount=type=cache,target=/var/cache/yum \
    dnf -y install --setopt=install_weak_deps=False \
    gcc-c++ python-devel python3-pip python3-wheel python3-setuptools iputils && \
    dnf clean all

# Use specific OS python version
ENV PIP=pip3
ENV PYTHON=python3
# Submodules with dependencies
ENV PY_WHEEL_DIR=/usr/local/lib/wheels

RUN --mount=type=cache,target=/root/.cache/pip \
    "${PIP}" install --upgrade 'pip~=24.0' 'pip-tools==7.5.3'

COPY deps/dtnma-ace /usr/src/dtnma-ace
RUN --mount=type=cache,target=/root/.cache/pip \
    "${PIP}" wheel /usr/src/dtnma-ace -w "${PY_WHEEL_DIR}" --no-deps

COPY deps/dtnma-camp /usr/src/dtnma-camp
RUN --mount=type=cache,target=/root/.cache/pip \
    "${PIP}" wheel /usr/src/dtnma-camp -w "${PY_WHEEL_DIR}" --no-deps

COPY deps/dtnma-adms /usr/src/dtnma-adms


# This is a postgres stateful database with data definition startup SQL scripts
FROM docker.io/library/postgres:18 AS anms-sql

# Grafana DB Creation (can't setup second DB via env variable)
COPY grafana/create_grafana_db.sql /docker-entrypoint-initdb.d/

# ANMS Table Setup
COPY deps/anms_db_tables/*.sql /docker-entrypoint-initdb.d/
COPY deps/dtnma-tools/refdb-sql/postgres/Database_Scripts/*.sql /docker-entrypoint-initdb.d/

# This is used for testing, it is easier to delete the amp_agent after inserting it using adm_amp_agent.sql instead of removing the script since other scripts are also relying on amp_agent
# COPY postgres/Database_Scripts/Routines/amp_agent_delete.sql /docker-entrypoint-initdb.d/31-amp_agent_delete.sql

HEALTHCHECK --start-period=10s --interval=10s --timeout=5s --retries=5 \
    CMD ["pg_isready", "-U", "healthcheck"]


# The yarn-base image is used by prep_packages script externally
FROM anms-base AS yarn-base
ENV NODE_OPTIONS=--use-openssl-ca

# Install System Level Dependencies
# Yarn cannot be installed via RPM because of FIPS-mode restrictions
# RUN curl -fsSL https://rpm.nodesource.com/setup_22.x | bash -
ADD --checksum=sha256:5192f79bed2ba67a3d8f7c680b029b827efa1ef7332a84d08e9e31a94e599734 https://rpm.nodesource.com/setup_22.x /tmp/setup_22.x
RUN bash /tmp/setup_22.x && \
    rm /tmp/setup_22.x
RUN --mount=type=cache,target=/var/cache/yum \
    dnf install -y --setopt=install_weak_deps=False nodejs && \
    dnf clean all && \
    npm config set cafile "${PIP_CERT}"


# Actual installation
FROM yarn-base AS anms-ui
ENV APP_WORK_DIR=/opt/node_app
ENV PM2_HOME="${APP_WORK_DIR}/.pm2"

ARG BUILD_VERSION=unknown
ARG BUILD_DATE=unknown
ENV BUILD_VERSION=$BUILD_VERSION
ENV BUILD_DATE=$BUILD_DATE

# Install NodeJS Global Dependencies
RUN --mount=type=cache,uid=99,gid=99,target=/home/${APP_USER}/.npm \
    npm install --ignore-scripts --global pm2@7.0.4

# Remaining commands as this user
USER "${APP_USER}":"${APP_USER}"


# Install Angular UI and Server Dependencies
COPY --chown="${APP_USER}":"${APP_USER}" anms-ui/ "${APP_WORK_DIR}"/
WORKDIR "${APP_WORK_DIR}"
RUN ./modify_version.sh

WORKDIR "${APP_WORK_DIR}/server"
RUN --mount=type=cache,uid=99,gid=99,target=/home/"${APP_USER}"/.npm \
    npm ci --ignore-scripts --omit=dev

WORKDIR "${APP_WORK_DIR}"
# NOTE: npm i line is provided for developer usage when updating package-lock.json
RUN --mount=type=cache,uid=99,gid=99,target=/home/"${APP_USER}"/.npm \
    npm i --ignore-scripts && \
    npm run build && \
    npm prune --omit=dev
    
RUN --mount=type=cache,uid=99,gid=99,target=/home/"${APP_USER}"/.npm \
   npm ci --ignore-scripts

# Clean any old release dir and copy Angular browser build into it
RUN rm -rf "${APP_WORK_DIR}"/server/release && \
    mkdir -p "${APP_WORK_DIR}"/server/release && \
    cp -R "${APP_WORK_DIR}"/dist/anms-ui/browser/* "${APP_WORK_DIR}"/server/release/

# for updating config.yaml
COPY --chmod=755 anms-ui/docker-entrypoint.sh /usr/local/bin/docker-entrypoint
ENTRYPOINT ["docker-entrypoint"]

# Tune Final Settings
WORKDIR "${APP_WORK_DIR}"

CMD ["pm2-docker", "process.yml", "--env", "production"]
EXPOSE 9030

HEALTHCHECK --start-period=10s --interval=60s --timeout=10s --retries=20 \
    CMD ["pm2", "pid", "anms"]

# Local grafana configuration
#
FROM docker.io/grafana/grafana:12.3.11 AS grafana

USER root
# ----- optional internal CA -------------------------------------------------
ARG INTERNAL_CERT_URL           # <-- build‑time variable
RUN if [ -n "$INTERNAL_CERT_URL" ]; then \
        echo "🔐 Pulling internal root‑CA from $INTERNAL_CERT_URL …" && \
        mkdir -p /usr/local/share/ca-certificates && \
        curl -fSL "$INTERNAL_CERT_URL" \
          -o /usr/local/share/ca-certificates/internal-root-ca.crt && \
        update-ca-certificates && \
        echo "✅ Internal root CA added"; \
    else \
        echo "⚙️  INTERNAL_CERT_URL not set – skipping internal CA import"; \
    fi
# ---------------------------------------------------------------------------

USER grafana

COPY grafana/provisioning /etc/grafana/provisioning
COPY grafana/grafana.ini /etc/grafana/grafana.ini


# Embed configuration for the broker in the image
#
FROM docker.io/library/eclipse-mosquitto:2.0 AS mqtt-broker

COPY mqtt-broker/mosquitto.conf /mosquitto/config/mosquitto.conf

EXPOSE 1883

HEALTHCHECK --start-period=5s --interval=10s --timeout=1s --retries=5 \
    CMD ["mosquitto_sub", "-t", "$SYS/broker/version", "-C", "1"]


# Transcoder uses the local MQTT broker for all IPC
#
FROM dtnma-acelib AS transcoder

ENV APP_WORK_DIR=/opt/app

# Copy over all required content (source, data, etc.)
COPY --chown="${APP_USER}":"${APP_USER}" transcoder "${APP_WORK_DIR}"
# Install all python dependencies
RUN --mount=type=cache,target=/root/.cache/pip \
    "${PIP}" install -r "${APP_WORK_DIR}"/requirements.txt

# Tune Final Settings
WORKDIR "${APP_WORK_DIR}"

# Persist Docker Container
COPY --chmod=755 transcoder/docker-entrypoint.sh /usr/local/bin/
# Remaining commands as this user
USER "${APP_USER}":"${APP_USER}"
CMD ["/usr/local/bin/docker-entrypoint.sh"]


# The runtime requires these environment variables:
# MQTT_HOST referencing the DNS name of the MQTT broker
# DB_URI referencing the sqlalchemy URI for the DNS name of a PostgreSQL server
#
FROM dtnma-acelib AS aricodec

ENV APP_WORK_DIR=/usr/local/src/aricodec
WORKDIR "${APP_WORK_DIR}"
# Requirement of main package
COPY aricodec/pyproject.toml ./
RUN --mount=type=cache,target=/root/.cache/pip \
    mkdir src && \
    pip-compile --find-links "${PY_WHEEL_DIR}" pyproject.toml -vv && \
    "${PIP}" install -r requirements.txt

# Actual main package
COPY aricodec/src ./src
RUN --mount=type=cache,target=/root/.cache/pip \
    "${PIP}" install .

COPY --chmod=755 aricodec/docker-entrypoint.sh /usr/local/bin/
ENV SQLALCHEMY_SILENCE_UBER_WARNING=1
# Remaining commands as the local user
USER "${APP_USER}"
CMD ["/usr/local/bin/docker-entrypoint.sh"]


# The runtime requires these environment variables:
# DB_HOST referencing the DNS name of a PostgreSQL server
# DB_USERNAME and DB_PASSWORD for optional authentication
# DB_NAME for the database schema to use
#
FROM dtnma-acelib AS anms-core

ARG BUILD_VERSION=unknown
ARG BUILD_DATE=unknown
ENV BUILD_VERSION=$BUILD_VERSION
ENV BUILD_DATE=$BUILD_DATE

ENV APP_WORK_DIR=/usr/src/anms-core
WORKDIR "${APP_WORK_DIR}"
# Requirement of main module
COPY anms-core/pyproject.toml .
RUN --mount=type=cache,target=/root/.cache/pip \
    pip-compile --find-links "${PY_WHEEL_DIR}" pyproject.toml && \
    "${PIP}" install  --ignore-installed  -r requirements.txt
# Actual main package
COPY anms-core/anms "${APP_WORK_DIR}"/anms
RUN --mount=type=cache,target=/root/.cache/pip \
    "${PIP}" install "${APP_WORK_DIR}"

RUN mkdir -p /usr/local/share/ace && \
    cp -R /usr/src/dtnma-adms /usr/local/share/ace/adms

RUN mkdir -p /usr/local/share/anms
RUN touch /usr/local/share/anms/alerts.json
RUN chmod g+w  /usr/local/share/anms/alerts.json

# adding extra ADMS added before build
COPY anms-core/extra_adms /usr/local/share/ace/adms

RUN setcap cap_net_raw=ep /usr/bin/ping
COPY --chmod=755 anms-core/docker-entrypoint.sh /usr/local/bin/
# Remaining commands as the local user
USER "${APP_USER}"
CMD ["/usr/local/bin/docker-entrypoint.sh"]
EXPOSE 5555/tcp

HEALTHCHECK --start-period=10s --interval=60s --timeout=10s --retries=20 \
    CMD ["curl", "-sq", "-o/dev/null", "http://localhost:5555/version"]

# Run anms-core unit tests in a separate build target so they are not included
# in the runtime image.
FROM anms-core AS anms-core-test

COPY --chown="${APP_USER}":"${APP_USER}" anms-core/test "${APP_WORK_DIR}"/test
RUN OPENSEARCH_INITIAL_ADMIN_PASSWORD=test-password \
    python3 -m unittest discover -s test -v

# for anms-core integration test
FROM yarn-base AS anms-core-integration

# Install node+yarn from upstream
RUN npm install --ignore-scripts -g newman@6.2.2

COPY anms-core/integration_test /root/
WORKDIR /root
CMD ["./run_test.sh"]


# Build on more permissive CentOS image
# Run on RHEL UBI image
FROM quay.io/centos/centos:stream9 AS reftools-buildenv-base

# ----- optional internal CA -------------------------------------------------
ARG INTERNAL_CERT_URL           # <-- build‑time variable
RUN if [ -n "$INTERNAL_CERT_URL" ]; then \
        echo "🔐 Pulling internal root‑CA from $INTERNAL_CERT_URL …" && \
        curl -fsSL "$INTERNAL_CERT_URL" \
          -o /etc/pki/ca-trust/source/anchors/internal-root-ca.crt && \
        update-ca-trust && \
        echo "✅ Internal root CA added"; \
    else \
        echo "⚙️  INTERNAL_CERT_URL not set – skipping internal CA import"; \
    fi

# ---------------------------------------------------------------------------
ENV PIP_CERT=/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem
ENV PIP_DEFAULT_TIMEOUT=300
ENV GIT_EXECUTABLE=git

RUN --mount=type=cache,target=/var/cache/yum \
    dnf install -y --setopt=install_weak_deps=False epel-release 'dnf-command(config-manager)' && \
    crb enable && \
    dnf clean all
RUN --mount=type=cache,target=/var/cache/yum \
    dnf install -y --setopt=install_weak_deps=False \
        gcc g++ patch \
        cmake ninja-build ruby pkg-config \
        flex libfl-static bison pcre2-devel \
        civetweb civetweb-devel openssl-devel \
        cjson-devel libpq-devel systemd-devel git && \
    dnf clean all && \
    echo "/usr/local/lib64" >/etc/ld.so.conf.d/local.conf && \
    ldconfig

COPY deps/dtnma-tools/deps/QCBOR /usr/local/src/nm/deps/QCBOR
COPY deps/dtnma-tools/deps/qcbor-increase-depth.patch /usr/local/src/nm/deps/

RUN cd /usr/local/src/nm/deps/QCBOR && \
    patch -p1 </usr/local/src/nm/deps/qcbor-increase-depth.patch && \
    cmake -S . -B build \
        -DCMAKE_BUILD_TYPE=Debug \
        -DBUILD_SHARED_LIBS=YES && \
    cmake --build build && \
    cmake --install build && \
    ldconfig && \
    rm -rf build

COPY deps/dtnma-tools/deps/mlib /usr/local/src/nm/deps/mlib
RUN cd /usr/local/src/nm/deps/mlib && \
    make -j$(nproc) && \
    make install && \
    ldconfig && \
    make -j$(nproc) clean

COPY deps/dtnma-tools/deps/timespec /usr/local/src/nm/deps/timespec
COPY deps/dtnma-tools/deps/timespec-CMakeLists.txt /usr/local/src/nm/deps/timespec/CMakeLists.txt
RUN cd /usr/local/src/nm/deps/timespec && \
    cmake -S . -B build \
        -DCMAKE_BUILD_TYPE=Debug && \
    cmake --build build && \
    cmake --install build && \
    ldconfig && \
    rm -rf build


# REFDM only without ION
FROM reftools-buildenv-base AS reftools-buildenv-refdm

# Install under /usr/local and keep build artifacts for debuginfo
COPY deps/dtnma-tools/deps /usr/local/src/nm/deps
COPY deps/dtnma-tools/cmake /usr/local/src/nm/cmake
COPY deps/dtnma-tools/src /usr/local/src/nm/src
COPY deps/dtnma-tools/CMakeLists.txt /usr/local/src/nm/
RUN cd /usr/local/src/nm && \
    cmake -S . -B build/default \
      -DCMAKE_BUILD_TYPE=Debug \
      -DBUILD_AGENT=OFF \
      -DBUILD_ION_PROXY=OFF \
      -DTRANSPORT_UNIX_SOCKET=OFF \
      -DTRANSPORT_PROXY_SOCKET=ON \
      -DTRANSPORT_ION_BP=OFF \
      -DBUILD_UNITTEST=OFF \
      -DBUILD_DOCS_API=OFF -DBUILD_DOCS_MAN=OFF \
      -G Ninja && \
    cmake --build build/default && \
    cmake --install build/default && \
    ldconfig


# Runtime image for REFDM
FROM anms-base AS amp-manager

RUN --mount=type=cache,target=/var/cache/yum \
    dnf install -y --setopt=install_weak_deps=False https://download.fedoraproject.org/pub/epel/epel-release-latest-9.noarch.rpm && \
    crb enable && \
    dnf install -y --setopt=install_weak_deps=False \
        pcre2 civetweb openssl-libs cjson libpq && \
    dnf clean all

COPY --from=reftools-buildenv-refdm /usr/local /usr/local
RUN echo "/usr/local/lib64" >>/etc/ld.so.conf.d/local.conf && \
    ldconfig

CMD ["sh", "-c", "refdm-proxy -l ${DTNMA_LOGLEVEL} -a ${AMP_PROXY_SOCKET}"]
EXPOSE 8089/tcp

HEALTHCHECK --start-period=10s --interval=60s --timeout=60s --retries=20 \
    CMD ["curl", "-sq", "-o/dev/null", "http://localhost:8089/nm/api/"]
