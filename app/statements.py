"""Monthly account statements (CSV export and totals).

TP2 scenario "coverage warning": this feature is shipped without unit tests.
"""

import csv
import io
from datetime import datetime

from fastapi import APIRouter, HTTPException, Query, status
from fastapi.responses import PlainTextResponse

from payflex import Transaction, store

router = APIRouter(prefix="/api/v1", tags=["statements"])

CREDITS = {"deposit", "transfer_in"}
DEBITS = {"transfer_out", "card_payment"}


def month_bounds(month: str) -> tuple[datetime, datetime]:
    try:
        start = datetime.strptime(month, "%Y-%m")
    except ValueError:
        raise HTTPException(status.HTTP_422_UNPROCESSABLE_ENTITY, "month must be YYYY-MM") from None
    if start.month == 12:
        end = start.replace(year=start.year + 1, month=1)
    else:
        end = start.replace(month=start.month + 1)
    return start, end


def in_month(tx: Transaction, start: datetime, end: datetime) -> bool:
    at = tx.at.replace(tzinfo=None)
    return start <= at < end


def totals(transactions: list[Transaction]) -> dict[str, int]:
    credit = sum(t.amount for t in transactions if t.kind in CREDITS)
    debit = sum(t.amount for t in transactions if t.kind in DEBITS)
    return {"credit": credit, "debit": debit, "net": credit - debit, "count": len(transactions)}


def to_csv(transactions: list[Transaction]) -> str:
    out = io.StringIO()
    writer = csv.writer(out)
    writer.writerow(["date", "kind", "amount", "balance_after", "details"])
    for t in transactions:
        sign = 1 if t.kind in CREDITS else -1
        details = " ".join(f"{k}={v}" for k, v in sorted(t.details.items()))
        writer.writerow([t.at.isoformat(), t.kind, sign * t.amount, t.balance_after, details])
    return out.getvalue()


def month_transactions(account_id: str, month: str) -> list[Transaction]:
    start, end = month_bounds(month)
    with store.lock:
        store.get(account_id)
        return [t for t in store.transactions[account_id] if in_month(t, start, end)]


@router.get("/accounts/{account_id}/statements/{month}")
def statement(account_id: str, month: str) -> dict:
    transactions = month_transactions(account_id, month)
    return {"account_id": account_id, "month": month, **totals(transactions)}


@router.get("/accounts/{account_id}/statements/{month}.csv", response_class=PlainTextResponse)
def statement_csv(account_id: str, month: str, separator: str = Query(",", max_length=1)) -> str:
    transactions = month_transactions(account_id, month)
    text = to_csv(transactions)
    if separator != ",":
        text = text.replace(",", separator)
    return text


def merchant_breakdown(transactions: list[Transaction]) -> list[dict]:
    spent: dict[str, int] = {}
    for t in transactions:
        if t.kind != "card_payment":
            continue
        merchant = t.details.get("merchant", "unknown")
        spent[merchant] = spent.get(merchant, 0) + t.amount
    ranked = sorted(spent.items(), key=lambda item: item[1], reverse=True)
    total = sum(spent.values()) or 1
    return [{"merchant": m, "amount": a, "share": round(100 * a / total, 1)} for m, a in ranked]


@router.get("/accounts/{account_id}/statements/{month}/merchants")
def statement_merchants(account_id: str, month: str) -> list[dict]:
    return merchant_breakdown(month_transactions(account_id, month))


@router.get("/accounts/{account_id}/years/{year}")
def yearly_summary(account_id: str, year: int) -> dict:
    if not 2000 <= year <= 2100:
        raise HTTPException(status.HTTP_422_UNPROCESSABLE_ENTITY, "year out of range")
    months = []
    for m in range(1, 13):
        month = f"{year}-{m:02d}"
        result = totals(month_transactions(account_id, month))
        if result["count"]:
            months.append({"month": month, **result})
    credit = sum(m["credit"] for m in months)
    debit = sum(m["debit"] for m in months)
    return {"account_id": account_id, "year": year, "credit": credit, "debit": debit,
            "net": credit - debit, "months": months}
