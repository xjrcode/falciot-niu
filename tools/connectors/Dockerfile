FROM python:3.12-slim-bookworm AS base
ENV HOME=/home/niu
RUN useradd --create-home --uid 10001 niu
WORKDIR /home/niu
COPY demo.csv ./

FROM base AS binaries
ARG TARGETARCH
ARG TOOL
COPY download.py /tmp/
RUN python /tmp/download.py "$TOOL" "$TARGETARCH"

FROM base AS steampipe
COPY --from=binaries /usr/local/bin/steampipe /usr/local/bin/
ENV STEAMPIPE_UPDATE_CHECK=false
USER niu
COPY demo.csv /fixtures/demo.csv
RUN steampipe plugin install csv@1.3.0 && \
    printf 'connection "csv" {\n  plugin = "csv@1.3.0"\n  paths = ["/fixtures/demo.csv"]\n}\n' > .steampipe/config/csv.spc
RUN steampipe query "select 1"
CMD ["steampipe","service","start","--foreground","--database-listen","network"]

FROM debian:trixie-slim AS pawrly
RUN useradd --create-home --uid 10001 niu
WORKDIR /home/niu
COPY demo.csv ./
COPY --from=binaries /usr/local/bin/pawrly /usr/local/bin/
COPY pawrly.yaml ./
USER niu
RUN pawrly --no-remote sql "select code from data.demo"
ENTRYPOINT ["pawrly","--no-remote","--config","/home/niu/pawrly.yaml"]
CMD ["console","--addr","127.0.0.1:8787"]

FROM base AS duckdb
RUN pip install --no-cache-dir duckdb==1.5.3
COPY seed.py ./
CMD ["python","seed.py"]
