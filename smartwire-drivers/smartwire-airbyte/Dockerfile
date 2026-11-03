# Airbyte connector image for IBM Netezza (source + destination in one).
# Airbyte invokes the entrypoint with spec/check/discover/read/write.
#
# Build from the repository root, because the image also takes the
# smartwire_async transport from smartwire-python-async (#16):
#   docker build -f smartwire-drivers/smartwire-airbyte/Dockerfile -t smartwire-airbyte .
#
# The base is pinned by digest, so that a scan sees the real versions.
# Dependabot (docker ecosystem) proposes each new digest.
FROM python:3.11-slim@sha256:db20d8506e2f15b6db39b40b6015ca46bae855dec6dd326d462cfe79ae972893
# The connector needs only the standard library at run time. pip, setuptools
# and wheel are attack surface with no use here: the base image of 2026-11
# had two fixable High CVEs inside setuptools/_vendor (jaraco.context, wheel).
RUN python -m pip uninstall -y -q --root-user-action=ignore setuptools wheel pip
WORKDIR /airbyte/integration_code
# smartwire_async is the pure-stdlib transport.
COPY smartwire-drivers/smartwire-airbyte/smartwire_airbyte ./smartwire_airbyte
COPY smartwire-drivers/smartwire-python-async/smartwire_async ./smartwire_async
ENV PYTHONPATH=/airbyte/integration_code
ENTRYPOINT ["python", "-m", "smartwire_airbyte"]
LABEL io.airbyte.name=smart-associates/source-destination-smartwire \
      io.airbyte.version=0.1.0
