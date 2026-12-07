FROM debian:bookworm-slim

ARG CODEX_VERSION
ARG CODEX_AMD64_SHA256
ARG CODEX_ARM64_SHA256
ARG CODEX_CODE_MODE_AMD64_SHA256
ARG CODEX_CODE_MODE_ARM64_SHA256
ARG TARGETARCH

RUN apt-get update && apt-get install -y --no-install-recommends \
    bash \
    ca-certificates \
    curl \
    git \
    openssh-server \
    python3 \
    ripgrep \
  && rm -rf /var/lib/apt/lists/*

RUN install -d -m 700 /root/.ssh /root/.codex /run/symphony/ssh /var/run/sshd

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

COPY symphony-live-worker.conf /etc/ssh/sshd_config.d/symphony-live-worker.conf
COPY live_worker_entrypoint.sh /usr/local/bin/symphony-live-worker
RUN chmod 755 /usr/local/bin/symphony-live-worker

EXPOSE 22

ENTRYPOINT ["/usr/local/bin/symphony-live-worker"]
