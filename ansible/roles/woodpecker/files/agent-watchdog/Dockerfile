# Woodpecker agent watchdog: python3 (stdlib only) + the docker CLI and compose plugin.
# Base pinned by index digest (docker:29-cli, resolved 2026-12-03 with
# `docker buildx imagetools inspect`); bump deliberately.
FROM docker:29-cli@sha256:4e60c31615e83523afbb59773b25d055c0da9edcd5f80a4c6a6eebad49de1a25
RUN apk add --no-cache python3
COPY agent_watchdog.py /app/agent_watchdog.py
ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1 HOME=/tmp
ENTRYPOINT ["python3", "-I", "/app/agent_watchdog.py"]
