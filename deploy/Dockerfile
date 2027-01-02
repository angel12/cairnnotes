# Base images are pinned by digest for reproducible, reviewable builds.
# Dependabot (.github/dependabot.yml) proposes digest updates.
FROM rust:1-bookworm@sha256:e8e9a26557403bec5a37ba8b0c3f57ec0992f984ade7dee820071ab418a86b85 AS build
WORKDIR /src
COPY Cargo.toml Cargo.lock ./
COPY src src
COPY server server
COPY agent agent
RUN cargo build --locked --release -p cairn-server

FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c
COPY --from=build /src/target/release/cairn-server /usr/local/bin/cairn-server
RUN mkdir /data /backups && chown 10001:10001 /data /backups && chmod 700 /backups
USER 10001:10001
ENV CAIRN_BIND=0.0.0.0
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD ["cairn-server", "--healthcheck"]
ENTRYPOINT ["cairn-server", "/data/log.sqlite", "/run/cairn/grants.json"]
