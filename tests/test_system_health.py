"""Runs the real script against the machine the tests run on (Linux only)."""

import http.server
import json
import pathlib
import subprocess
import sys
import threading

import pytest

pytestmark = pytest.mark.skipif(sys.platform != "linux", reason="the script reads /proc")
SCRIPT = pathlib.Path(__file__).parent.parent / "scripts" / "system_health.sh"
NEVER = ["--cpu", "100", "--mem", "100", "--disk", "100"]


def run(tmp_path, *args, env=None):
    command = ["bash", str(SCRIPT), "--log-file", str(tmp_path / "health_log.txt"), *args]
    return subprocess.run(command, capture_output=True, text=True, env=env and {"PATH": "/usr/bin:/bin", **env})


def test_json_report_is_valid_and_logged(tmp_path):
    result = run(tmp_path, "--json")
    report = json.loads(result.stdout)
    assert report["disks"] and len(report["top_processes"]) == 5 and len(report["load"]) == 3
    assert {"healthy": 0, "warning": 1, "critical": 2}[report["status"]] == result.returncode
    assert json.loads((tmp_path / "health_log.txt").read_text()) == report


def test_text_report_is_appended(tmp_path):
    run(tmp_path)
    run(tmp_path)
    log = (tmp_path / "health_log.txt").read_text()
    assert log.count("Top 5 processes by memory") == 2


def test_warning_is_exit_code_1(tmp_path):
    report = json.loads(run(tmp_path, "--json").stdout)
    memory = report["mem_percent"]
    if memory >= 95 or any(disk["used_percent"] == 100 for disk in report["disks"]):
        pytest.skip("this machine has full memory or a full disk, which is always critical")
    result = run(tmp_path, *NEVER, "--mem", str(memory - 1 if memory else 0))
    assert result.returncode == 1
    assert "[WARNING] Memory usage is high" in result.stdout


def test_critical_is_exit_code_2(tmp_path):
    # A CPU threshold of 0 makes 50% critical, so load one CPU per core while checking.
    script = "for i in $(seq $(nproc)); do timeout 4 sh -c 'while :; do :; done' & done; sleep 1; exec bash \"$@\""
    command = ["bash", "-c", script, "-", str(SCRIPT), "--log-file", str(tmp_path / "log"), *NEVER, "--cpu", "0"]
    result = subprocess.run(command, capture_output=True, text=True)
    assert result.returncode == 2, result.stdout
    assert "[WARNING] CPU usage is critical" in result.stdout


@pytest.mark.parametrize(
    "args", [["--cpu"], ["--cpu", "abc"], ["--disk", "101"], ["--keep", "0"], ["--nope"], ["--mem", "-5"]]
)
def test_wrong_options_are_exit_code_3(tmp_path, args):
    result = run(tmp_path, *args)
    assert result.returncode == 3
    assert "[ERROR]" in result.stderr


def test_unwritable_log_is_exit_code_3(tmp_path):
    assert run(tmp_path, "--log-file", "/no/such/dir/log.txt").returncode == 3


def test_numbers_with_a_leading_zero_are_decimal(tmp_path):
    assert run(tmp_path, "--disk", "08", "--quiet").returncode in (0, 1, 2)


def test_help(tmp_path):
    result = run(tmp_path, "--help")
    assert result.returncode == 0
    assert "Exit codes:" in result.stdout


def test_rotation_keeps_a_fixed_number_of_files(tmp_path):
    log = tmp_path / "health_log.txt"
    for i in range(4):
        log.write_text(str(i) * 2048)
        run(tmp_path, "--max-size-kb", "1", "--keep", "2", "--quiet")
    assert sorted(p.name for p in tmp_path.iterdir()) == [
        "health_log.txt",
        "health_log.txt.1",
        "health_log.txt.2",
        "health_log.txt.lock",
    ]
    assert (tmp_path / "health_log.txt.1").read_text().startswith("3")
    assert (tmp_path / "health_log.txt.2").read_text().startswith("2")


def test_webhook_receives_warnings_only(tmp_path):
    received = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            received.append(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))
            self.send_response(200)
            self.end_headers()

        def log_message(self, *_):
            pass

    server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    env = {"HEALTH_WEBHOOK_URL": f"http://127.0.0.1:{server.server_port}/hook"}
    assert run(tmp_path, *NEVER, "--mem", "0", env=env).returncode in (1, 2)
    server.shutdown()
    assert len(received) == 1
    assert "Memory usage" in received[0]["text"]


def test_webhook_failure_does_not_change_the_result(tmp_path):
    result = run(tmp_path, *NEVER, "--mem", "0", env={"HEALTH_WEBHOOK_URL": "http://127.0.0.1:1/"})
    assert result.returncode in (1, 2)
    assert "could not send the webhook" in result.stderr
