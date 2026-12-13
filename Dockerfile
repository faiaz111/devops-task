# syntax=docker/dockerfile:1

# One pinned base for both stages, so that compiled packages always match the
# Python version and C library they will run with.
FROM python:3.14.11-alpine3.25@sha256:fc403c2c50f4565c87acd31ec1c134cd3bbd7819a35f3018307515d7ed1f6c86 AS base

# ---- Stage 1: install the Python packages ----
FROM base AS builder

WORKDIR /build
# Copied before the code: this slow layer is reused until requirements.txt changes.
COPY requirements.txt .
RUN pip install --no-cache-dir --no-deps --require-hashes --target=/packages -r requirements.txt

COPY app/ /src/app/
# The final container has a read-only filesystem, so compile to bytecode now.
RUN python -m compileall -q /src/app

# ---- Stage 2: the image that ships ----
FROM base

# Nothing is installed at runtime, so remove pip and the CVEs that come with it.
RUN pip uninstall --yes --quiet --root-user-action=ignore pip \
    && rm -rf /usr/local/lib/python3.*/ensurepip

WORKDIR /srv
COPY --from=builder /packages /packages
COPY --from=builder /src/app /srv/app

ENV PYTHONPATH=/packages \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PORT=8080

# Build details come last, because they change on every build and would
# otherwise invalidate the cache of every layer after them.
ARG APP_VERSION=0.0.0-dev
ARG GIT_SHA=unknown
ENV APP_VERSION=${APP_VERSION}
LABEL org.opencontainers.image.title="hello-devops" \
      org.opencontainers.image.description="Small web service for a DevOps assessment" \
      org.opencontainers.image.source="https://github.com/faiaz111/devops-task" \
      org.opencontainers.image.version="${APP_VERSION}" \
      org.opencontainers.image.revision="${GIT_SHA}"

# A number and not a name, so that Kubernetes can verify runAsNonRoot.
USER 10001:10001

EXPOSE 8080

HEALTHCHECK --interval=15s --timeout=3s --start-period=10s --retries=3 \
    CMD ["sh", "-c", "wget -q -O /dev/null http://127.0.0.1:$PORT/health"]

# The list form starts Python directly as process 1. With a plain string, a shell
# would be process 1 and the app would never receive SIGTERM.
CMD ["python", "-m", "app.main"]
