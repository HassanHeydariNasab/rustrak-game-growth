FROM lukemathwalker/cargo-chef:0.1.78-rust-1.100-slim-bookworm@sha256:2d369d25cfee2af64a8352d62e8f27aac046a10868046a507549cbc40ac5bf1d AS builder
RUN apt-get update && apt-get install -y --no-install-recommends build-essential \
    && rm -rf /var/lib/apt/lists/*
COPY . /source
WORKDIR /source/deploy/distribution
RUN --mount=type=cache,target=/usr/local/cargo/registry,sharing=locked \
    --mount=type=cache,target=/source/target,sharing=locked \
    CARGO_TARGET_DIR=/source/target cargo build --release --locked \
    && install -D /source/target/release/rustrak-game-growth /image/rustrak \
    && mkdir -p /image/data/sourcemaps

FROM gcr.io/distroless/cc-debian12:nonroot@sha256:9dac0a79194e45a7da0158a9c6da57b217585af0786db3845d1f0ec1a0dd182f
WORKDIR /app
COPY --from=builder /image/rustrak /app/rustrak
COPY --chown=65532:65532 --from=builder /source/deploy/rustrak/static /app/static
COPY --chown=65532:65532 --from=builder /image/data /data
ENV INGEST_DIR=/data/ingest RUSTRAK_PLUGINS_DIR=/data/plugins
VOLUME /data
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
    CMD ["/app/rustrak", "healthcheck"]
USER nonroot
CMD ["/app/rustrak"]
