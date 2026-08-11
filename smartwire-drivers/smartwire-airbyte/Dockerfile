# Airbyte connector image for IBM Netezza (source + destination in one).
# Airbyte invokes the entrypoint with spec/check/discover/read/write.
FROM python:3.11-slim
WORKDIR /airbyte/integration_code
# smartwire_async is the pure-stdlib transport (vendored alongside for the image).
COPY smartwire_airbyte ./smartwire_airbyte
COPY vendor/smartwire_async ./smartwire_async
ENV PYTHONPATH=/airbyte/integration_code
ENTRYPOINT ["python", "-m", "smartwire_airbyte"]
LABEL io.airbyte.name=smart-associates/source-destination-smartwire \
      io.airbyte.version=0.1.0
