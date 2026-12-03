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
ARG ELIXIR=1.20
ARG OTP=29

FROM elixir:${ELIXIR}-otp-${OTP}-slim AS build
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

FROM elixir:${ELIXIR}-otp-${OTP}-slim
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
