def transfer(client, source, target, amount):
    return client.post("/api/v1/transfers", json={"source": source, "target": target, "amount": amount})


def test_transfer_moves_money(client, account):
    a, b = account(balance=10_000), account(owner="bob")
    r = transfer(client, a, b, 2_500)
    assert r.status_code == 201
    assert client.get(f"/api/v1/accounts/{a}").json()["balance"] == 7_500
    assert client.get(f"/api/v1/accounts/{b}").json()["balance"] == 2_500


def test_insufficient_funds_changes_nothing(client, account):
    a, b = account(balance=100), account(owner="bob")
    assert transfer(client, a, b, 101).status_code == 409
    assert client.get(f"/api/v1/accounts/{a}").json()["balance"] == 100


def test_currency_mismatch_is_refused(client, account):
    a, b = account(balance=100, currency="TND"), account(owner="bob", currency="EUR")
    assert transfer(client, a, b, 50).status_code == 409


def test_transfer_to_self_is_refused(client, account):
    a = account(balance=100)
    assert transfer(client, a, a, 50).status_code == 422


def test_transfer_to_unknown_account_is_404(client, account):
    a = account(balance=100)
    assert transfer(client, a, "nope", 50).status_code == 404
