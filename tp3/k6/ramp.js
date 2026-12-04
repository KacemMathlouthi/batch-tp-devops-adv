// Increasing load for the CPU saturation scenario: +25 RPS every minute, from 25 to 150 RPS.
import http from 'k6/http';
import { check } from 'k6';

const BASE_URL = __ENV.BASE_URL || 'http://order-api.perf-lab:8000';

const steps = [25, 50, 75, 100, 125, 150];

export const options = {
  scenarios: {
    ramp_to_150rps: {
      executor: 'ramping-arrival-rate',
      startRate: steps[0],
      timeUnit: '1s',
      preAllocatedVUs: 100,
      maxVUs: 300,          // at most 300 requests in flight: beyond, k6 drops iterations
      // each level: 5 s to reach it, then hold it for 55 s
      stages: steps.flatMap((rate) => [
        { target: rate, duration: '5s' },
        { target: rate, duration: '55s' },
      ]),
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
