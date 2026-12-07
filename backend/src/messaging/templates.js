// WhatsApp message templates: the single source of truth for what each message says.
//
// The body here is exactly what you register in Meta (WhatsApp Manager > Message templates),
// and the Outbox / plain-text mode render the same body, so what you test is what gets sent.
// `npm run whatsapp -- templates` prints these; `npm run whatsapp -- create` submits them.
//
// Meta's rules for a body (a template that breaks them is rejected at creation):
//  - {{1}}, {{2}}, ... numbered in order, none skipped, no two directly next to each other
//  - it must not start or end with a variable ("{{3}}." at the very end counts as ending on one)
//  - not too many variables for its length
// Parameter values must not contain new lines, tabs or more than 4 spaces in a row: the
// WhatsApp channel cleans them before sending.

export const TEMPLATES = {
  // AUTHENTICATION templates have fixed wording chosen by Meta; we only supply the code.
  conductor_login_code: {
    category: 'AUTHENTICATION',
    body: '{{1}} is your verification code. For your security, do not share this code.',
    footer: 'This code expires in 5 minutes.',
    expiryMinutes: 5,
    example: ['482913'],
  },
  subscription_invite: {
    category: 'UTILITY',
    body:
      'Welcome {{1}}! Your live tracking for {{2}} with {{3}} is active until {{4}}.\n\n' +
      'Join your WhatsApp groups:\n• {{5}}\n• {{6}}\n\n' +
      'Track the bus live:\n• {{7}}\n• {{8}}\n\n' +
      'Keep this message so you can find your links later.',
    example: [
      'Ayesha',
      'EV1 Thokar - University',
      'EV Services',
      '15 Jan 2027',
      'University: https://chat.whatsapp.com/AbCdEf123',
      'Thokar: https://chat.whatsapp.com/GhIjKl456',
      'University: https://evbus.example.com/live/?t=abc&dir=towards',
      'Thokar: https://evbus.example.com/live/?t=abc&dir=backward',
    ],
  },
  signup_received: {
    category: 'UTILITY',
    body: "Hi {{1}}, we received your {{2}} signup for {{3}}. We'll send your group links as soon as your payment is verified.",
    example: ['Ayesha', 'EV Services', 'EV1'],
  },
  payment_rejected: {
    category: 'UTILITY',
    body: 'Hi {{1}}, we could not verify your payment for {{2}}. Reason: {{3}}. Please submit again at {{4}} with a clear payment screenshot.',
    example: ['Ayesha', 'EV1', 'Amount does not match', 'https://evbus.example.com/join/?op=ev-services'],
  },
  // Monthly membership: renews on the same date each month (replaces the cohort-window wording)
  membership_renewal: {
    category: 'UTILITY',
    body: 'Hi {{1}}, your {{2}} monthly membership renews on {{3}}, in {{4}}. Pay the monthly fee and submit it at {{5}} to keep your live tracking.',
    example: ['Ayesha', 'EV1', '7 Jan 2027', '3 days', 'https://evbus.example.com/join/?op=ev-services'],
  },
  membership_ended: {
    category: 'UTILITY',
    body: 'Hi {{1}}, your {{2}} monthly membership ended on {{3}}. Pay the monthly fee and sign up again at {{4}} to get your links back.',
    example: ['Ayesha', 'EV1', '7 Jan 2027', 'https://evbus.example.com/join/?op=ev-services'],
  },
  waitlist_joined: {
    category: 'UTILITY',
    body: "Hi {{1}}, you're on the waitlist for {{2}}. We'll message you on {{3}} when signups open.",
    example: ['Ayesha', 'EV1', '1 Feb 2027'],
  },
  signup_window_open: {
    category: 'UTILITY',
    body: 'Hi {{1}}, signups for {{2}} live tracking are open until {{3}}. Sign up at {{4}} before the window closes.',
    example: ['Ayesha', 'EV1', '5 Feb 2027', 'https://evbus.example.com/join/?op=ev-services'],
  },
  cohort_switched: {
    category: 'UTILITY',
    body: 'Hi {{1}}, your {{2}} subscription moved to cohort {{3}}, valid until {{4}}. Your new group links follow in the next message.',
    example: ['Ayesha', 'EV1', 'B', '15 Jan 2027'],
  },
};

/** Number of {{n}} variables in a body. */
export const variableCount = (body) => new Set(body.match(/\{\{\d+\}\}/g) || []).size;

/** Fill {{n}} with params (1-based), as WhatsApp will. */
export function renderTemplate(name, params) {
  const t = TEMPLATES[name];
  if (!t) throw new Error(`Unknown WhatsApp template: ${name}`);
  const text = t.body.replace(/\{\{(\d+)\}\}/g, (_, n) => String(params[n - 1] ?? ''));
  return t.footer ? `${text}\n${t.footer}` : text;
}

/** WhatsApp rejects parameters with new lines, tabs or more than 4 consecutive spaces. */
export const cleanParam = (v) =>
  String(v ?? '')
    .replace(/[\r\n\t]+/g, ' ')
    .replace(/ {4,}/g, '   ')
    .trim() || '-';

/** Payload for POST /{waba-id}/message_templates. */
export function templateCreatePayload(name, language) {
  const t = TEMPLATES[name];
  if (t.category === 'AUTHENTICATION') {
    return {
      name,
      language,
      category: 'AUTHENTICATION',
      components: [
        { type: 'BODY', add_security_recommendation: true },
        { type: 'FOOTER', code_expiration_minutes: t.expiryMinutes },
        { type: 'BUTTONS', buttons: [{ type: 'OTP', otp_type: 'COPY_CODE', text: 'Copy code' }] },
      ],
    };
  }
  return {
    name,
    language,
    category: t.category,
    components: [{ type: 'BODY', text: t.body, example: { body_text: [t.example] } }],
  };
}
