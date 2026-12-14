// Open model: base rate, a step to the spike rate, then back to base.
import http from 'k6/http';

const base = Number(__ENV.BASE_RATE || 200);
const spike = Number(__ENV.SPIKE_RATE || 600);

export const options = {
  scenarios: {
    spike: {
      executor: 'ramping-arrival-rate',
      startRate: base,
      timeUnit: '1s',
      preAllocatedVUs: 100,
      maxVUs: 1000,
      stages: [
        { target: base, duration: `${__ENV.BASE_SECONDS || 60}s` },
        { target: spike, duration: '1s' },
        { target: spike, duration: `${__ENV.SPIKE_SECONDS || 180}s` },
        { target: base, duration: '1s' },
        { target: base, duration: `${__ENV.TAIL_SECONDS || 30}s` },
      ],
    },
  },
  summaryTrendStats: ['p(50)', 'p(99)', 'max'],
};

export default function () {
  http.get(__ENV.TARGET || 'http://caller:8080/work');
}
