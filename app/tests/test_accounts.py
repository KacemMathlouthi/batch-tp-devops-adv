def test_create_and_get_account(client):
    r = client.post("/api/v1/accounts", json={"owner": "alice", "currency": "EUR"})
    assert r.status_code == 201
    acc = r.json()
    assert acc["balance"] == 0 and acc["currency"] == "EUR"
    assert client.get(f"/api/v1/accounts/{acc['id']}").json() == acc


def test_unknown_account_is_404(client):
    assert client.get("/api/v1/accounts/nope").status_code == 404


def test_unsupported_currency_is_rejected(client):
    r = client.post("/api/v1/accounts", json={"owner": "bob", "currency": "GBP"})
    assert r.status_code == 422


def test_deposit_updates_balance_and_history(client, account):
    acc = account()
    r = client.post(f"/api/v1/accounts/{acc}/deposits", json={"amount": 5000})
    assert r.status_code == 201 and r.json()["balance_after"] == 5000
    history = client.get(f"/api/v1/accounts/{acc}/transactions").json()
    assert [t["kind"] for t in history] == ["deposit"]


def test_deposit_must_be_positive(client, account):
    acc = account()
    assert client.post(f"/api/v1/accounts/{acc}/deposits", json={"amount": 0}).status_code == 422


def test_deposit_above_balance_limit_is_refused(client, account):
    acc = account(balance=100_000_000)
    for _ in range(9):
        client.post(f"/api/v1/accounts/{acc}/deposits", json={"amount": 100_000_000})
    r = client.post(f"/api/v1/accounts/{acc}/deposits", json={"amount": 1})
    assert r.status_code == 409


def test_history_of_unknown_account_is_404(client):
    assert client.get("/api/v1/accounts/nope/transactions").status_code == 404
