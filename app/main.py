"""A small web service: /, /health and /metrics."""

import asyncio
import hmac
import logging
import time
from contextlib import asynccontextmanager

import uvicorn
from fastapi import FastAPI, Header, HTTPException, Request
from fastapi.responses import JSONResponse, Response
from prometheus_client import CONTENT_TYPE_LATEST, generate_latest

from app.config import Settings, load_settings
from app.logs import setup_logging
from app.metrics import APP_INFO, ERRORS, LATENCY, REQUESTS

log = logging.getLogger("app")

QUIET_PATHS = {"/health", "/metrics"}


def create_app(settings: Settings) -> FastAPI:
    tracer_provider = None

    @asynccontextmanager
    async def lifespan(_: FastAPI):
        log.info("application started")
        yield
        # Uvicorn runs this after SIGTERM, once in-flight requests have finished.
        if tracer_provider:
            tracer_provider.shutdown()  # send the spans that are still in memory
        log.info("application stopped")

    app = FastAPI(title="hello-devops", version=settings.version, lifespan=lifespan, docs_url=None, redoc_url=None)
    APP_INFO.labels(settings.version, settings.environment).set(1)

    @app.middleware("http")
    async def observe(request: Request, call_next):
        """Measure and log every request in one place."""
        start = time.perf_counter()
        # Only known routes become label values. Otherwise a scanner that requests
        # thousands of random URLs would create thousands of time series.
        path = request.url.path if request.url.path in known_paths else "unmatched"
        try:
            response = await call_next(request)
        except Exception:
            log.exception("unhandled error", extra={"method": request.method, "path": path})
            response = JSONResponse({"detail": "Internal Server Error"}, status_code=500)
        duration = time.perf_counter() - start

        REQUESTS.labels(request.method, path, response.status_code).inc()
        LATENCY.labels(request.method, path).observe(duration)
        if response.status_code >= 500:
            ERRORS.labels(request.method, path).inc()

        if response.status_code >= 500:
            level = logging.ERROR
        elif path in QUIET_PATHS:
            level = logging.DEBUG
        else:
            level = logging.INFO
        log.log(
            level,
            "request handled",
            extra={
                "method": request.method,
                "path": path,
                "status": response.status_code,
                "duration_ms": round(duration * 1000, 2),
            },
        )
        return response

    @app.get("/")
    async def root():
        return {"message": "Hello from DevOps Task!", "status": "running", "version": settings.version}

    @app.get("/health")
    async def health():
        return {"status": "healthy"}

    @app.get("/metrics")
    async def metrics(authorization: str = Header(default="")):
        expected = f"Bearer {settings.metrics_token}"
        # compare_digest takes the same time for any wrong value, so the token cannot
        # be guessed character by character from response times.
        if settings.metrics_token and not hmac.compare_digest(authorization.encode(), expected.encode()):
            raise HTTPException(status_code=401, detail="Missing or wrong bearer token")
        return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)

    if settings.enable_fault_routes:
        # Only for demos: lets a reviewer create an error spike or slow requests.
        @app.get("/simulate/error")
        async def simulate_error():
            raise RuntimeError("simulated failure")

        @app.get("/simulate/slow")
        async def simulate_slow(seconds: float = 1.0):
            await asyncio.sleep(min(max(seconds, 0), 10))
            return {"slept": seconds}

    known_paths = {route.path for route in app.routes}

    if settings.otlp_endpoint:
        from app.tracing import setup_tracing

        tracer_provider = setup_tracing(app, settings.version, settings.environment)

    return app


def main() -> None:
    settings = load_settings()
    setup_logging(settings.log_level, settings.environment, settings.version)
    uvicorn.run(
        create_app(settings),
        host="0.0.0.0",  # noqa: S104 - a container must listen on all interfaces
        port=settings.port,
        log_config=None,  # keep the JSON logging configured above
        access_log=False,  # the middleware already logs each request
        server_header=False,
        timeout_graceful_shutdown=20,  # seconds given to in-flight requests after SIGTERM
    )


if __name__ == "__main__":
    main()
