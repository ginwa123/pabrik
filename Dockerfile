ARG UBUNTU_VERSION=24.04

# The object store that holds document bodies. Pinned and sha256-verified, the
# same way scripts/stage-bundled-rustfs.sh does it for the installers. It lands
# as `pabrik-fs` so the process is identifiable and never shadows a `rustfs`
# the user installed. The asset ids below are rustfs 1.0.4's; the
# `releases/download/<tag>/<name>` URL 504s for these assets, the API asset
# endpoint does not.
FROM ubuntu:${UBUNTU_VERSION} AS rustfs

ARG RUSTFS_VERSION=1.0.4

RUN apt-get update \
 && apt-get install -y --no-install-recommends binutils ca-certificates curl unzip \
 && rm -rf /var/lib/apt/lists/*

RUN set -eux; \
    case "$(uname -m)" in \
      x86_64) rustfs_arch=x86_64-gnu; rustfs_asset=675522651; rustfs_sha=4a25e48f5b5ae610a679b5324206962c6fb0eb20a9fa7ab6cb20e178cf6c534b ;; \
      aarch64 | arm64) rustfs_arch=aarch64-gnu; rustfs_asset=675521975; rustfs_sha=5c2d4dad2685f41635441b685dc4dead225f84bce2a9a365d87f8151ec88a049 ;; \
      *) echo "unsupported build architecture: $(uname -m)" >&2; exit 1 ;; \
    esac; \
    url="https://github.com/rustfs/rustfs/releases/download/${RUSTFS_VERSION}/rustfs-linux-${rustfs_arch}-v${RUSTFS_VERSION}.zip"; \
    if ! curl -fsSL --retry 3 --connect-timeout 20 --max-time 900 -o /tmp/rustfs.zip "$url"; then \
      echo "release CDN failed; retrying through the API asset endpoint"; \
      curl -fsSL --retry 3 --connect-timeout 20 --max-time 900 -H "Accept: application/octet-stream" \
        "https://api.github.com/repos/rustfs/rustfs/releases/assets/${rustfs_asset}" -o /tmp/rustfs.zip; \
    fi; \
    echo "${rustfs_sha}  /tmp/rustfs.zip" | sha256sum -c -; \
    unzip -p /tmp/rustfs.zip rustfs > /usr/local/bin/pabrik-fs; \
    strip --strip-all /usr/local/bin/pabrik-fs; \
    chmod 0755 /usr/local/bin/pabrik-fs; \
    rm /tmp/rustfs.zip; \
    /usr/local/bin/pabrik-fs --version

# The web app the server serves at `/`. Built here (not with `-Dno-webapp-rebuild`)
# so the image is usable in a browser; the dist lands in the build stage below.
FROM node:22.14.0-bookworm-slim AS webapp

ARG PNPM_VERSION=10.15.0

WORKDIR /src
COPY src/apps/desktop/ ./
RUN corepack enable \
 && corepack prepare pnpm@${PNPM_VERSION} --activate \
 && pnpm install --frozen-lockfile --ignore-scripts \
 && pnpm run build-only

FROM ubuntu:${UBUNTU_VERSION} AS build

ARG ZIG_VERSION=0.16.0
ARG OPTIMIZE=ReleaseFast
ARG SAAS=0

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      build-essential \
      ca-certificates \
      curl \
      git \
      libcurl4-openssl-dev \
      libpq-dev \
      libsqlite3-dev \
      libssl-dev \
      pkg-config \
      unzip \
      xz-utils \
 && rm -rf /var/lib/apt/lists/*

RUN set -eux; \
    case "$(uname -m)" in \
      x86_64) zig_arch=x86_64 ;; \
      aarch64 | arm64) zig_arch=aarch64 ;; \
      *) echo "unsupported build architecture: $(uname -m)" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-${zig_arch}-linux-${ZIG_VERSION}.tar.xz" -o /tmp/zig.tar.xz; \
    mkdir -p /opt/zig; \
    tar -xJf /tmp/zig.tar.xz -C /opt/zig --strip-components=1; \
    rm /tmp/zig.tar.xz; \
    ln -s /opt/zig/zig /usr/local/bin/zig; \
    zig version

WORKDIR /src
COPY . .
# Prebuilt web app: `-Dno-webapp-rebuild` skips the vite chain but still stages
# an existing dist as zig-out/bin/html.
COPY --from=webapp /src/dist src/apps/desktop/dist

# One backend per image: `databases` picks it at comptime, so "sqlite,postgres"
# is a postgres build, not a runtime switch. The default image stays on sqlite;
# the saas image (also what a Kubernetes Postgres deployment should run, with
# SAAS=1 but without the --saas flag) carries postgres.
RUN set -eux; \
    if [ "${SAAS}" = "1" ]; then db_used=sqlite,postgres; else db_used=sqlite; fi; \
    zig build install:linux:system -Doptimize="${OPTIMIZE}" -Dno-webapp-rebuild -Ddb_used="${db_used}"

FROM ubuntu:${UBUNTU_VERSION} AS runtime

ARG SAAS=0

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates \
      curl \
      git \
      libcurl4t64 \
      libsqlite3-0 \
      libssl3t64 \
      ripgrep \
 && rm -rf /var/lib/apt/lists/*

# libpq is a runtime dependency of the saas (postgres) image only.
RUN set -eux; \
    if [ "${SAAS}" = "1" ]; then \
      apt-get update; \
      apt-get install -y --no-install-recommends libpq5; \
      rm -rf /var/lib/apt/lists/*; \
    fi

COPY --from=build /usr/local/bin/pabrik /usr/local/bin/pabrik
COPY --from=rustfs /usr/local/bin/pabrik-fs /usr/local/bin/pabrik-fs

# Kubernetes runs the process as the non-root user named in the pod
# securityContext (65532:65532); fsGroup makes the data volume writable, so the
# SQLite file, config and secrets key under HOME can still be created.
ENV HOME=/data
RUN groupadd --system --gid 65532 pabrik \
 && useradd --system --uid 65532 --gid 65532 --home-dir /data --no-create-home pabrik \
 && mkdir -p /data \
 && chown 65532:65532 /data
USER 65532:65532
VOLUME ["/data"]

EXPOSE 8081
# A container must bind all interfaces for the Service and probes to reach it:
#   pabrik --host 0.0.0.0
ENTRYPOINT ["/usr/local/bin/pabrik"]

FROM runtime AS saas
ENV PABRIK_DATABASE=postgres
CMD ["--no-static-dir", "--saas"]

FROM runtime AS default
CMD ["--no-static-dir"]
