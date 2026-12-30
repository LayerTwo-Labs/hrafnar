# Caddy with the layer4 module, which is what lets it terminate TLS for a
# plain TCP service (Electrum) as well as for HTTP. Versions are pinned:
# the module is third-party code compiled into the server.
ARG CADDY_VERSION=2.11.9

FROM caddy:${CADDY_VERSION}-builder AS build
ARG CADDY_VERSION
ARG CADDY_L4_VERSION=v0.1.3
RUN xcaddy build "v${CADDY_VERSION}" --with "github.com/mholt/caddy-l4@${CADDY_L4_VERSION}"

FROM caddy:${CADDY_VERSION}
COPY --from=build /usr/bin/caddy /usr/bin/caddy
COPY Caddyfile /etc/caddy/Caddyfile
