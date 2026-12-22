# syntax: umbrella (apps/mcp + apps/mcp_web) -> single mix release "mcp".
#
#   docker.io/hexpm/elixir:1.20.5-erlang-29.2-debian-trixie-20261218-slim
#
# Pin multi-platform index digests so a mutable registry tag cannot silently
# change the privileged build input. Dependabot keeps these Docker references
# current; callers may still override the complete image args explicitly.
ARG BUILDER_IMAGE="docker.io/hexpm/elixir:1.20.5-erlang-29.2-debian-trixie-20261218-slim@sha256:5e752430ff61999f67d258fb94ed96a1fc8e28bc6e68a853b71e41417c0546b6"
ARG RUNNER_IMAGE="docker.io/debian:trixie-20261218-slim@sha256:00c35bfc1a290d7051b4578277483e0d386a7e89d18490173875d510fb2688cb"

# Date of the last reviewed Debian package refresh. The deployment host keeps
# its build cache, so while the pinned base digests stay the same, the
# `apt-get upgrade` layers below would be reused with the package set of their
# first build. Changing this date during dependency maintenance invalidates
# those layers and installs every same-release fix published since.
ARG DEBIAN_PACKAGES_REFRESHED="2026-12-20"

FROM ${BUILDER_IMAGE} AS build-tools

ARG DEBIAN_PACKAGES_REFRESHED

# Apply same-release fixes published after the pinned base image was built.
# The builder and isolated replay job both inherit this patched stage.
RUN echo "Debian package refresh: ${DEBIAN_PACKAGES_REFRESHED}" \
  && apt-get update \
  && apt-get upgrade -y --no-install-recommends \
  && rm -rf /var/lib/apt/lists/*

# Build-tool archives are executable build inputs, so pin the exact official
# artifact AND its published SHA-512. Keep each version/build/checksum tuple
# together when updating; Dependabot updates image references, not these ARGs.
ARG HEX_VERSION="2.8.0"
ARG HEX_BUILD_ELIXIR="1.20.0"
ARG HEX_BUILD_OTP="29"
ARG HEX_SHA512="1d10ab72a0db26ad19488d4bee21d5367da6b42279fba688f66ae051a8284a63133888c9f4dedb1e40707ff4b88e64d7f6373770e755a22f0164112a5186164c"
ARG REBAR3_VERSION="3.28.0"
ARG REBAR3_BUILD_ELIXIR="1.18.4"
ARG REBAR3_BUILD_OTP="29"
ARG REBAR3_SHA512="b51946058fbe4aa823185bfe27204be59be439982ac3a3e1dbd9f8260b9af046fcfdfbd9066283c3fbba5a2a45dc3570550c12a9a548daf223b80cac222a6d0f"

RUN mix archive.install \
      "https://builds.hex.pm/installs/${HEX_BUILD_ELIXIR}/hex-${HEX_VERSION}-otp-${HEX_BUILD_OTP}.ez" \
      --sha512 "${HEX_SHA512}" \
      --force \
  && mix local.rebar rebar3 \
      "https://builds.hex.pm/installs/${REBAR3_BUILD_ELIXIR}/rebar3-${REBAR3_VERSION}-otp-${REBAR3_BUILD_OTP}" \
      --sha512 "${REBAR3_SHA512}" \
      --force

FROM build-tools AS builder

RUN apt-get update \
  && apt-get install -y --no-install-recommends build-essential git \
  && rm -rf /var/lib/apt/lists/*

WORKDIR /app

ENV MIX_ENV="prod"

# Install deps using the umbrella + per-app mix.exs files.
COPY mix.exs mix.lock ./
COPY apps/mcp/mix.exs apps/mcp/mix.exs
COPY apps/mcp_web/mix.exs apps/mcp_web/mix.exs
RUN mix deps.get --only $MIX_ENV
RUN mkdir config

# Compile-time config before compiling deps.
COPY config/config.exs config/${MIX_ENV}.exs config/
RUN mix deps.compile

COPY apps apps

RUN mix compile

# Build + digest assets (the web app owns the asset pipeline).
RUN cd apps/mcp_web && mix assets.setup && mix assets.deploy

# runtime.exs is read at boot, not compile time.
COPY config/runtime.exs config/

RUN mix release

# ── build provenance ──────────────────────────────────────────────────────────
# Dokploy checks out the exact source tree before invoking Compose. The Docker
# context exposes only .git/HEAD and loose branch refs; authenticated remote
# configuration, objects, logs, and every other Git file remain excluded.
FROM ${RUNNER_IMAGE} AS provenance

WORKDIR /src

ARG VCS_REF=unknown

COPY . .

RUN test ! -e .git/config \
  && test ! -e .git/objects \
  && test ! -e .git/logs \
  && source_ref="$(sh scripts/docker-source-revision .git "$VCS_REF")" \
  && printf '%s\n' "$source_ref" > /gitsha \
  && date -u +'%b %d %H:%MZ' > /builttime

# ── isolated Health replay job ───────────────────────────────────────────────
# This deliberately keeps Mix and the compiled application available without
# starting the release. Compose gives it no network, no secrets, a read-only
# production-data mount, and a private tmpfs as its only writable filesystem.
FROM build-tools AS health-replay

ARG VCS_REF=unknown
LABEL org.opencontainers.image.revision="${VCS_REF}"

WORKDIR /app/apps/mcp

ENV MIX_ENV="prod" \
    MCP_HEALTH_REPLAY_JOB="1" \
    HOME="/work" \
    MIX_HOME="/work/mix" \
    HEX_HOME="/work/hex" \
    TMPDIR="/work" \
    SQLITE_TMPDIR="/work" \
    ERL_CRASH_DUMP="/dev/null" \
    ERL_LIBS="/app/_build/prod/lib"

COPY --from=builder /app /app
COPY --from=provenance /gitsha /builttime /app/
COPY scripts/health-replay-entrypoint /usr/local/bin/health-replay-entrypoint

RUN mkdir -p /source /work \
  && command -v timeout >/dev/null \
  && chmod 0555 /usr/local/bin/health-replay-entrypoint \
  && chown nobody:root /source /work

USER nobody

ENTRYPOINT ["/usr/local/bin/health-replay-entrypoint"]
CMD []

# ── runtime image ────────────────────────────────────────────────────────────
FROM ${RUNNER_IMAGE} AS final

# A trusted caller may provide an expected source ref. The provenance stage
# validates it against the actual checkout when both are available.
ARG VCS_REF=unknown
LABEL org.opencontainers.image.revision="${VCS_REF}"

ARG DEBIAN_PACKAGES_REFRESHED

RUN echo "Debian package refresh: ${DEBIAN_PACKAGES_REFRESHED}" \
  && apt-get update \
  && apt-get upgrade -y --no-install-recommends \
  && apt-get install -y --no-install-recommends libstdc++6 openssl libncurses6 locales ca-certificates libsctp1 \
  && rm -rf /var/lib/apt/lists/*

RUN sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen \
  && locale-gen

ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US:en
ENV LC_ALL=en_US.UTF-8

WORKDIR "/app"
RUN chown nobody /app

# Per-context SQLite files live on a mounted volume at /data. Pre-create it owned
# by `nobody` so the fresh Docker volume inherits that ownership on first mount.
# /data/documents is its OWN volume (vault originals, encrypted at rest) — the
# pre-created dir gives that fresh volume `nobody` ownership too.
RUN mkdir -p /data/documents && chown nobody:root /data /data/documents

ENV MIX_ENV="prod"

COPY --from=builder --chown=nobody:root /app/_build/${MIX_ENV}/rel/mcp ./

# Version stamp for the Console header (resolved source ref + build time). These
# files are absent in dev/test, where the header falls back to the app version.
COPY --from=provenance --chown=nobody:root /gitsha /builttime /app/

USER nobody

# PHX_SERVER=true (set in the runtime env) makes runtime.exs start the endpoint.
CMD ["/app/bin/mcp", "start"]
