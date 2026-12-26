FROM alpine:3.25.1

RUN apk add --no-cache tor \
    && mkdir -p /var/lib/tor \
    && chown tor /var/lib/tor \
    && chmod 700 /var/lib/tor

COPY entrypoint.sh /usr/local/bin/xauxat-ntf-tor-entrypoint

USER tor
VOLUME /var/lib/tor
EXPOSE 9050
ENTRYPOINT ["/usr/local/bin/xauxat-ntf-tor-entrypoint"]
