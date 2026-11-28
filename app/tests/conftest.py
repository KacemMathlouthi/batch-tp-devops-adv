import pytest
from fastapi.testclient import TestClient

from main import app
from payflex import store


@pytest.fixture
def client():
    store.clear()
    with TestClient(app) as c:
        yield c


@pytest.fixture
def account(client):
    """Factory: create an account, optionally funded."""
    def make(owner="alice", currency="TND", balance=0):
        acc = client.post("/api/v1/accounts", json={"owner": owner, "currency": currency}).json()
        if balance:
            client.post(f"/api/v1/accounts/{acc['id']}/deposits", json={"amount": balance})
        return acc["id"]
    return make
