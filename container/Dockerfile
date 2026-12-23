# xinit in a container of its own, beside the one of XWiki: a sidecar.
#
# Build it from the root of the xinit sources:
#   docker build -f container/Dockerfile -t xinit .
#
# It holds what xinit uses: curl, ps, the clients of the databases, and jattach, which asks
# the JVM for its thread dumps. See docs/containers.md.
ARG BASE_IMAGE=debian:13-slim
FROM ${BASE_IMAGE}

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates curl procps jattach postgresql-client mariadb-client \
    && rm -rf /var/lib/apt/lists/*

COPY bin/xinit /opt/xinit/bin/xinit
COPY lib/xinit /opt/xinit/lib/xinit
RUN ln -s /opt/xinit/bin/xinit /usr/local/bin/xinit

ENTRYPOINT ["xinit"]
CMD ["check"]
