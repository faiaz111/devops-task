"""All settings come from environment variables, read once at startup."""

import os
from dataclasses import dataclass

LOG_LEVELS = ("DEBUG", "INFO", "WARNING", "ERROR")


@dataclass(frozen=True)
class Settings:
    port: int
    log_level: str
    environment: str
    version: str
    metrics_token: str
    enable_fault_routes: bool
    otlp_endpoint: str


def load_settings(env=os.environ) -> Settings:
    """Build Settings from the environment, and fail fast on a bad value."""
    port = int(env.get("PORT", "8080"))
    if not 1 <= port <= 65535:
        raise ValueError(f"PORT must be between 1 and 65535, got {port}")

    log_level = env.get("LOG_LEVEL", "INFO").upper()
    if log_level not in LOG_LEVELS:
        raise ValueError(f"LOG_LEVEL must be one of {LOG_LEVELS}, got {log_level}")

    return Settings(
        port=port,
        log_level=log_level,
        environment=env.get("APP_ENV", "local"),
        version=env.get("APP_VERSION", "0.0.0-dev"),
        metrics_token=env.get("METRICS_TOKEN", ""),
        enable_fault_routes=env.get("ENABLE_FAULT_ROUTES", "false").lower() == "true",
        otlp_endpoint=env.get("OTEL_EXPORTER_OTLP_ENDPOINT", ""),
    )
