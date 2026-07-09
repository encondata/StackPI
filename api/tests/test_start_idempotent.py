"""start_reader is idempotent: it stops the reader first so starting an
already-reading FX9600 succeeds (the reader rejects /cloud/start when already
started). The pre-start stop is best-effort — its failure must not block start.
"""
from app import rfid_status as rs

_READER = {"address": "10.0.0.5", "scheme": "https",
           "admin_username": "admin", "admin_password": "pw"}


def _mock_common(monkeypatch):
    monkeypatch.setattr(rs, "_get_reader_row", lambda rid: dict(_READER))
    monkeypatch.setattr(rs, "_login", lambda reader: "tok")
    monkeypatch.setattr(rs, "_get_status", lambda reader, token: {"radioActivity": "active"})
    monkeypatch.setattr(rs, "_save_status", lambda rid, status: True)


def test_start_reader_stops_then_starts(monkeypatch):
    _mock_common(monkeypatch)
    calls = []
    monkeypatch.setattr(rs, "_put_action", lambda reader, token, path, body=None: calls.append(path))
    out = rs.start_reader(3)
    assert out["ok"] is True
    assert calls == ["/cloud/stop", "/cloud/start"]  # stop first, then start


def test_start_reader_ignores_prestart_stop_failure(monkeypatch):
    _mock_common(monkeypatch)
    calls = []

    def fake_put(reader, token, path, body=None):
        if path == "/cloud/stop":
            raise RuntimeError("reader not reading")
        calls.append(path)

    monkeypatch.setattr(rs, "_put_action", fake_put)
    out = rs.start_reader(3)
    assert out["ok"] is True
    assert calls == ["/cloud/start"]  # stop raised (ignored), start still ran


def test_start_reader_reports_start_failure(monkeypatch):
    _mock_common(monkeypatch)

    def fake_put(reader, token, path, body=None):
        if path == "/cloud/start":
            raise RuntimeError("start HTTP 500")

    monkeypatch.setattr(rs, "_put_action", fake_put)
    monkeypatch.setattr(rs, "_save_error", lambda rid, msg: True)
    out = rs.start_reader(3)
    assert out["ok"] is False
    assert "start HTTP 500" in out["error"]


def test_stop_reader_only_stops(monkeypatch):
    _mock_common(monkeypatch)
    calls = []
    monkeypatch.setattr(rs, "_put_action", lambda reader, token, path, body=None: calls.append(path))
    out = rs.stop_reader(3)
    assert out["ok"] is True
    assert calls == ["/cloud/stop"]  # stop path unchanged, no pre-stop start
