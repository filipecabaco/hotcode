# Build context: the repository root (the app depends on Hotcode by path).
#   docker build -f examples/k8s/Dockerfile -t hotcode-demo:v1 .
#
# The `deploy` stage (build + kubectl) is where patches are built and pushed from (ctl.exs runs
# `mix hotcode.deploy k8s://...` inside it): same OTP, same Elixir, same paths as the release.
ARG ELIXIR_IMAGE=hexpm/elixir:1.20.5-erlang-29.1.2-debian-bookworm-20261123-slim
ARG RUNTIME_IMAGE=debian:bookworm-20261123-slim

FROM ${ELIXIR_IMAGE} AS build
ENV MIX_ENV=prod HOTCODE_PATH=/build/hotcode LANG=C.UTF-8
RUN mix local.hex --force && mix local.rebar --force

WORKDIR /build/hotcode
COPY mix.exs ./
COPY lib lib

WORKDIR /build/app
COPY examples/k8s/mix.exs examples/k8s/mix.lock ./
RUN mix deps.get --only prod
COPY examples/k8s/config config
RUN mix deps.compile
COPY examples/k8s/lib lib
COPY examples/k8s/priv priv
COPY examples/k8s/rel rel
# DEMO_OVERLAYS="2 3 4" bakes those versions/vN overlays over the base, in order (what CI does
# after a hot deploy, so that new and restarted pods boot the code the cluster already runs).
# ctl.exs passes the chain of the version it bakes, which leaves out refused releases.
ARG DEMO_OVERLAYS=""
COPY examples/k8s/versions /build/versions
# HOTCODE_RELEASES: the hot-deployed releases this image now contains (ctl.exs bake), declared
# to Hotcode by config/runtime.exs (config :hotcode, releases: ...), so a pod booting it is not
# taken for one that is behind its peers still running them as hot patches
ARG HOTCODE_RELEASES=""
RUN for v in $DEMO_OVERLAYS; do cp -r "/build/versions/v$v/." ./; done \
 && mix compile && mix release \
 && echo "$HOTCODE_RELEASES" > _build/prod/rel/demo/HOTCODE_RELEASES

# What a CI job that deploys looks like: the build stage (same toolchain and paths as the
# release, so patches diff cleanly) plus kubectl, for `mix hotcode.deploy k8s://...`.
FROM build AS deploy
ARG KUBECTL_VERSION=v1.36.5
RUN apt-get update \
 && apt-get install -y --no-install-recommends curl ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && curl -fsSL -o /usr/local/bin/kubectl \
      "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/$(dpkg --print-architecture)/kubectl" \
 && chmod +x /usr/local/bin/kubectl

FROM ${RUNTIME_IMAGE} AS runtime
RUN apt-get update \
 && apt-get install -y --no-install-recommends libstdc++6 openssl libncurses6 ca-certificates \
 && rm -rf /var/lib/apt/lists/*
ENV LANG=C.UTF-8 HOME=/app
WORKDIR /app
RUN useradd --uid 1000 --home /app demo && mkdir -p /data && chown demo /data
COPY --from=build --chown=demo /build/app/_build/prod/rel/demo ./
USER 1000
EXPOSE 4000 4433/udp 4001/udp
CMD ["/app/bin/demo", "start"]
