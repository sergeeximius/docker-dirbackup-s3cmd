FROM alpine:3.23

ARG BUILD_DATE
ARG VCS_REF

LABEL maintainer="Sergey Sedov <serge.eximius@gmail.com>" \
      org.opencontainers.image.title="ssedov/dirbackup-s3cmd" \
      org.opencontainers.image.description="Dockerized directory and CIFS backup to S3-compatible storage with optional age encryption and GFS rotation." \
      org.opencontainers.image.url="https://github.com/sergeeximius/docker-dirbackup-s3cmd" \
      org.opencontainers.image.source="https://github.com/sergeeximius/docker-dirbackup-s3cmd" \
      org.opencontainers.image.authors="Sergey Sedov <serge.eximius@gmail.com>" \
      org.opencontainers.image.vendor="Sergey Sedov" \
      org.opencontainers.image.revision="$VCS_REF" \
      org.opencontainers.image.created="$BUILD_DATE"

RUN apk --no-cache add age bash coreutils gzip s3cmd cifs-utils tar xz

COPY --chmod=755 entrypoint.sh /entrypoint.sh
COPY --chmod=644 s3-common.sh /s3-common.sh
COPY --chmod=600 .s3cfg_yandex /root/.s3cfg_yandex
COPY --chmod=600 .s3cfg_selectel /root/.s3cfg_selectel

ENTRYPOINT ["/entrypoint.sh"]
