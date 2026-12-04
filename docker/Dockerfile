# The CI toolchain image: Elixir + OTP, and the `hotcode` command (describe, sign, push,
# rollback, status, gen-key) on the PATH. See docs/guides/ci.md.
#
# Build it for the SAME OTP and Elixir as the release you deploy to, a patch is compiled and
# loaded by those:
#
#   docker build -f docker/Dockerfile \
#     --build-arg ELIXIR=1.20 --build-arg OTP=29 -t hotcode-ci:otp29-elixir1.20 .
#
# Run from the root of the repo.
#
# The base image is a tag, so a rebuild can pull different bytes. For a reproducible build pin
# it by digest with BASE (the digest of the default tag, resolved on 2026-12-04 with
# `docker buildx imagetools inspect elixir:1.20-otp-29-slim`):
#
#   docker build -f docker/Dockerfile \
#     --build-arg BASE=elixir:1.20-otp-29-slim@sha256:85b39770dd49e943ce86f2a8dcf7fc64c909c8df902d7dc8e69f405ecaab3769 .
#
# The digest is not the default because it would silently override ELIXIR and OTP (a reference
# with a digest ignores its tag).
ARG ELIXIR=1.20
ARG OTP=29
ARG BASE=elixir:${ELIXIR}-otp-${OTP}-slim

FROM ${BASE} AS build
ENV MIX_ENV=prod
WORKDIR /src
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates \
 && rm -rf /var/lib/apt/lists/*
RUN mix local.hex --force && mix local.rebar --force
COPY mix.exs mix.lock ./
RUN mix deps.get --only prod
COPY lib lib
RUN mix escript.build

FROM ${BASE}
# ca-certificates: https targets are always verified; git: git dependencies of your project
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates git \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --create-home --uid 10001 hotcode
COPY --from=build /src/_build/escript/hotcode /usr/local/bin/hotcode
USER hotcode
WORKDIR /work
RUN mix local.hex --force && mix local.rebar --force
ENTRYPOINT ["hotcode"]
CMD ["help"]
