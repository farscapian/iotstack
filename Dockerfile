# iotstack container image: runs the iotstack CLI without a native host install.
#
# Build (tags the image iotstack:<git_tag>, plus iotstack:latest):
#   scripts/docker-build.sh
#
# Run (see docs/docker.md for details):
#   docker run --rm -it --network host \
#     -v ~/.iotstack:/root/.iotstack \
#     -v /run/dbus:/run/dbus -v /run/avahi-daemon:/run/avahi-daemon \
#     --device /dev/ttyACM0 \
#     iotstack:<git_tag> update bleproxy
FROM ubuntu:24.04

ARG TARGETARCH
ARG IOTSTACK_VERSION=untagged
ARG IOTSTACK_GIT_COMMIT=unknown
ARG WEBSOCAT_VERSION=1.13.0

LABEL org.opencontainers.image.title="iotstack" \
      org.opencontainers.image.version="${IOTSTACK_VERSION}" \
      org.opencontainers.image.revision="${IOTSTACK_GIT_COMMIT}"

ENV DEBIAN_FRONTEND=noninteractive

# Runtime tools used by iotstack.sh and scripts/: mDNS discovery (avahi-utils),
# secrets (pass, gnupg), HA/JSON helpers (jq, curl, websocat), QR decode
# (zbar-tools), and toolchain prerequisites for esphome/platformio builds.
RUN apt-get update && apt-get install -y --no-install-recommends \
        avahi-utils ca-certificates curl dbus git gnupg jq lsof netcat-openbsd \
        openssl pass procps psmisc python3 python3-pip python3-venv \
        build-essential zbar-tools \
    && rm -rf /var/lib/apt/lists/*

# websocat (Home Assistant WebSocket API): static release binary.
RUN case "${TARGETARCH:-amd64}" in \
        amd64) arch=x86_64 ;; \
        arm64) arch=aarch64 ;; \
        *) echo "unsupported arch: ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
    && curl -fsSL -o /usr/local/bin/websocat \
        "https://github.com/vi/websocat/releases/download/v${WEBSOCAT_VERSION}/websocat.${arch}-unknown-linux-musl" \
    && chmod +x /usr/local/bin/websocat

# esphome venv at the location setup.sh uses and config.sh falls back to.
ENV HOME=/root
RUN python3 -m venv /root/.local/esphome/venv \
    && /root/.local/esphome/venv/bin/pip install --no-cache-dir --upgrade pip \
    && /root/.local/esphome/venv/bin/pip install --no-cache-dir esphome esp-idf-nvs-partition-gen
ENV PATH="/root/.local/esphome/venv/bin:${PATH}"

# Same secret-store layout setup.sh configures via ~/.bashrc.
ENV GNUPGHOME=/root/.iotstack/.gnupg \
    PASSWORD_STORE_DIR=/root/.iotstack/.pass \
    IOTSTACK_GIT_COMMIT=${IOTSTACK_GIT_COMMIT}

# All iotstack scripts. State (~/.iotstack: env files, keys, pass store, build
# cache, logs) lives outside the image -- mount it at /root/.iotstack.
WORKDIR /opt/iotstack
COPY . /opt/iotstack
RUN ln -s /root/.iotstack /opt/iotstack/yamls/.iotstack \
    && ln -s /opt/iotstack/iotstack.sh /usr/local/bin/iotstack \
    && mkdir -p /root/.iotstack

ENTRYPOINT ["iotstack"]
CMD ["--help"]
