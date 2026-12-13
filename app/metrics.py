"""Prometheus metrics, following the RED method: rate, errors, duration."""

from prometheus_client import Counter, Gauge, Histogram

REQUESTS = Counter(
    "http_requests_total",
    "HTTP requests handled, by method, route and status code.",
    ["method", "path", "status"],
)
ERRORS = Counter(
    "http_request_errors_total",
    "HTTP requests that ended in a 5xx response.",
    ["method", "path"],
)
LATENCY = Histogram(
    "http_request_duration_seconds",
    "Time taken to handle an HTTP request.",
    ["method", "path"],
    # The service answers in a few milliseconds, so the small buckets matter most.
    buckets=(0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5),
)
APP_INFO = Gauge("app_info", "Always 1. The labels carry build information.", ["version", "environment"])
