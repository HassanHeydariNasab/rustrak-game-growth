FROM lukemathwalker/cargo-chef:0.1.78-rust-1.100-slim-bookworm@sha256:2d369d25cfee2af64a8352d62e8f27aac046a10868046a507549cbc40ac5bf1d AS builder
WORKDIR /source
COPY postgres/Cargo.toml postgres/Cargo.lock postgres/
COPY postgres/src postgres/src
COPY postgres/logs-schema.sql postgres/
COPY queries queries
RUN --mount=type=cache,target=/usr/local/cargo/registry,sharing=locked \
    --mount=type=cache,target=/source/postgres/target,sharing=locked \
    cargo build --manifest-path postgres/Cargo.toml --release --locked --bin game-growth-postgres \
    && install -D postgres/target/release/game-growth-postgres /image/game-growth-postgres

FROM gcr.io/distroless/cc-debian12:nonroot@sha256:9dac0a79194e45a7da0158a9c6da57b217585af0786db3845d1f0ec1a0dd182f
COPY --from=builder /image/game-growth-postgres /app/game-growth-postgres
EXPOSE 8081
HEALTHCHECK --interval=10s --timeout=3s --start-period=15s --retries=5 \
    CMD ["/app/game-growth-postgres", "healthcheck"]
USER nonroot
ENTRYPOINT ["/app/game-growth-postgres"]
