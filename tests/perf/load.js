// PayFlex load test (k6).
// Thresholds here are the CRITICAL limits: if one is crossed, k6 exits non-zero and the
// pipeline stops. The stricter target (p95 < 200 ms, errors < 1 %) is checked afterwards by
// ci/gate.py, which only raises a warning when it is missed.
import http from "k6/http";
import { check, group } from "k6";

const BASE = __ENV.BASE_URL || "http://localhost:8000";
const JSON_HEADERS = { headers: { "Content-Type": "application/json" } };

export const options = {
  scenarios: {
    payflex: {
      executor: "ramping-vus",
      startVUs: 0,
      stages: [
        { duration: "10s", target: 20 },   // ramp up
        { duration: "30s", target: 20 },   // steady load
        { duration: "5s", target: 0 },     // ramp down
      ],
    },
  },
  thresholds: {
    http_req_duration: [{ threshold: "p(95)<500", abortOnFail: true, delayAbortEval: "10s" }],
    http_req_failed: [{ threshold: "rate<0.02", abortOnFail: true, delayAbortEval: "10s" }],
    checks: ["rate>0.98"],
  },
  summaryTrendStats: ["avg", "min", "med", "p(90)", "p(95)", "p(99)", "max"],
};

// One funded account per virtual user, plus a shared receiving account.
export function setup() {
  const create = (owner) =>
    http.post(`${BASE}/api/v1/accounts`, JSON.stringify({ owner, currency: "TND" }), JSON_HEADERS).json("id");
  const merchant = create("merchant");
  const payers = [];
  for (let i = 0; i < 20; i++) {
    const id = create(`payer-${i}`);
    http.post(`${BASE}/api/v1/accounts/${id}/deposits`, JSON.stringify({ amount: 100000000 }), JSON_HEADERS);
    payers.push(id);
  }
  return { merchant, payers };
}

export default function (data) {
  const me = data.payers[(__VU - 1) % data.payers.length];

  group("read account", () => {
    const r = http.get(`${BASE}/api/v1/accounts/${me}`, { tags: { endpoint: "get_account" } });
    check(r, { "account 200": (res) => res.status === 200 });
  });

  group("transfer", () => {
    const r = http.post(`${BASE}/api/v1/transfers`,
      JSON.stringify({ source: me, target: data.merchant, amount: 150 }),
      { ...JSON_HEADERS, tags: { endpoint: "transfer" } });
    check(r, { "transfer 201": (res) => res.status === 201 });
  });

  group("card payment", () => {
    const r = http.post(`${BASE}/api/v1/payments/card`,
      JSON.stringify({ account_id: me, card_number: "4111 1111 1111 1111", amount: 990, merchant: "Monoprix" }),
      { ...JSON_HEADERS, tags: { endpoint: "card_payment" } });
    check(r, {
      "payment 201": (res) => res.status === 201,
      "card masked": (res) => res.body.includes("**** **** **** 1111"),
    });
  });
}
