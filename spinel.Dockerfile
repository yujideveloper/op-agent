# Compiles op and op-agent with Spinel (https://github.com/matz/spinel) and
# tests the native binaries. Experimental. Run from the repository root:
#
#   docker build -f spinel.Dockerfile --target test .          # build and test
#   docker build -f spinel.Dockerfile --output tmp/spinel .    # write the binaries
#
# The binaries link against the image's glibc and may not start where
# glibc is older. Debian bookworm keeps that at glibc 2.35: Ubuntu 22.04
# and later run them.

FROM ruby:4.0-slim-bookworm@sha256:dc55d62d20a2260a19b16a2a74d12ee2adff854401b132ed3e4d44b15f0d1662 AS spinel

# script/update-spinel rewrites both from a release.
ARG SPINEL_VERSION=2026.12.22.1
ARG SPINEL_SHA256=25275d5aa3a71d3e6bee31b15479a54b2de46ad42e839c0ff033ce3a70b4d8ac

RUN apt-get update \
 && apt-get install -y --no-install-recommends build-essential ca-certificates curl procps xz-utils \
 && rm -rf /var/lib/apt/lists/*

# The release tarball carries the vendored parser, so make needs no network.
WORKDIR /opt
RUN tarball="spinel-$SPINEL_VERSION.tar.xz" \
 && curl -fsSLo "$tarball" "https://github.com/matz/spinel/releases/download/$SPINEL_VERSION/$tarball" \
 && echo "$SPINEL_SHA256  $tarball" | sha256sum -c - \
 && tar -xJf "$tarball" \
 && rm "$tarball" \
 && make -C "spinel-$SPINEL_VERSION" -j"$(nproc)" \
 && ln -s "/opt/spinel-$SPINEL_VERSION/spinel" /usr/local/bin/spinel
ENV SPINEL_HOME=/opt/spinel-$SPINEL_VERSION

FROM spinel AS build
WORKDIR /src
COPY Gemfile Gemfile.lock ./
RUN bundle install
COPY . .
RUN script/build-spinel /out

# The binaries carry Spinel's runtime and the Spinel packages they use, so
# Spinel's license and those of all its packages go with them.
RUN mkdir -p /out/licenses/spinel \
 && cp LICENSE /out/LICENSE \
 && cp "$SPINEL_HOME/LICENSE" /out/licenses/spinel/ \
 && cd "$SPINEL_HOME" \
 && find packages -mindepth 2 -maxdepth 2 \( -name 'LICENSE*' -o -name 'COPYING*' -o -name BSDL \) \
      -exec cp --parents {} /out/licenses/spinel/ \;

# The tests run on CRuby and drive the native binaries. They need a user
# other than root, who could write through the permissions they take away.
# The source moves away first, as it is not there where the binaries run.
FROM build AS test
RUN mv /src /test && useradd --create-home tester && chown -R tester /test
WORKDIR /test
USER tester
RUN OP_AGENT_TEST_BIN_DIR=/out bundle exec rspec spec/integration

FROM scratch AS binaries
COPY --from=build /out/ /
