# xinit in a container of its own, beside the one of XWiki: a sidecar.
#
# Build it from the root of the xinit sources:
#   docker build -f container/Dockerfile -t xinit .
#
# It holds what xinit uses: bash, curl, ps, and jattach, which asks the JVM for its thread
# dumps. See docs/containers.md.
ARG BASE_IMAGE=alpine:3.22
FROM ${BASE_IMAGE}

# The clients of the databases, for the login of the db check and the database section of a
# report: postgresql17-client, mariadb-client. None by default: they weigh more than all the
# rest, and without one the db check still tells whether the port answers.
ARG DB_CLIENTS=""

# The GNU tools are the ones xinit is tested with on Debian and Ubuntu.
RUN apk add --no-cache bash curl procps-ng coreutils gawk grep sed tar \
        setpriv util-linux-misc iproute2-ss jattach ${DB_CLIENTS}

COPY bin/xinit /opt/xinit/bin/xinit
COPY lib/xinit /opt/xinit/lib/xinit
RUN ln -s /opt/xinit/bin/xinit /usr/local/bin/xinit

ENTRYPOINT ["xinit"]
CMD ["check"]
