import json
import logging

import pytest
from fastapi.testclient import TestClient

from app.config import load_settings
from app.logs import JsonFormatter
from app.main import create_app


def make_client(**env) -> TestClient:
    return TestClient(create_app(load_settings({"APP_VERSION": "1.2.3", **env})))


@pytest.fixture
def client():
    with make_client() as c:
        yield c


def metric(client, name, **labels):
    """Read one sample from /metrics. Returns 0 when it does not exist yet."""
    wanted = {f'{k}="{v}"' for k, v in labels.items()}
    for line in client.get("/metrics").text.splitlines():
        if line.startswith(name + "{") and all(w in line for w in wanted):
            return float(line.rsplit(" ", 1)[1])
    return 0.0


def test_root_returns_the_documented_body(client):
    response = client.get("/")
    assert response.status_code == 200
    assert response.json() == {"message": "Hello from DevOps Task!", "status": "running", "version": "1.2.3"}


def test_health(client):
    response = client.get("/health")
    assert response.status_code == 200
    assert response.json() == {"status": "healthy"}


def test_metrics_count_requests_and_latency(client):
    labels = {"method": "GET", "path": "/"}
    count = metric(client, "http_requests_total", status="200", **labels)
    observed = metric(client, "http_request_duration_seconds_count", **labels)
    client.get("/")
    assert metric(client, "http_requests_total", status="200", **labels) == count + 1
    assert metric(client, "http_request_duration_seconds_count", **labels) == observed + 1


def test_unknown_paths_share_one_label(client):
    assert client.get("/wp-admin.php").status_code == 404
    body = client.get("/metrics").text
    assert "wp-admin" not in body
    assert 'path="unmatched"' in body


def test_errors_are_counted_and_do_not_leak_details(caplog):
    with make_client(ENABLE_FAULT_ROUTES="true") as client:
        labels = {"method": "GET", "path": "/simulate/error"}
        before = metric(client, "http_request_errors_total", **labels)
        with caplog.at_level(logging.ERROR, logger="app"):
            response = client.get("/simulate/error")
        assert response.status_code == 500
        assert "simulated failure" not in response.text
        assert metric(client, "http_request_errors_total", **labels) == before + 1
        assert any(r.message == "unhandled error" and r.exc_info for r in caplog.records)


def test_slow_route(client):
    with make_client(ENABLE_FAULT_ROUTES="true") as fault_client:
        assert fault_client.get("/simulate/slow?seconds=0").json() == {"slept": 0}


def test_fault_routes_are_off_by_default(client):
    assert client.get("/simulate/error").status_code == 404


def test_metrics_need_the_token_when_one_is_set():
    with make_client(METRICS_TOKEN="s3cret") as client:
        assert client.get("/metrics").status_code == 401
        assert client.get("/metrics", headers={"Authorization": "Bearer wrong"}).status_code == 401
        assert client.get("/metrics", headers={"Authorization": "Bearer s3cret"}).status_code == 200


def test_settings_defaults():
    settings = load_settings({})
    assert (settings.port, settings.log_level, settings.environment) == (8080, "INFO", "local")


@pytest.mark.parametrize("env", [{"PORT": "abc"}, {"PORT": "70000"}, {"LOG_LEVEL": "LOUD"}])
def test_bad_settings_stop_the_app_at_startup(env):
    with pytest.raises(ValueError):
        load_settings(env)


def test_log_lines_are_json():
    record = logging.LogRecord("app", logging.INFO, __file__, 1, "request handled", None, None)
    record.path, record.status = "/", 200
    line = json.loads(JsonFormatter("test", "1.2.3").format(record))
    assert line["level"] == "info"
    assert (line["message"], line["path"], line["status"]) == ("request handled", "/", 200)
    assert (line["environment"], line["version"]) == ("test", "1.2.3")


def test_tracing_adds_a_trace_id_to_logs(capsys, monkeypatch):
    from app.logs import setup_logging

    endpoint = "http://127.0.0.1:1"  # nothing listens here: exporting must not break requests
    monkeypatch.setenv("OTEL_EXPORTER_OTLP_ENDPOINT", endpoint)
    monkeypatch.setenv("OTEL_EXPORTER_OTLP_TIMEOUT", "1")
    setup_logging("INFO", "test", "1.2.3")
    with make_client(OTEL_EXPORTER_OTLP_ENDPOINT=endpoint) as client:
        assert client.get("/").status_code == 200
    lines = [json.loads(line) for line in capsys.readouterr().out.splitlines()]
    handled = next(line for line in lines if line["message"] == "request handled")
    assert len(handled["trace_id"]) == 32
