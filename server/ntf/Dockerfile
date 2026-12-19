# syntax=docker/dockerfile:1.7
FROM ubuntu:24.04 AS build

ARG SIMPLEXMQ_REF=c5184b72cdd48d9ecede01eff4f639f9d2b0f0f4

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        build-essential ca-certificates curl git libgmp3-dev libnuma-dev libpq-dev libssl-dev llvm-18 llvm-18-dev zlib1g-dev \
    && rm -rf /var/lib/apt/lists/*

ENV BOOTSTRAP_HASKELL_GHC_VERSION=9.6.3
ENV BOOTSTRAP_HASKELL_CABAL_VERSION=3.12.1.0
ENV BOOTSTRAP_HASKELL_INSTALL_NO_STACK=true
ENV BOOTSTRAP_HASKELL_INSTALL_NO_STACK_HOOK=true
ENV PATH=/root/.cabal/bin:/root/.ghcup/bin:$PATH

RUN curl --proto '=https' --tlsv1.2 -sSf https://get-ghcup.haskell.org \
      | BOOTSTRAP_HASKELL_NONINTERACTIVE=1 sh \
    && ghcup set ghc "$BOOTSTRAP_HASKELL_GHC_VERSION" \
    && ghcup set cabal "$BOOTSTRAP_HASKELL_CABAL_VERSION"

RUN git clone --filter=blob:none https://github.com/eXsoria/simplexmq.git /src/simplexmq \
    && git -C /src/simplexmq checkout "$SIMPLEXMQ_REF" \
    && test "$(git -C /src/simplexmq rev-parse HEAD)" = "$SIMPLEXMQ_REF" \
    && git -C /src/simplexmq submodule update --init --recursive --depth 1 \
    && test -f /src/simplexmq/cbits/blst/src/server.c \
    && test -f /src/simplexmq/cbits/libbbs/CMakeLists.txt

WORKDIR /src/simplexmq
# GHCup already fetches the signed Hackage index. Keep the project's
# pinned index-state and only fetch here if the bootstrap skipped it.
RUN (test -s /root/.cabal/packages/hackage.haskell.org/01-index.tar || cabal update) \
    && cabal build -fserver_postgres exe:ntf-server

# Git submodule progress can precede the binary path on Cabal's stdout.
# Check list-bin itself succeeded before reading its last line.
RUN cabal list-bin -fserver_postgres exe:ntf-server > /tmp/ntf-bin \
    && bin="$(tail -n 1 /tmp/ntf-bin)" \
    && test "$(basename "$bin")" = ntf-server \
    && test -f "$bin" && test -x "$bin" \
    && install -D -m 0755 "$bin" /out/ntf-server

FROM ubuntu:24.04

LABEL org.opencontainers.image.source="https://github.com/eXsoria/simplexmq/tree/c5184b72cdd48d9ecede01eff4f639f9d2b0f0f4"

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates libgmp10 libnuma1 libpq5 libssl3 openssl \
    && ln -sf /etc/ssl/certs/ca-certificates.crt /etc/ssl/cert.pem \
    && rm -rf /var/lib/apt/lists/*

COPY --from=build /out/ntf-server /usr/local/bin/ntf-server
COPY server/ntf/entrypoint.sh /usr/local/bin/xauxat-ntf-entrypoint

EXPOSE 443
STOPSIGNAL SIGINT
ENTRYPOINT ["/usr/local/bin/xauxat-ntf-entrypoint"]
