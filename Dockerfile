# Backend (FastAPI) production image.
#
# Two stages: `builder` resolves dependencies with uv (the project's
# existing, established dependency mechanism — not pip/poetry) into a
# virtualenv; `runtime` is a clean slim image that copies only that
# virtualenv and the application code — no uv, no pip cache, no build
# tools ship in the final image. See
# docs/architecture/decisions/012-deployment-architecture.md, "Backend
# image," for the full reasoning.

# ---- builder -----------------------------------------------------------------
FROM python:3.12-slim AS builder

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    UV_LINK_MODE=copy

RUN pip install --no-cache-dir uv==0.11.2

WORKDIR /srv

# Dependencies before application code so this layer is cached across code
# changes — only pyproject.toml/uv.lock changes bust it. --frozen makes
# the install deterministic (fails rather than silently re-resolving if
# uv.lock is out of date); --no-dev excludes dev-only tooling (pytest,
# ruff, pyright) from the resolved set entirely.
COPY pyproject.toml uv.lock ./
RUN uv sync --frozen --no-install-project --no-dev

# ---- runtime -------------------------------------------------------------------
FROM python:3.12-slim AS runtime
# Apply only the Debian Trixie fixes flagged in the Python runtime images:
# apt (CVE-2026-109518), zlib (CVE-2026-85091), and libzstd (CVE-2026-124851).
# These floors let later security revisions through and fail closed if a fix
# is unavailable. Remove a floor once the base image ships the fixed package.
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install --yes --no-install-recommends \
        --only-upgrade apt libapt-pkg7.0 zlib1g libzstd1 \
    && dpkg --compare-versions "$(dpkg-query --show --showformat='${Version}' apt)" ge 3.0.4 \
    && dpkg --compare-versions "$(dpkg-query --show --showformat='${Version}' libapt-pkg7.0)" ge 3.0.4 \
    && dpkg --compare-versions "$(dpkg-query --show --showformat='${Version}' zlib1g)" ge '1:1.3.dfsg+really1.3.1-1+deb13u1' \
    && dpkg --compare-versions "$(dpkg-query --show --showformat='${Version}' libzstd1)" ge '1.5.7+dfsg-1+deb13u1' \
    && rm -rf /var/lib/apt/lists/*
# The base image's system pip is never used at runtime (everything runs from
# /srv/.venv, which has no pip), so it is removed rather than shipped.
RUN python -m pip uninstall --yes pip

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PATH="/srv/.venv/bin:${PATH}" \
    HOST=0.0.0.0 \
    PORT=8000 \
    ENVIRONMENT=production \
    DEBUG=false
# ENVIRONMENT/DEBUG default to non-local here on purpose: a container that
# forgets to set them must NOT inherit the local-development defaults (docs
# served, plain-http identity URLs, auth optional). docker-compose.yml and the
# Kubernetes ConfigMap override ENVIRONMENT explicitly. Alembic (the migration
# service/Job uses this same image) does not require authentication settings.

# A dedicated, unprivileged user — the application never runs as root. The uid/gid are fixed
# (10001) instead of whatever useradd picks, so the final USER can be numeric: Kubernetes can
# only verify `runAsNonRoot` against a numeric image user, and infra/kubernetes/
# backend-deployment.yaml's fsGroup must equal this gid
# (backend/tests/unit/test_k8s_pod_security.py checks both).
RUN groupadd --system --gid 10001 app \
    && useradd --system --uid 10001 --gid 10001 --no-create-home app

WORKDIR /srv

COPY --from=builder /srv/.venv /srv/.venv
COPY backend/app ./app
# alembic/alembic.ini are included so the *same* image can also run
# `alembic upgrade head` as a one-off command (docker-compose.yml's
# `migrate` service, infra/kubernetes/migration-job.yaml) — migrations
# are never run implicitly by the API server itself on startup; see
# docs/architecture/decisions/012-deployment-architecture.md, "Migration
# strategy."
COPY backend/alembic ./alembic
COPY backend/alembic.ini ./alembic.ini
COPY backend/scripts/docker_healthcheck.py ./docker_healthcheck.py

# The app writes nothing under /srv at runtime (DOCUMENT_STORAGE_DIR is a
# separate, explicitly volumed path — see docker-compose.yml) — chown is
# only so `app` can read everything it needs and alembic can write its
# own transient state if ever required.
RUN chown -R app:app /srv

# `useradd --no-create-home` leaves `$HOME` unset/unwritable. That broke
# the Research Agent in Docker specifically (never locally, where a real
# user always has a writable home): sentence-transformers' lazy model
# load (app.embeddings.providers.local) downloads to huggingface_hub's
# cache under `$HOME/.cache`, which failed with `PermissionError: [Errno
# 13] Permission denied: '/home/app'` on first use — every research
# request failed with an opaque "research agent failed to complete the
# task" until this was diagnosed via the exc_info logging fix (see
# app.core.logging). Mirrors the same fix already applied to the
# Streamlit frontend's Dockerfile for its own $HOME-needing cache dir.
RUN mkdir -p /home/app && chown -R app:app /home/app
ENV HOME=/home/app

# Numeric, not `app`: the same user (see the groupadd/useradd above), in a form Kubernetes can
# check against `runAsNonRoot` without reading /etc/passwd.
USER 10001:10001

EXPOSE 8000

# A pure-Python check (no curl/wget installed, keeping the image minimal)
# against the real /health liveness endpoint — see docker_healthcheck.py's
# own docstring for why /health, not /health/ready.
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD ["python", "docker_healthcheck.py"]

# Shell form so $HOST/$PORT are expanded and are configurable without a
# rebuild; `exec` replaces the shell with uvicorn so it becomes PID 1 and
# receives SIGTERM directly from Docker/Kubernetes for a graceful
# shutdown — no separate init/supervisor process is introduced.
CMD exec uvicorn app.main:app --host "$HOST" --port "$PORT"
