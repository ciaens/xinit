# The official image of XWiki, with a health check by xinit.
#
# Build it from the root of the xinit sources:
#   docker build -f container/examples/xwiki-health.Dockerfile -t xwiki-health .
# and use it as the official image: same variables, same volume.
#
# `docker ps` then says "healthy" or "unhealthy", and `docker inspect` keeps what the last
# checks said. Docker and compose restart nothing on that: see docs/containers.md.
ARG XWIKI_IMAGE=xwiki:lts-postgres-tomcat
FROM ${XWIKI_IMAGE}

COPY bin/xinit /opt/xinit/bin/xinit
COPY lib/xinit /opt/xinit/lib/xinit
RUN ln -s /opt/xinit/bin/xinit /usr/local/bin/xinit

# A page has to answer within 10 seconds, so that the check ends well before Docker stops it.
ENV XINIT_HTTP_TIMEOUT=10

# XWiki that starts is healthy for xinit (STARTUP_GRACE, 5 minutes): no start period is needed.
HEALTHCHECK --interval=30s --timeout=30s --retries=3 CMD ["xinit", "check", "--health"]
