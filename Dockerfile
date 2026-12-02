# syntax=docker/dockerfile:1
#
# zerpto/baseimg-builder (target `builder`): the build image every service Dockerfile starts from.
# It names no service and holds no service's dependencies, so nothing here changes when a service
# is added or changes its own.
# zerpto/baseimg-runtime (target `runtime`) is its small companion for a service's final stage: the
# runtime packages, the Node executable and the `node` user, no build tools.
#
# What it gives a service build:
#   - Rust (musl, static binaries), a C toolchain, protoc, git; Node, Corepack and pnpm.
#   - sccache as the compiler wrapper: each crate's compiled output is cached by its exact inputs,
#     so a dependency compiled by one service is reused by every other one that needs the same
#     version, features and profile, whatever its directory or lockfile.
#   - `zerpto-cargo-build`: `cargo build --release` with the shared profile. PRODUCTION=true gives the
#     optimised build (fat LTO, one codegen unit, size); otherwise a fast one (no LTO, parallel
#     codegen). Every service uses it, so they all compile a dependency the same way.
#   - git set up to read private GitHub repositories with the build secret GIT_AUTH_TOKEN, in any RUN
#     that mounts it (--mount=type=secret,id=GIT_AUTH_TOKEN), over HTTPS even where a lockfile records
#     an SSH address. The token is in no layer, URL or build argument.
#
# Downloads and compiled output are not in the image: they live in BuildKit cache mounts that every
# service mounts under the same ids, so on one builder a crate or package is downloaded, and a crate
# compiled, once for all services. Use exactly these in a service Dockerfile:
#
#   Cargo     --mount=type=cache,id=cargo-registry,target=/usr/local/cargo/registry,sharing=locked
#             --mount=type=cache,id=cargo-git,target=/usr/local/cargo/git,sharing=locked
#             --mount=type=cache,id=cargo-target,target=/cargo-target,sharing=locked
#             --mount=type=cache,id=sccache,target=/sccache,sharing=locked
#   Corepack  --mount=type=cache,id=corepack,target=/opt/corepack
#   pnpm      --mount=type=cache,id=pnpm-store,target=/pnpm/store
#
# and do not set CARGO_TARGET_DIR, CARGO_PROFILE_* or RUSTC_WRAPPER there. Build both from anywhere,
# no token:
#
#   docker build --target builder -t zerpto/baseimg-builder:dev infra.container
#   docker build --target runtime -t zerpto/baseimg-runtime:dev infra.container
#
# or both at once, from this directory: docker buildx bake

# At least the highest `rust-version` the services need (loco-rs, sea-orm and sqlx need 1.94).
ARG RUST_VERSION=1.94
# The frontends need Node 22.12 or later. Corepack ships with Node up to 24.
ARG NODE_VERSION=24
# Of the Node image and both images here; they must match, as the Node executable moves between them.
ARG ALPINE_VERSION=3.22

# Only the Node executable and Corepack are taken from this image.
FROM node:${NODE_VERSION}-alpine${ALPINE_VERSION} AS node

# --- zerpto/baseimg-runtime ----------------------------------------------------
# The small image a service's final stage starts from: what the running container needs, and no
# build tool. Build it with `--target runtime`. libstdc++ for Node, bash for the entrypoint, tini to
# reap processes and pass signals on, ca-certificates for outgoing TLS; the Node executable alone
# (no npm, Corepack or pnpm); the `node` user (uid 1000) and the /data directories it writes to
# (logs, Next.js cache).
FROM alpine:${ALPINE_VERSION} AS runtime
RUN apk add --no-cache bash ca-certificates libstdc++ tini \
    && adduser -D -u 1000 node \
    && install -d -o node -g node /data /data/logs /data/cache
COPY --from=node /usr/local/bin/node /usr/local/bin/node

# --- zerpto/baseimg-builder (target `builder`, the default) ---------------------

FROM rust:${RUST_VERSION}-alpine${ALPINE_VERSION} AS builder
ARG TARGETARCH

# A C toolchain for the native crates; protoc for the build.rs of zerpto-core and zerpto-proto
# (protobuf-dev has google/protobuf/*.proto); git for Cargo and pnpm to download shared code;
# sccache to cache compiled crates; libstdc++ for Node.
RUN apk add --no-cache build-base ca-certificates cmake git libstdc++ linux-headers perl protobuf protobuf-dev sccache

COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /usr/local/lib/node_modules /usr/local/lib/node_modules

# The target directory is one for all services (the cache mount `cargo-target`), split by
# architecture as the mount is shared between them. sccache keeps its cache in the mount `sccache`.
# The CARGO_PROFILE_* values are the fast profile; zerpto-cargo-build switches them for PRODUCTION.
# The pnpm version a service needs is its `packageManager` field; Corepack downloads it once into
# the cache mount `corepack`.
ENV CARGO_TARGET_DIR=/cargo-target/musl-${TARGETARCH} \
    CARGO_PROFILE_RELEASE_STRIP=true \
    CARGO_PROFILE_RELEASE_LTO=false \
    CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 \
    CARGO_PROFILE_RELEASE_OPT_LEVEL=2 \
    CARGO_INCREMENTAL=0 \
    CARGO_NET_GIT_FETCH_WITH_CLI=true \
    RUSTC_WRAPPER=sccache \
    SCCACHE_DIR=/sccache \
    SCCACHE_CACHE_SIZE=20G \
    GIT_TERMINAL_PROMPT=0 \
    COREPACK_HOME=/opt/corepack \
    COREPACK_ENABLE_DOWNLOAD_PROMPT=0 \
    NEXT_TELEMETRY_DISABLED=1

# `cargo build --release` with the shared profile; arguments go to cargo. PRODUCTION=true (a build
# argument of the service stage, visible here as a variable) selects the optimised profile. The two
# profiles are cached side by side, so switching does not throw the other one away.
COPY --chmod=0755 <<'EOF' /usr/local/bin/zerpto-cargo-build
#!/bin/sh
set -e
if [ "${PRODUCTION:-false}" = true ]; then
    export CARGO_PROFILE_RELEASE_LTO=true \
        CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1 \
        CARGO_PROFILE_RELEASE_OPT_LEVEL=s
fi
echo "zerpto-cargo-build: PRODUCTION=${PRODUCTION:-false} lto=${CARGO_PROFILE_RELEASE_LTO}" \
    "codegen-units=${CARGO_PROFILE_RELEASE_CODEGEN_UNITS} opt-level=${CARGO_PROFILE_RELEASE_OPT_LEVEL}"
cargo build --release "$@"
sccache --stop-server || true
EOF

# git asks this helper for GitHub credentials. It answers from the build secret when a RUN mounts it,
# and says nothing otherwise (public repositories still work).
COPY --chmod=0755 <<'EOF' /usr/local/bin/git-credential-github-token
#!/bin/sh
test "$1" = get && test -s /run/secrets/GIT_AUTH_TOKEN || exit 0
printf 'username=x-access-token\npassword=%s\n' "$(cat /run/secrets/GIT_AUTH_TOKEN)"
EOF

RUN git config --system credential.https://github.com.helper github-token \
    && git config --system --add url.https://github.com/.insteadOf ssh://git@github.com/ \
    && git config --system --add url.https://github.com/.insteadOf git@github.com: \
    && ln -s ../lib/node_modules/corepack/dist/corepack.js /usr/local/bin/corepack \
    && ln -s ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
    && ln -s ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx \
    && corepack enable \
    && mkdir -p "${COREPACK_HOME}" /pnpm/store "${SCCACHE_DIR}"
