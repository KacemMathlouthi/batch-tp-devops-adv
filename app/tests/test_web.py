def test_index_page(client):
    r = client.get("/")
    assert r.status_code == 200
    assert "batch-tp-devops-adv" in r.text


def test_version(client):
    assert set(client.get("/version").json()) == {"version", "pod"}


def test_healthz(client):
    assert client.get("/healthz").json() == {"status": "ok"}
