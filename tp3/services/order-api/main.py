"""order-api (Service A): POST /order.

Validates the order, asks pricing-engine for the unit price, returns the total.
No telemetry library: Beyla observes it from the kernel.
"""

import os

import httpx
from fastapi import FastAPI, HTTPException
from pydantic import BaseModel, Field

PRICING_URL = os.getenv("PRICING_URL", "http://pricing-engine:8080")

app = FastAPI(title="order-api")
pricing = httpx.AsyncClient(base_url=PRICING_URL, timeout=30.0)


class Order(BaseModel):
    product_id: str = Field(min_length=1)
    quantity: int = Field(gt=0, le=1000)


@app.post("/order")
async def create_order(order: Order):
    resp = await pricing.get("/price", params={"product_id": order.product_id})
    if resp.status_code == 404:
        raise HTTPException(404, "unknown product")
    if resp.status_code != 200:
        # pricing-engine failed: the gateway answers 502
        raise HTTPException(502, "pricing-engine error")
    unit_price = resp.json()["unit_price"]
    return {
        "product_id": order.product_id,
        "quantity": order.quantity,
        "unit_price": unit_price,
        "total": round(unit_price * order.quantity, 2),
    }


@app.get("/healthz")
async def healthz():
    return {"status": "ok"}
