# syntax=docker/dockerfile:1
ARG CINC_IMAGE=cincproject/cinc@sha256:08972bbffe80f466cd6880c19a0a6545fd1c61c7801d20c5ada2b60c77955d54
ARG BASE_IMAGE=ubuntu@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391
FROM ${CINC_IMAGE} AS cinc
FROM ${BASE_IMAGE}
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    binutils e2fsprogs fdisk jq util-linux xz-utils && rm -rf /var/lib/apt/lists/*
COPY --from=cinc /opt/cinc /opt/cinc
COPY image-helper /usr/local/bin/image-helper
RUN /opt/cinc/bin/cinc-client --version
ENTRYPOINT ["/usr/local/bin/image-helper"]
