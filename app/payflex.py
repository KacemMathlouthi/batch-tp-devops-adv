"""PayFlex API: accounts, deposits, transfers and card payments.

State lives in memory (one process); amounts are integers in cents to avoid
floating-point rounding. Card numbers are PII: they are validated (Luhn),
then only the masked form is stored, returned or logged.
"""

import logging
import threading
import time
import uuid
from datetime import datetime, timezone
from typing import Literal

from fastapi import APIRouter, HTTPException, status
from pydantic import BaseModel, Field, field_validator

log = logging.getLogger("payflex")

router = APIRouter(prefix="/api/v1", tags=["payflex"])

Currency = Literal["TND", "EUR", "USD"]
MAX_AMOUNT = 100_000_000  # 1 000 000.00 in cents, per operation


# ── card helpers ────────────────────────────────────────────────────────
def normalize_card(number: str) -> str:
    return number.replace(" ", "").replace("-", "")


def luhn_valid(number: str) -> bool:
    """Luhn checksum, the check digit scheme used by every payment card."""
    digits = [int(d) for d in number]
    checksum = 0
    for i, d in enumerate(reversed(digits)):
        if i % 2 == 1:
            d *= 2
            if d > 9:
                d -= 9
        checksum += d
    return checksum % 10 == 0


def mask_card(number: str) -> str:
    return "**** **** **** " + number[-4:]


# ── models ──────────────────────────────────────────────────────────────
class AccountIn(BaseModel):
    owner: str = Field(min_length=1, max_length=80)
    currency: Currency


class Account(BaseModel):
    id: str
    owner: str
    currency: Currency
    balance: int
    created_at: datetime


class AmountIn(BaseModel):
    amount: int = Field(gt=0, le=MAX_AMOUNT)


class TransferIn(BaseModel):
    source: str
    target: str
    amount: int = Field(gt=0, le=MAX_AMOUNT)


class CardPaymentIn(BaseModel):
    account_id: str
    card_number: str
    amount: int = Field(gt=0, le=MAX_AMOUNT)
    merchant: str = Field(min_length=1, max_length=80)

    @field_validator("card_number")
    @classmethod
    def valid_card(cls, value: str) -> str:
        number = normalize_card(value)
        if not number.isdigit() or not 12 <= len(number) <= 19:
            raise ValueError("card number must have 12 to 19 digits")
        if not luhn_valid(number):
            raise ValueError("invalid card number (Luhn check failed)")
        return number


class Transaction(BaseModel):
    id: str
    account_id: str
    kind: Literal["deposit", "transfer_out", "transfer_in", "card_payment"]
    amount: int
    balance_after: int
    at: datetime
    details: dict[str, str] = {}


# ── store ───────────────────────────────────────────────────────────────
class Store:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.accounts: dict[str, Account] = {}
        self.transactions: dict[str, list[Transaction]] = {}

    def clear(self) -> None:
        with self.lock:
            self.accounts.clear()
            self.transactions.clear()

    def get(self, account_id: str) -> Account:
        account = self.accounts.get(account_id)
        if account is None:
            raise HTTPException(status.HTTP_404_NOT_FOUND, f"account {account_id} not found")
        return account

    def record(self, account: Account, kind: str, amount: int, **details: str) -> Transaction:
        tx = Transaction(
            id=uuid.uuid4().hex,
            account_id=account.id,
            kind=kind,
            amount=amount,
            balance_after=account.balance,
            at=datetime.now(timezone.utc),
            details=details,
        )
        self.transactions[account.id].append(tx)
        return tx


store = Store()


# ── routes ──────────────────────────────────────────────────────────────
@router.post("/accounts", status_code=status.HTTP_201_CREATED)
def create_account(body: AccountIn) -> Account:
    account = Account(
        id=uuid.uuid4().hex,
        owner=body.owner,
        currency=body.currency,
        balance=0,
        created_at=datetime.now(timezone.utc),
    )
    with store.lock:
        store.accounts[account.id] = account
        store.transactions[account.id] = []
    log.info("account created id=%s currency=%s", account.id, account.currency)
    return account


@router.get("/accounts/{account_id}")
def get_account(account_id: str) -> Account:
    with store.lock:
        return store.get(account_id)


@router.get("/accounts/{account_id}/transactions")
def list_transactions(account_id: str) -> list[Transaction]:
    with store.lock:
        store.get(account_id)
        return list(store.transactions[account_id])


@router.post("/accounts/{account_id}/deposits", status_code=status.HTTP_201_CREATED)
def deposit(account_id: str, body: AmountIn) -> Transaction:
    with store.lock:
        account = store.get(account_id)
        if account.balance + body.amount > MAX_AMOUNT * 10:
            raise HTTPException(status.HTTP_409_CONFLICT, "balance limit exceeded")
        account.balance += body.amount
        tx = store.record(account, "deposit", body.amount)
    log.info("deposit account=%s amount=%d", account_id, body.amount)
    return tx


@router.post("/transfers", status_code=status.HTTP_201_CREATED)
def transfer(body: TransferIn) -> list[Transaction]:
    if body.source == body.target:
        raise HTTPException(status.HTTP_422_UNPROCESSABLE_ENTITY, "source and target must differ")
    with store.lock:
        source = store.get(body.source)
        target = store.get(body.target)
        if source.currency != target.currency:
            raise HTTPException(status.HTTP_409_CONFLICT, "currency mismatch")
        if source.balance < body.amount:
            raise HTTPException(status.HTTP_409_CONFLICT, "insufficient funds")
        source.balance -= body.amount
        target.balance += body.amount
        out = store.record(source, "transfer_out", body.amount, counterparty=target.id)
        inc = store.record(target, "transfer_in", body.amount, counterparty=source.id)
    log.info("transfer source=%s target=%s amount=%d", source.id, target.id, body.amount)
    return [out, inc]


FRAUD_API_LATENCY = 0.08  # seconds: round trip to the external fraud-scoring service


def fraud_score(masked: str, amount: int) -> float:
    """Ask the external fraud-scoring service for a risk score.

    TP2 scenario "performance regression": the call is made while the store lock is held,
    so every request of the API waits for it. The sleep stands for the network round trip.
    """
    time.sleep(FRAUD_API_LATENCY)
    return 0.0


@router.post("/payments/card", status_code=status.HTTP_201_CREATED)
def card_payment(body: CardPaymentIn) -> Transaction:
    masked = mask_card(body.card_number)
    with store.lock:
        if fraud_score(masked, body.amount) > 0.9:
            raise HTTPException(status.HTTP_403_FORBIDDEN, "payment refused by fraud scoring")
        account = store.get(body.account_id)
        if account.balance < body.amount:
            raise HTTPException(status.HTTP_409_CONFLICT, "insufficient funds")
        account.balance -= body.amount
        tx = store.record(account, "card_payment", body.amount, card=masked, merchant=body.merchant)
    log.info("card payment account=%s card=%s amount=%d merchant=%s",
             account.id, masked, body.amount, body.merchant)
    return tx
