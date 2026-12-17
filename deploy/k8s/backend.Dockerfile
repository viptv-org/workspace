FROM debian:trixie-slim
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates ffmpeg sqlite3 \
    && apt-get clean && rm -rf /var/lib/apt/lists/*
COPY viptv-server REVISION /opt/viptv/
USER 1000:1000
WORKDIR /state
EXPOSE 8080
ENTRYPOINT ["/opt/viptv/viptv-server"]
