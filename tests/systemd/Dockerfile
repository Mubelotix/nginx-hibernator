ARG BASE_IMAGE=nginx-hibernator-systemd:base
FROM ${BASE_IMAGE}

COPY package.deb /tmp/package.deb
COPY test-service.py /opt/test/test-service.py
COPY landing /opt/test/landing

RUN apt-get update \
    && apt-get install -y --no-install-recommends /tmp/package.deb \
    && rm -f /tmp/package.deb \
    && rm -rf /var/lib/apt/lists/* \
    && systemctl disable nginx \
    && chmod +x /opt/test/test-service.py
