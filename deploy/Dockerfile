FROM rust:1-bookworm AS build
WORKDIR /src
COPY Cargo.toml Cargo.lock ./
COPY src src
COPY server server
RUN cargo build --locked --release -p cairn-server

FROM debian:bookworm-slim
COPY --from=build /src/target/release/cairn-server /usr/local/bin/cairn-server
RUN mkdir /data && chown 10001:10001 /data
USER 10001:10001
ENV CAIRN_BIND=0.0.0.0
ENTRYPOINT ["cairn-server", "/data/log.sqlite", "/run/cairn/grants.json"]
