import assert from 'node:assert/strict';
import { test } from 'node:test';
import * as m from '../src/messaging/messages.js';
import { cleanParam, TEMPLATES, variableCount } from '../src/messaging/templates.js';

test('every template follows the WhatsApp body rules', () => {
  for (const [name, t] of Object.entries(TEMPLATES)) {
    const n = variableCount(t.body);
    const nums = [...t.body.matchAll(/\{\{(\d+)\}\}/g)].map((x) => Number(x[1]));
    assert.deepEqual([...new Set(nums)].sort((a, b) => a - b), Array.from({ length: n }, (_, i) => i + 1), `${name}: variables numbered 1..n`);
    assert.equal(t.example.length, n, `${name}: one sample value per variable`);
    if (t.category === 'AUTHENTICATION') continue;
    assert.doesNotMatch(t.body, /^\s*\{\{/, `${name}: must not start with a variable`);
    assert.doesNotMatch(t.body, /\{\{\d+\}\}[\s.!?,:;]*$/, `${name}: must not end with a variable`);
    assert.doesNotMatch(t.body, /\}\}\s*\{\{/, `${name}: no two variables side by side`);
    assert.ok(t.body.length <= 1024, `${name}: body at most 1024 characters`);
  }
});

test('each message sends exactly the parameters its template expects', () => {
  const d = new Date('2027-01-15');
  const msgs = [
    m.otpMessage('123456'),
    m.inviteMessage({ name: 'A', operatorName: 'Op', routeCode: 'EV1', routeName: 'R', cohort: 'A', expiry: d, towardsLabel: 'Uni', backwardLabel: 'Town', towardsLink: 'https://chat.whatsapp.com/x', backwardLink: '', liveToken: 't' }),
    m.signupReceivedMessage({ name: 'A', routeCode: 'EV1', operatorName: 'Op' }),
    m.paymentRejectedMessage({ name: 'A', routeCode: 'EV1', reason: 'r', slug: 's' }),
    m.renewalReminderMessage({ name: 'A', routeCode: 'EV1', expiry: d, daysLeft: 3, nextWindowStart: d, nextWindowEnd: d, slug: 's' }),
    m.expiredMessage({ name: 'A', routeCode: 'EV1', slug: 's', nextWindowStart: d, nextWindowEnd: d }),
    m.waitlistJoinedMessage({ name: 'A', routeCode: 'EV1', nextWindowStart: d }),
    m.windowOpenMessage({ name: 'A', routeCode: 'EV1', windowEnd: d, slug: 's' }),
    m.cohortSwitchedMessage({ name: 'A', routeCode: 'EV1', cohort: 'B', expiry: d }),
  ];
  assert.deepEqual(new Set(msgs.map((x) => x.template)), new Set(Object.keys(TEMPLATES)), 'every template is used');
  for (const msg of msgs) {
    assert.equal(msg.params.length, variableCount(TEMPLATES[msg.template].body), msg.template);
    assert.doesNotMatch(msg.text, /\{\{\d+\}\}/, `${msg.template}: fully rendered`);
  }
  assert.match(msgs[1].text, /live\/\?t=t&dir=backward/, 'invite carries both map links');
  assert.match(msgs[3].text, /join\/\?op=s/, 'rejection carries the signup link');
});

test('parameters are cleaned the way WhatsApp requires', () => {
  assert.equal(cleanParam('line one\nline\ttwo'), 'line one line two');
  assert.equal(cleanParam('a      b'), 'a   b');
  assert.equal(cleanParam(''), '-');
});
