"""Structured logging: one JSON object per line on stdout."""

import json
import logging
import sys
from datetime import UTC, datetime

from opentelemetry import trace

# Extra fields the app may attach to a log line with logger.info(..., extra={...}).
EXTRA_FIELDS = ("method", "path", "status", "duration_ms", "signal")


class JsonFormatter(logging.Formatter):
    def __init__(self, environment: str, version: str):
        super().__init__()
        self.static = {"environment": environment, "version": version}

    def format(self, record: logging.LogRecord) -> str:
        line = {
            "timestamp": datetime.fromtimestamp(record.created, UTC).isoformat(timespec="milliseconds"),
            "level": record.levelname.lower(),
            "logger": record.name,
            "message": record.getMessage(),
            **self.static,
        }
        for field in EXTRA_FIELDS:
            if hasattr(record, field):
                line[field] = getattr(record, field)

        # Adding the trace ID is what lets Grafana jump from a log line to its trace.
        span = trace.get_current_span().get_span_context()
        if span.is_valid:
            line["trace_id"] = trace.format_trace_id(span.trace_id)

        if record.exc_info:
            line["exception"] = self.formatException(record.exc_info)
        return json.dumps(line)


def setup_logging(level: str, environment: str, version: str) -> None:
    handler = logging.StreamHandler(sys.stdout)
    handler.setFormatter(JsonFormatter(environment, version))
    logging.basicConfig(level=level, handlers=[handler], force=True)

    # Uvicorn installs its own plain-text handlers. Remove them so that its messages
    # go through the JSON handler above.
    for name in ("uvicorn", "uvicorn.error", "uvicorn.access"):
        logger = logging.getLogger(name)
        logger.handlers.clear()
        logger.propagate = True
