FROM golang:1.27.4-bookworm AS builder

WORKDIR /go/src/github.com/newrelic/newrelic-fluent-bit-output

COPY Makefile go.* *.go /go/src/github.com/newrelic/newrelic-fluent-bit-output/
COPY config/ /go/src/github.com/newrelic/newrelic-fluent-bit-output/config
COPY metrics/ /go/src/github.com/newrelic/newrelic-fluent-bit-output/metrics
COPY nrclient/ /go/src/github.com/newrelic/newrelic-fluent-bit-output/nrclient
COPY record/ /go/src/github.com/newrelic/newrelic-fluent-bit-output/record
COPY utils/ /go/src/github.com/newrelic/newrelic-fluent-bit-output/utils

ENV SOURCE=docker

# Not using default value here due to this: https://github.com/docker/buildx/issues/510
ARG TARGETPLATFORM
ENV TARGETPLATFORM=${TARGETPLATFORM:-linux/amd64}
RUN echo "Building for ${TARGETPLATFORM} architecture"
RUN make ${TARGETPLATFORM}

# The fluent/fluent-bit runtime image has no shell or package manager (apt/dpkg), so
# Debian security fixes it hasn't picked up yet can't be installed in place. Until
# fluent/fluent-bit republishes with them, the patched shared libraries are installed in a
# throwaway Debian stage and copied over the vulnerable ones:
#   libbrotli1  1.1.0-2+deb13u1             CVE-2026-111497 (DSA-6582-1)
#   libzstd1    1.5.7+dfsg-1+deb13u1        CVE-2026-124851
# Each package is checked against its minimum fixed version, so the build fails if apt
# resolves anything older.
#
# This stage is built once per target platform by buildx (linux/amd64, linux/arm64,
# linux/arm/v7), so it resolves its own multiarch lib directory from dpkg -L rather than
# hardcoding one -- everything it produces is staged under /out, mirroring the real path
# for whichever architecture is currently being built, so the final stage's COPY never
# needs to name an architecture either.
FROM debian:trixie-slim@sha256:f6b08b09a05725f9431502d3b5714f5c4576e82c1a84fa1debe0c24a7e0c3ec4 AS os-pkg-fix
RUN set -eu \
 && apt-get update \
 && apt-get install -y --no-install-recommends libbrotli1 libzstd1 \
 && rm -rf /var/lib/apt/lists/* \
 && mkdir -p /out/var/lib/dpkg/status.d \
 && for spec in libbrotli1=1.1.0-2+deb13u1 libzstd1=1.5.7+dfsg-1+deb13u1; do \
      pkg="${spec%%=*}"; min="${spec#*=}"; \
      ver="$(dpkg-query -W -f='${Version}' "$pkg")"; \
      dpkg --compare-versions "$ver" ge "$min" || { echo "$pkg $ver is older than $min" >&2; exit 1; }; \
      libdir="$(dirname "$(dpkg -L "$pkg" | grep -m1 '\.so')")"; \
      mkdir -p "/out${libdir}"; \
      cp -a "${libdir}/${pkg%%[0-9]}"*.so* "/out${libdir}/"; \
      awk -v p="$pkg" '$0=="Package: " p {f=1} f{print} f && /^$/{exit}' /var/lib/dpkg/status \
        | grep -v '^Status:' > "/out/var/lib/dpkg/status.d/$pkg"; \
      grep -qF "Version: ${ver}" "/out/var/lib/dpkg/status.d/$pkg"; \
    done

FROM fluent/fluent-bit:5.2.1
# Expose this env variable so that the version can be used in the helm chart
ENV FBVERSION=5.2.1

# See the os-pkg-fix stage above: both paths are staged generically under /out so this
# works unmodified across all architectures the image is built for.
COPY --from=os-pkg-fix /out/usr/lib/ /usr/lib/
# The runtime image's dpkg database uses a non-standard per-package split layout
# (/var/lib/dpkg/status.d/<pkg>) that debian:trixie-slim's dpkg doesn't produce, so the
# fixed stage's package records can't be copied as-is; os-pkg-fix reformats them to match.
COPY --from=os-pkg-fix /out/var/lib/dpkg/status.d/ /var/lib/dpkg/status.d/
COPY --from=builder /go/src/github.com/newrelic/newrelic-fluent-bit-output/out_newrelic-linux-*.so /fluent-bit/bin/out_newrelic.so
COPY *.conf /fluent-bit/etc/

CMD ["/fluent-bit/bin/fluent-bit", "-c", "/fluent-bit/etc/fluent-bit.conf", "-e", "/fluent-bit/bin/out_newrelic.so"]
