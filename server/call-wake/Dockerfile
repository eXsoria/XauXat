# syntax=docker/dockerfile:1.7
FROM golang:1.27.5@sha256:3e9fdd830830e9c6005d172aefd8a14aa1fd193c9975c6cb244b7810173f6d1a AS build

WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download

COPY . .
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/xauxat-call-wake ./cmd/xauxat-call-wake \
    && install -d -m 0700 /out/state

FROM gcr.io/distroless/static-debian12:nonroot@sha256:afa5c872c891853ca7fcf1f12c3edb23f7eeef36189728842dd51042ff57f7ab

LABEL org.opencontainers.image.source="https://github.com/eXsoria/XauXat"

COPY --from=build /out/xauxat-call-wake /usr/local/bin/xauxat-call-wake
# The final image cannot run commands, so the state directory is made above.
COPY --from=build --chown=65532:65532 /out/state /var/lib/xauxat-call-wake

ENV CALL_WAKE_DB=/var/lib/xauxat-call-wake/call-wake.db
USER 65532:65532
EXPOSE 8080
STOPSIGNAL SIGTERM
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD ["/usr/local/bin/xauxat-call-wake", "healthcheck"]
ENTRYPOINT ["/usr/local/bin/xauxat-call-wake"]
