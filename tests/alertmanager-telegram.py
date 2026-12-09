import json
import subprocess
import sys
import tempfile
from pathlib import Path

import yaml


def render(template_path: str, payload: dict) -> str:
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
        json.dump(payload, f)
        data_path = f.name
    try:
        result = subprocess.run(
            [
                "amtool",
                "template",
                "render",
                "--template.type=html",
                f"--template.glob={template_path}",
                '--template.text={{ template "telegram.message" . }}',
                f"--template.data={data_path}",
            ],
            check=True,
            capture_output=True,
            text=True,
        )
        return result.stdout
    finally:
        Path(data_path).unlink(missing_ok=True)


def main() -> None:
    config_path, domain = sys.argv[1], sys.argv[2]
    raw_config = Path(config_path).read_text()

    # Validate the Alertmanager config with dummy secret values.
    substituted = raw_config.replace("$TELEGRAM_BOT_TOKEN", "123:test").replace(
        "$TELEGRAM_CHAT_ID", "12345"
    )
    with tempfile.NamedTemporaryFile("w", suffix=".yml", delete=False) as f:
        f.write(substituted)
        temp_config = f.name
    try:
        subprocess.run(["amtool", "check-config", temp_config], check=True)
    finally:
        Path(temp_config).unlink(missing_ok=True)

    parsed = yaml.safe_load(substituted)
    templates = parsed.get("templates", [])
    assert len(templates) == 1, f"expected 1 template, got {templates}"
    template_path = templates[0]

    # 1. Critical firing alert
    firing_critical = render(
        template_path,
        {
            "receiver": "telegram",
            "status": "firing",
            "commonLabels": {"alertname": "ContainerDown", "severity": "critical"},
            "alerts": [
                {
                    "status": "firing",
                    "labels": {
                        "alertname": "ContainerDown",
                        "severity": "critical",
                        "service": "jackett",
                        "instance": "http://10.0.1.8:9112/health",
                    },
                    "annotations": {
                        "summary": "jackett is unreachable",
                        "description": "The blackbox probe against http://10.0.1.8:9112/health has been failing for more than 5 minutes.",
                    },
                    "startsAt": "2026-12-09T18:05:00Z",
                    "endsAt": "0001-01-01T00:00:00Z",
                    "generatorURL": "http://serverone:9090/graph?g0.expr=up",
                }
            ],
        },
    )
    assert "🔴 <b>CRITICAL</b> · <b>ContainerDown</b>" in firing_critical, (
        firing_critical
    )
    assert "<b>jackett is unreachable</b>" in firing_critical, firing_critical
    assert "Since Dec 09 19:05 CET" in firing_critical, firing_critical
    assert f'href="https://grafana.{domain}"' in firing_critical, firing_critical
    assert "serverone:9090" not in firing_critical, firing_critical

    # 2. Warning firing alert with HTML-sensitive characters
    firing_warning = render(
        template_path,
        {
            "receiver": "telegram",
            "status": "firing",
            "commonLabels": {"alertname": "SystemdUnitFailed", "severity": "warning"},
            "alerts": [
                {
                    "status": "firing",
                    "labels": {
                        "alertname": "SystemdUnitFailed",
                        "severity": "warning",
                        "host": "serverone",
                        "name": "a&b<test>.service",
                    },
                    "annotations": {
                        "summary": "Systemd unit a&b<test>.service failed on serverone",
                        "description": "The unit has been in the failed state for more than 5 minutes.",
                    },
                    "startsAt": "2026-12-09T18:05:00Z",
                    "endsAt": "0001-01-01T00:00:00Z",
                }
            ],
        },
    )
    assert "🟡 <b>WARNING</b> · <b>SystemdUnitFailed</b>" in firing_warning, (
        firing_warning
    )
    assert "a&amp;b&lt;test&gt;.service" in firing_warning, firing_warning

    # 3. Resolved alert
    resolved = render(
        template_path,
        {
            "receiver": "telegram",
            "status": "resolved",
            "commonLabels": {"alertname": "ContainerDown", "severity": "critical"},
            "alerts": [
                {
                    "status": "resolved",
                    "labels": {
                        "alertname": "ContainerDown",
                        "severity": "critical",
                        "service": "jackett",
                    },
                    "annotations": {
                        "summary": "jackett is unreachable",
                        "description": "The blackbox probe against http://10.0.1.8:9112/health has been failing for more than 5 minutes.",
                    },
                    "startsAt": "2026-12-09T18:05:00Z",
                    "endsAt": "2026-12-09T18:12:00Z",
                }
            ],
        },
    )
    assert "✅ <b>RESOLVED</b> · <b>ContainerDown</b>" in resolved, resolved
    assert "<b>jackett is unreachable</b>" in resolved, resolved
    assert "Dec 09 19:05 CET → Dec 09 19:12 CET" in resolved, resolved
    assert "has been failing" not in resolved, resolved


if __name__ == "__main__":
    main()
