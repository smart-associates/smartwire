# Airbyte connector image for IBM Netezza (source + destination in one).
# Airbyte invokes the entrypoint with spec/check/discover/read/write.
#
# Build from the repository root, because the image also takes the
# smartwire_async transport from smartwire-python-async (#16):
#   docker build -f smartwire-drivers/smartwire-airbyte/Dockerfile -t smartwire-airbyte .
#
# The base is pinned by digest, so that a scan sees the real versions.
# Dependabot (docker ecosystem) proposes each new digest.
FROM python:3.15-slim@sha256:65a65fc7b30b06cb6df4930fd4650697cb23f4c2698ab81fc87e4b031bc36928
# The connector needs only the standard library at run time. pip, setuptools
# and wheel are attack surface with no use here: the base image of 2026-11
# had two fixable High CVEs inside setuptools/_vendor (jaraco.context, wheel).
RUN python -m pip uninstall -y -q --root-user-action=ignore setuptools wheel pip
# Debian security fixes reach the archive before upstream rebuilds the base
# image (2026-11-10: zlib1g CVE-2026-76844 and CVE-2026-85091, fixed in
# +deb13u1). Apply them at build time; the CI scan checks the result.
RUN apt-get update -q \
 && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y -q --no-install-recommends \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /airbyte/integration_code
# smartwire_async is the pure-stdlib transport.
COPY smartwire-drivers/smartwire-airbyte/smartwire_airbyte ./smartwire_airbyte
COPY smartwire-drivers/smartwire-python-async/smartwire_async ./smartwire_async
ENV PYTHONPATH=/airbyte/integration_code
ENTRYPOINT ["python", "-m", "smartwire_airbyte"]
LABEL io.airbyte.name=smart-associates/source-destination-smartwire \
      io.airbyte.version=0.1.3
