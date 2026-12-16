# Base images are pinned by digest for reproducible, reviewable builds.
# Dependabot (.github/dependabot.yml) proposes digest updates.
FROM rust:1-bookworm@sha256:e8e9a26557403bec5a37ba8b0c3f57ec0992f984ade7dee820071ab418a86b85 AS build
WORKDIR /src
COPY Cargo.toml Cargo.lock ./
COPY src src
COPY server server
COPY agent agent
RUN cargo build --locked --release -p cairn-server

FROM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e
COPY --from=build /src/target/release/cairn-server /usr/local/bin/cairn-server
RUN mkdir /data /backups && chown 10001:10001 /data /backups && chmod 700 /backups
USER 10001:10001
ENV CAIRN_BIND=0.0.0.0
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD ["cairn-server", "--healthcheck"]
ENTRYPOINT ["cairn-server", "/data/log.sqlite", "/run/cairn/grants.json"]
