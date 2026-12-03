// Constant load: 50 requests/second for 3 minutes on POST /order.
import http from 'k6/http';
import { check } from 'k6';

const BASE_URL = __ENV.BASE_URL || 'http://order-api.perf-lab:8000';

export const options = {
  scenarios: {
    constant_50rps: {
      executor: 'constant-arrival-rate',
      rate: Number(__ENV.RATE || 50),
      timeUnit: '1s',
      duration: __ENV.DURATION || '3m',
      preAllocatedVUs: 50,
      maxVUs: 500,
    },
  },
  summaryTrendStats: ['avg', 'med', 'p(95)', 'p(99)', 'max'],
};

const body = JSON.stringify({ product_id: 'book', quantity: 2 });
const params = { headers: { 'Content-Type': 'application/json' } };

export default function () {
  const res = http.post(`${BASE_URL}/order`, body, params);
  check(res, { 'status 200': (r) => r.status === 200 });
}
