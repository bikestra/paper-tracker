# Build stage - every dependency has a prebuilt cp312 linux/amd64 wheel, so no
# compiler toolchain is needed (--only-binary fails fast if that ever changes)
FROM python:3.12-slim AS builder

WORKDIR /app
COPY requirements.txt .
# The optional proxy_ca secret lets cloud sessions build behind a TLS-terminating
# proxy (see scripts/deploy.sh). It is never written into the image.
RUN --mount=type=secret,id=proxy_ca \
    if [ -f /run/secrets/proxy_ca ]; then export PIP_CERT=/run/secrets/proxy_ca; fi; \
    pip install --no-cache-dir --only-binary=:all: -r requirements.txt

# Runtime stage - slim image
FROM python:3.12-slim

WORKDIR /app

# Copy installed packages from builder
COPY --from=builder /usr/local/lib/python3.12/site-packages /usr/local/lib/python3.12/site-packages
COPY --from=builder /usr/local/bin /usr/local/bin

# Copy application code
COPY app/ ./app/
COPY alembic/ ./alembic/
COPY alembic.ini .

# Run migrations and start server
CMD ["sh", "-c", "alembic upgrade head && uvicorn app.main:app --host 0.0.0.0 --port $PORT"]
