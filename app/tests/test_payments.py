import logging

VISA_TEST = "4111 1111 1111 1111"


def pay(client, account_id, amount=1_000, card=VISA_TEST):
    return client.post("/api/v1/payments/card", json={
        "account_id": account_id, "card_number": card, "amount": amount, "merchant": "Monoprix",
    })


def test_card_payment_debits_and_masks(client, account):
    acc = account(balance=5_000)
    r = pay(client, acc)
    assert r.status_code == 201
    body = r.json()
    assert body["balance_after"] == 4_000
    assert body["details"]["card"] == "**** **** **** 1111"
    assert "4111111111111111" not in r.text


def test_invalid_card_is_refused(client, account):
    acc = account(balance=5_000)
    r = pay(client, acc, card="4111 1111 1111 1112")
    assert r.status_code == 422
    assert "Luhn" in r.text


def test_card_with_letters_is_refused(client, account):
    acc = account(balance=5_000)
    assert pay(client, acc, card="4111-abcd-1111-1111").status_code == 422


def test_card_payment_without_funds_is_refused(client, account):
    acc = account(balance=500)
    assert pay(client, acc, amount=1_000).status_code == 409


def test_full_card_number_never_reaches_the_logs(client, account, caplog):
    """PII regression test: only the masked card may be logged."""
    acc = account(balance=5_000)
    with caplog.at_level(logging.INFO, logger="payflex"):
        pay(client, acc)
    assert "**** **** **** 1111" in caplog.text
    assert "4111111111111111" not in caplog.text
