"""Unit tests for the app. Run them with:  pytest"""

from fastapi.testclient import TestClient

from app import __version__
from app.main import app

# TestClient calls the app directly in memory: no real server or network needed.
client = TestClient(app)


def test_health_returns_ok():
    response = client.get("/health")

    assert response.status_code == 200
    assert response.json() == {"status": "ok"}


def test_root_reports_version_and_commit(monkeypatch):
    # monkeypatch temporarily sets an environment variable just for this test
    monkeypatch.setenv("GIT_SHA", "abc1234")

    response = client.get("/")

    assert response.status_code == 200
    body = response.json()
    assert body["version"] == __version__
    assert body["commit"] == "abc1234"


def test_commit_is_unknown_when_not_set(monkeypatch):
    monkeypatch.delenv("GIT_SHA", raising=False)

    response = client.get("/")

    assert response.json()["commit"] == "unknown"
