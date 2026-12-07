# syntax=docker/dockerfile:1

ARG ELIXIR_IMAGE=elixir:1.19.5-otp-28-slim
ARG CODEX_VERSION=0.174.0
ARG CODEX_AMD64_SHA256=f724403204e9c42ce4d4f7d4a3de15b1d7aadb267cd0dd86e1f8d6e6da54aca1
ARG CODEX_ARM64_SHA256=0e9d1672dababe7ff0acdb78126d44faefaba7481805e7f1adad6f96e371275f
ARG CODEX_CODE_MODE_AMD64_SHA256=9cdd310f36f72e7cab61856a9e21820512235bd41923eab1f86cf73623d11e74
ARG CODEX_CODE_MODE_ARM64_SHA256=3aa036ef5704bd69b6a879a2cd660269fb34419423773fbbe0fe491109b25198
ARG MISE_VERSION=2025.8.16
ARG SYMPHONY_EMBED_CODEX=true

FROM ${ELIXIR_IMAGE} AS toolchain

ARG APT_DEBIAN_MIRROR
ARG APT_SECURITY_MIRROR
ARG MISE_VERSION
ARG TARGETARCH

ENV MISE_DATA_DIR=/opt/mise \
    PATH=/opt/mise/shims:/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin

RUN if [ -n "$APT_DEBIAN_MIRROR" ]; then \
      find /etc/apt -type f \( -name '*.list' -o -name '*.sources' \) -exec sed -i "s|http://deb.debian.org/debian|${APT_DEBIAN_MIRROR}|g" {} +; \
    fi \
  && if [ -n "$APT_SECURITY_MIRROR" ]; then \
      find /etc/apt -type f \( -name '*.list' -o -name '*.sources' \) -exec sed -i "s|http://deb.debian.org/debian-security|${APT_SECURITY_MIRROR}|g; s|http://security.debian.org/debian-security|${APT_SECURITY_MIRROR}|g" {} +; \
    fi \
  && apt-get update && apt-get install -y --no-install-recommends \
    bash build-essential ca-certificates curl git make openssh-client ripgrep \
  && rm -rf /var/lib/apt/lists/* \
  && case "$TARGETARCH" in amd64) mise_arch=x64 ;; arm64) mise_arch=arm64 ;; *) exit 1 ;; esac \
  && curl --fail --location --silent --show-error \
    "https://github.com/jdx/mise/releases/download/v${MISE_VERSION}/mise-v${MISE_VERSION}-linux-${mise_arch}.tar.gz" \
    | tar --extract --gzip --directory /usr/local/bin --strip-components=2 mise/bin/mise \
  && mise link erlang@28 /usr/local \
  && mise link elixir@1.19.5-otp-28 /usr/local \
  && mise reshim

FROM toolchain AS codex

ARG CODEX_VERSION
ARG CODEX_AMD64_SHA256
ARG CODEX_ARM64_SHA256
ARG CODEX_CODE_MODE_AMD64_SHA256
ARG CODEX_CODE_MODE_ARM64_SHA256
ARG TARGETARCH

RUN case "$TARGETARCH" in \
      amd64) codex_target=x86_64-unknown-linux-musl; codex_sha256="$CODEX_AMD64_SHA256"; codex_code_mode_sha256="$CODEX_CODE_MODE_AMD64_SHA256" ;; \
      arm64) codex_target=aarch64-unknown-linux-musl; codex_sha256="$CODEX_ARM64_SHA256"; codex_code_mode_sha256="$CODEX_CODE_MODE_ARM64_SHA256" ;; \
      *) echo "unsupported Codex TARGETARCH: $TARGETARCH" >&2; exit 1 ;; \
    esac \
  && codex_archive="codex-${codex_target}.tar.gz" \
  && curl --fail --location --silent --show-error \
    "https://github.com/openai/codex/releases/download/rust-v${CODEX_VERSION}/${codex_archive}" \
    --output "/tmp/${codex_archive}" \
  && printf '%s  %s\n' "$codex_sha256" "/tmp/${codex_archive}" | sha256sum --check --strict \
  && tar --extract --gzip --file "/tmp/${codex_archive}" --directory /tmp \
  && install -m 755 "/tmp/codex-${codex_target}" /usr/local/bin/codex \
  && codex_code_mode_archive="codex-code-mode-host-${codex_target}.tar.gz" \
  && curl --fail --location --silent --show-error \
    "https://github.com/openai/codex/releases/download/rust-v${CODEX_VERSION}/${codex_code_mode_archive}" \
    --output "/tmp/${codex_code_mode_archive}" \
  && printf '%s  %s\n' "$codex_code_mode_sha256" "/tmp/${codex_code_mode_archive}" | sha256sum --check --strict \
  && tar --extract --gzip --file "/tmp/${codex_code_mode_archive}" --directory /tmp \
  && install -m 755 "/tmp/codex-code-mode-host-${codex_target}" /usr/local/bin/codex-code-mode-host

FROM toolchain AS worker

ARG APT_DEBIAN_MIRROR
ARG APT_SECURITY_MIRROR

RUN if [ -n "$APT_DEBIAN_MIRROR" ]; then \
      find /etc/apt -type f \( -name '*.list' -o -name '*.sources' \) -exec sed -i "s|http://deb.debian.org/debian|${APT_DEBIAN_MIRROR}|g" {} +; \
    fi \
  && if [ -n "$APT_SECURITY_MIRROR" ]; then \
      find /etc/apt -type f \( -name '*.list' -o -name '*.sources' \) -exec sed -i "s|http://deb.debian.org/debian-security|${APT_SECURITY_MIRROR}|g; s|http://security.debian.org/debian-security|${APT_SECURITY_MIRROR}|g" {} +; \
    fi

RUN apt-get update && apt-get install -y --no-install-recommends \
    bash \
    ca-certificates \
    gh \
    git \
    openssh-server \
    python3 \
    ripgrep \
  && rm -rf /var/lib/apt/lists/* \
  && useradd --create-home --shell /bin/bash symphony \
  && git config --system credential.https://github.com.helper '!gh auth git-credential' \
  && git config --system url.https://github.com/.insteadOf 'git@github.com:' \
  && install -d -m 755 /run/sshd /workspace \
  && install -d -o symphony -g symphony -m 700 /home/symphony/.ssh /home/symphony/.codex \
  && install -d -o symphony -g symphony /workspace/.cache \
  && printf '%s\n' \
    'PasswordAuthentication no' \
    'PermitRootLogin no' \
    'PubkeyAuthentication yes' \
    'StrictModes no' \
    'AuthorizedKeysFile .ssh/authorized_keys' \
    'AcceptEnv *' \
    > /etc/ssh/sshd_config.d/symphony-worker.conf

RUN chown symphony:symphony /workspace

ENV HOME=/home/symphony \
    MIX_HOME=/workspace/.cache/mix \
    HEX_HOME=/workspace/.cache/hex \
    MISE_CACHE_DIR=/workspace/.cache/mise \
    XDG_CACHE_HOME=/workspace/.cache

COPY --from=codex /usr/local/bin/codex /usr/local/bin/codex
COPY --from=codex /usr/local/bin/codex-code-mode-host /usr/local/bin/codex-code-mode-host

EXPOSE 22
CMD ["/usr/sbin/sshd", "-D", "-e"]

FROM toolchain AS build

ARG APT_DEBIAN_MIRROR
ARG APT_SECURITY_MIRROR
ARG HEX_MIRROR_URL

ENV MIX_ENV=prod
WORKDIR /app

RUN if [ -n "$APT_DEBIAN_MIRROR" ]; then \
      find /etc/apt -type f \( -name '*.list' -o -name '*.sources' \) -exec sed -i "s|http://deb.debian.org/debian|${APT_DEBIAN_MIRROR}|g" {} +; \
    fi \
  && if [ -n "$APT_SECURITY_MIRROR" ]; then \
      find /etc/apt -type f \( -name '*.list' -o -name '*.sources' \) -exec sed -i "s|http://deb.debian.org/debian-security|${APT_SECURITY_MIRROR}|g; s|http://security.debian.org/debian-security|${APT_SECURITY_MIRROR}|g" {} +; \
    fi

RUN mix local.hex --force && mix local.rebar --force
RUN if [ -n "$HEX_MIRROR_URL" ]; then mix hex.config mirror_url "$HEX_MIRROR_URL"; fi

COPY mix.exs mix.lock ./
COPY config ./config
RUN mix deps.get --only prod
RUN mix deps.compile

COPY lib ./lib
COPY priv ./priv

RUN mix compile --warnings-as-errors \
  && mix release symphony --path /release

FROM toolchain AS symphony-base

ARG APT_DEBIAN_MIRROR
ARG APT_SECURITY_MIRROR

ENV HOME=/home/symphony \
    GH_CONFIG_DIR=/home/symphony/.config/gh \
    MIX_HOME=/data/workspaces/.cache/mix \
    HEX_HOME=/data/workspaces/.cache/hex \
    MISE_CACHE_DIR=/data/workspaces/.cache/mise \
    XDG_CACHE_HOME=/data/workspaces/.cache \
    PORT=4000 \
    SYMPHONY_SERVER_HOST=0.0.0.0 \
    SYMPHONY_LOGS_ROOT=/data/logs \
    SYMPHONY_EXECUTION_MODE=centralized

WORKDIR /app

RUN if [ -n "$APT_DEBIAN_MIRROR" ]; then \
      find /etc/apt -type f \( -name '*.list' -o -name '*.sources' \) -exec sed -i "s|http://deb.debian.org/debian|${APT_DEBIAN_MIRROR}|g" {} +; \
    fi \
  && if [ -n "$APT_SECURITY_MIRROR" ]; then \
      find /etc/apt -type f \( -name '*.list' -o -name '*.sources' \) -exec sed -i "s|http://deb.debian.org/debian-security|${APT_SECURITY_MIRROR}|g; s|http://security.debian.org/debian-security|${APT_SECURITY_MIRROR}|g" {} +; \
    fi

RUN apt-get update && apt-get install -y --no-install-recommends \
    bash \
    ca-certificates \
    curl \
    gh \
    git \
    openssh-client \
    postgresql-client \
    ripgrep \
    sqlite3 \
  && rm -rf /var/lib/apt/lists/* \
  && useradd --uid 10001 --create-home --shell /bin/bash symphony \
  && git config --system credential.https://github.com.helper '!gh auth git-credential' \
  && git config --system url.https://github.com/.insteadOf 'git@github.com:' \
  && install -d -o symphony -g symphony \
    /data/logs \
    /data/workspaces \
    /data/workspaces/.cache \
    /home/symphony/.config/gh \
    /home/symphony/.ssh

ENV LANG=C.UTF-8

COPY --from=build --chown=symphony:symphony /release /app

USER symphony

VOLUME ["/data/logs", "/data/workspaces", "/home/symphony/.config/gh"]
EXPOSE 4000

HEALTHCHECK --interval=10s --timeout=5s --start-period=20s --retries=6 \
  CMD curl --fail --silent http://127.0.0.1:4000/health/ready >/dev/null || exit 1

CMD ["/app/bin/symphony", "start"]

FROM symphony-base AS symphony-false

FROM symphony-base AS symphony-true

USER root

ENV CODEX_HOME=/home/symphony/.codex

RUN install -d -o symphony -g symphony /home/symphony/.codex

COPY --from=codex /usr/local/bin/codex /usr/local/bin/codex
COPY --from=codex /usr/local/bin/codex-code-mode-host /usr/local/bin/codex-code-mode-host

USER symphony

VOLUME ["/home/symphony/.codex"]

FROM symphony-${SYMPHONY_EMBED_CODEX} AS symphony

FROM toolchain AS execution-worker

ARG APT_DEBIAN_MIRROR
ARG APT_SECURITY_MIRROR
ARG SYMPHONY_WORKER_IMAGE=unknown
ARG SYMPHONY_WORKER_SOURCE_REVISION=unknown

ENV HOME=/home/symphony \
    CODEX_HOME=/home/symphony/.codex \
    MIX_HOME=/worker/cache/mix \
    HEX_HOME=/worker/cache/hex \
    MISE_CACHE_DIR=/worker/cache/mise \
    XDG_CACHE_HOME=/worker/cache \
    SYMPHONY_ROLE=worker \
    SYMPHONY_WORKER_WORKSPACE_ROOT=/worker/workspaces \
    SYMPHONY_WORKER_CACHE_ROOT=/worker/cache \
    SYMPHONY_WORKER_LOG_ROOT=/worker/logs \
    SYMPHONY_WORKER_IMAGE=${SYMPHONY_WORKER_IMAGE} \
    SYMPHONY_WORKER_SOURCE_REVISION=${SYMPHONY_WORKER_SOURCE_REVISION}

RUN if [ -n "$APT_DEBIAN_MIRROR" ]; then \
      find /etc/apt -type f \( -name '*.list' -o -name '*.sources' \) -exec sed -i "s|http://deb.debian.org/debian|${APT_DEBIAN_MIRROR}|g" {} +; \
    fi \
  && if [ -n "$APT_SECURITY_MIRROR" ]; then \
      find /etc/apt -type f \( -name '*.list' -o -name '*.sources' \) -exec sed -i "s|http://deb.debian.org/debian-security|${APT_SECURITY_MIRROR}|g" {} +; \
    fi \
  && apt-get update && apt-get install -y --no-install-recommends \
    gh \
  && rm -rf /var/lib/apt/lists/* \
  && useradd --uid 10002 --create-home --shell /bin/bash symphony \
  && git config --system credential.https://github.com.helper '!gh auth git-credential' \
  && git config --system url.https://github.com/.insteadOf 'git@github.com:' \
  && install -d -o symphony -g symphony /worker/workspaces /worker/cache /worker/logs /home/symphony/.codex

COPY --from=codex /usr/local/bin/codex /usr/local/bin/codex
COPY --from=codex /usr/local/bin/codex-code-mode-host /usr/local/bin/codex-code-mode-host
COPY --from=build --chown=symphony:symphony /release /app

USER symphony
WORKDIR /worker/workspaces
VOLUME ["/worker/workspaces", "/worker/cache", "/worker/logs", "/home/symphony/.codex"]
CMD ["/app/bin/symphony", "start"]
