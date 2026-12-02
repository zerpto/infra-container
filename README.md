# Base images

Two images, built from one [Dockerfile](Dockerfile). They name no service and hold no service's dependencies: nothing
here changes when a service is added, removed, or changes its own dependencies. Services depend on them; they depend on
none of them.

| Image | Target | For | Contents |
| --- | --- | --- | --- |
| `zerpto/baseimg-builder` | `builder` (default) | a service's build stages | toolchains and build settings (below) |
| `zerpto/baseimg-runtime` | `runtime` | a service's final stage | Alpine, bash, tini, ca-certificates, libstdc++, the Node executable alone, the `node` user (uid 1000) owning `/data`, `/data/logs`, `/data/cache` |

`zerpto/baseimg-builder` provides:

| It provides | |
| --- | --- |
| Toolchains | Rust (musl, static binaries), C toolchain, protoc, git; Node, Corepack, pnpm |
| `zerpto-cargo-build` | `cargo build --release` with the shared profile; `PRODUCTION=true` selects the optimised one |
| Shared build settings | `CARGO_TARGET_DIR=/cargo-target/musl-<arch>`, the release profile, sccache as `RUSTC_WRAPPER` |
| GitHub access | git asks a credential helper that reads the build secret `GIT_AUTH_TOKEN`; SSH addresses go over HTTPS |

## Build

From anywhere, no token needed:

```sh
(cd infra.container && docker buildx bake)   # both, tagged :dev (TAG=... to change)
# or one at a time:
docker build --target builder -t zerpto/baseimg-builder:dev infra.container
docker build --target runtime -t zerpto/baseimg-runtime:dev infra.container
```

Rebuild after a toolchain, package or version change here (Rust, Node, Alpine) or a profile change. Never because of a
service.

## How dependencies are not downloaded or compiled again

Downloads and compiled output are not in the image. They live in BuildKit cache mounts that every service mounts under
the **same ids**, so on one builder a crate or package is downloaded once, and a crate compiled once, for all services.
sccache caches each compiled crate by its exact inputs (version, features, profile), so a dependency compiled for one
service is reused by any other that needs it the same way, whatever its directory or lockfile.

| Mount | Holds |
| --- | --- |
| `--mount=type=cache,id=cargo-registry,target=/usr/local/cargo/registry,sharing=locked` | crates.io downloads |
| `--mount=type=cache,id=cargo-git,target=/usr/local/cargo/git,sharing=locked` | git dependencies |
| `--mount=type=cache,id=cargo-target,target=/cargo-target,sharing=locked` | Cargo's build output |
| `--mount=type=cache,id=sccache,target=/sccache,sharing=locked` | compiled crates, by exact inputs |
| `--mount=type=cache,id=corepack,target=/opt/corepack` | the pnpm version of `packageManager` |
| `--mount=type=cache,id=pnpm-store,target=/pnpm/store` | npm packages |

`sharing=locked` makes Rust builds that run at the same time on one builder wait for each other. Clear the caches with
`docker builder prune --filter type=exec.cachemount`.

## Using it in a service Dockerfile

The contract, the same for every service:

- Start the build stages `FROM ${BUILDER_IMAGE}`, with `ARG BUILDER_IMAGE=zerpto/baseimg-builder:<tag>` before the first `FROM`.
- Build Rust with `zerpto-cargo-build` (its arguments go to `cargo build --release`), and declare `ARG PRODUCTION` in
  that stage so the script sees it. Take the binary from `${CARGO_TARGET_DIR}/release/`.
- Mount the caches above in the RUN that uses them: the four Cargo ones for `zerpto-cargo-build`; `corepack` in
  **every** RUN that calls pnpm, and `pnpm-store` for `pnpm install --store-dir /pnpm/store`.
- Mount the secret (`--mount=type=secret,id=GIT_AUTH_TOKEN`) in any RUN that downloads private repositories.
- Do not set `CARGO_TARGET_DIR`, `CARGO_PROFILE_*` or `RUSTC_WRAPPER`, and do not install toolchains again: a
  different profile compiles everything again.
- Start the final stage `FROM ${RUNTIME_IMAGE}`, with `ARG RUNTIME_IMAGE=zerpto/baseimg-runtime:<tag>`, and install
  nothing there: copy in the service's own files only. Node, the `node` user and `/data` are already there.

```dockerfile
ARG BUILDER_IMAGE=zerpto/baseimg-builder:dev
ARG RUNTIME_IMAGE=zerpto/baseimg-runtime:dev
ARG PRODUCTION=false

FROM ${BUILDER_IMAGE} AS backend
ARG PRODUCTION
COPY service/ /src/app/service/
WORKDIR /src/app/service
RUN --mount=type=secret,id=GIT_AUTH_TOKEN \
    --mount=type=cache,id=cargo-registry,target=/usr/local/cargo/registry,sharing=locked \
    --mount=type=cache,id=cargo-git,target=/usr/local/cargo/git,sharing=locked \
    --mount=type=cache,id=cargo-target,target=/cargo-target,sharing=locked \
    --mount=type=cache,id=sccache,target=/sccache,sharing=locked \
    zerpto-cargo-build --locked --bin "<bin>" \
    && install -D -m 0755 "${CARGO_TARGET_DIR}/release/<bin>" /out/<bin>

FROM ${BUILDER_IMAGE} AS web-build
COPY federation/package.json federation/pnpm-lock.yaml federation/pnpm-workspace.yaml /app/federation/
WORKDIR /app/federation
RUN --mount=type=secret,id=GIT_AUTH_TOKEN \
    --mount=type=cache,id=corepack,target=/opt/corepack \
    --mount=type=cache,id=pnpm-store,target=/pnpm/store \
    pnpm install --frozen-lockfile --store-dir /pnpm/store
COPY federation/ ./
RUN --mount=type=cache,id=corepack,target=/opt/corepack \
    pnpm run build

FROM ${RUNTIME_IMAGE} AS runtime
COPY --from=backend /out/<bin> /usr/local/bin/<bin>
COPY --from=web-build /app/federation/... /app/...
USER node
```

## Fast and production builds

| | LTO | codegen units | opt-level | For |
| --- | --- | --- | --- | --- |
| default | off | 16 | 2 | development and testing: much faster to compile |
| `--build-arg PRODUCTION=true` | fat | 1 | s | release images: smallest, fastest binary |

Both profiles are cached side by side, so switching does not discard the other. sccache does not cache the final link
and LTO of a binary, nor proc-macro crates: in the production profile the final LTO step stays the slowest part of
every build.

## CI

[.github/workflows/release.yaml](.github/workflows/release.yaml) publishes both images when a GitHub release is
published, as `ghcr.io/<owner>/baseimg-builder` and `ghcr.io/<owner>/baseimg-runtime`, for `linux/amd64` and `linux/arm64`
(each built on a runner of its own kind, as emulating one is far too slow, then joined under one tag). The tag must be a version (`v1.2.3`): the images are
tagged `1.2.3`, `1.2` and `latest`; a pre-release gets only its own version. It needs no secret. Give the service
repositories read access to the packages, and have their builds pass the names as `BUILDER_IMAGE` and `RUNTIME_IMAGE`
(for example `ghcr.io/<owner>/baseimg-builder:1.0`).

Cache mounts stay on the builder and are not exported by `--cache-to`. On fresh runners, persist them separately (for
example with a cache-dance step that saves and restores the mount contents), or every CI build starts cold.
