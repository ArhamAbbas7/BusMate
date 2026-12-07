// WhatsApp Cloud API setup helper. Reads backend/.env.
//
//   npm run whatsapp                      check credentials, phone number and template approval
//   npm run whatsapp -- templates         print every template body to paste into WhatsApp Manager
//   npm run whatsapp -- create            submit the templates that are missing (needs WHATSAPP_BUSINESS_ACCOUNT_ID)
//   npm run whatsapp -- test 03001234567  send Meta's "hello_world" template to a number
//   npm run whatsapp -- test 03001234567 waitlist_joined   send one of our templates with sample values
import { config } from '../config.js';
import { normalizePhone } from '../lib/phone.js';
import { cleanParam, renderTemplate, TEMPLATES, templateCreatePayload } from '../messaging/templates.js';

const { token, phoneNumberId, businessAccountId: wabaId, apiVersion, templateLang } = config.whatsapp;
const [cmd = 'check', ...args] = process.argv.slice(2);

const ok = (s) => console.log(`  ✓ ${s}`);
const bad = (s) => console.log(`  ✗ ${s}`);
const info = (s) => console.log(`    ${s}`);

async function graph(path, { method = 'GET', body } = {}) {
  const res = await fetch(`https://graph.facebook.com/${apiVersion}/${path}`, {
    method,
    headers: { Authorization: `Bearer ${token}`, ...(body ? { 'Content-Type': 'application/json' } : {}) },
    body: body ? JSON.stringify(body) : undefined,
  });
  const json = await res.json().catch(() => ({}));
  if (!res.ok) {
    const e = json.error || {};
    throw new Error(`${e.message || `HTTP ${res.status}`}${e.code ? ` (code ${e.code})` : ''}${e.error_data?.details ? `: ${e.error_data.details}` : ''}`);
  }
  return json;
}

function requireCreds(needWaba = false) {
  const missing = [!token && 'WHATSAPP_TOKEN', !phoneNumberId && 'WHATSAPP_PHONE_NUMBER_ID', needWaba && !wabaId && 'WHATSAPP_BUSINESS_ACCOUNT_ID'].filter(Boolean);
  if (missing.length) {
    console.log(`\nMissing in backend/.env: ${missing.join(', ')}\nSee "Connecting WhatsApp" in README.md for where to find them.\n`);
    process.exit(1);
  }
}

async function listTemplates() {
  const rows = [];
  let next = `${wabaId}/message_templates?fields=name,status,language,category,rejected_reason&limit=100`;
  while (next) {
    const page = await graph(next);
    rows.push(...(page.data || []));
    const after = page.paging?.cursors?.after;
    next = page.paging?.next && after ? `${wabaId}/message_templates?fields=name,status,language,category,rejected_reason&limit=100&after=${after}` : null;
  }
  return rows;
}

async function check() {
  console.log(`\nWhatsApp setup check (Graph API ${apiVersion})\n`);
  const channelOn = config.messagingChannel === 'whatsapp';
  (channelOn ? ok : bad)(`MESSAGING_CHANNEL=${config.messagingChannel}${channelOn ? '' : '  (set it to "whatsapp" to send for real)'}`);
  (config.exposeDevOtp ? bad : ok)(`EXPOSE_DEV_OTP=${config.exposeDevOtp}${config.exposeDevOtp ? '  (set it to false once logins work over WhatsApp)' : ''}`);
  (/^https:\/\//.test(config.publicBaseUrl) ? ok : bad)(`PUBLIC_BASE_URL=${config.publicBaseUrl}${/localhost/.test(config.publicBaseUrl) ? '  (links in messages will not open on phones)' : ''}`);
  requireCreds();

  try {
    const p = await graph(`${phoneNumberId}?fields=display_phone_number,verified_name,quality_rating,code_verification_status,platform_type`);
    ok(`Token works. Sending from ${p.display_phone_number} (${p.verified_name})`);
    info(`quality ${p.quality_rating || '-'} · verification ${p.code_verification_status || '-'} · platform ${p.platform_type || '-'}`);
    if (p.platform_type && p.platform_type !== 'CLOUD_API') bad('This number is not registered on the Cloud API yet: register it in WhatsApp Manager.');
  } catch (e) {
    bad(`Phone number lookup failed: ${e.message}`);
    info('Check WHATSAPP_TOKEN (temporary tokens expire after 24 hours) and WHATSAPP_PHONE_NUMBER_ID.');
    process.exit(1);
  }

  if (!wabaId) {
    info('\nAdd WHATSAPP_BUSINESS_ACCOUNT_ID to also check which templates are approved.\n');
    return;
  }
  let existing;
  try {
    existing = await listTemplates();
  } catch (e) {
    bad(`Could not list templates: ${e.message}`);
    process.exit(1);
  }
  console.log(`\nTemplates (language "${templateLang}")\n`);
  let ready = 0;
  for (const name of Object.keys(TEMPLATES)) {
    const t = existing.find((x) => x.name === name && x.language === templateLang);
    if (!t) bad(`${name}: not created`);
    else if (t.status === 'APPROVED') {
      ok(`${name}: approved${t.category !== TEMPLATES[name].category ? `  (Meta filed it as ${t.category})` : ''}`);
      ready++;
    } else bad(`${name}: ${t.status.toLowerCase()}${t.rejected_reason && t.rejected_reason !== 'NONE' ? ` (${t.rejected_reason})` : ''}`);
  }
  const total = Object.keys(TEMPLATES).length;
  console.log(`\n${ready}/${total} templates ready.${ready < total ? ' Messages using the others fail and show as "failed" in the Outbox.' : ''}\n`);
}

function printTemplates() {
  console.log(`\nCreate these in WhatsApp Manager > Message templates, language "${templateLang}".\n`);
  for (const [name, t] of Object.entries(TEMPLATES)) {
    console.log(`=== ${name}  [${t.category}]`);
    if (t.category === 'AUTHENTICATION') {
      console.log(`Choose "Authentication", tick "Add security recommendation", set code expiry to ${t.expiryMinutes} minutes, button "Copy code".\n`);
      continue;
    }
    console.log(t.body);
    console.log(`\nSample values: ${t.example.map((v, i) => `{{${i + 1}}} ${v}`).join(' | ')}\n`);
  }
}

async function create() {
  requireCreds(true);
  const existing = await listTemplates();
  for (const name of Object.keys(TEMPLATES)) {
    if (existing.some((x) => x.name === name && x.language === templateLang)) {
      info(`${name}: already exists, skipped`);
      continue;
    }
    try {
      const r = await graph(`${wabaId}/message_templates`, { method: 'POST', body: templateCreatePayload(name, templateLang) });
      ok(`${name}: submitted (${String(r.status || 'pending').toLowerCase()})`);
    } catch (e) {
      bad(`${name}: ${e.message}`);
    }
  }
  console.log('\nApproval usually takes minutes, sometimes up to a day. Run "npm run whatsapp" to see the status.\n');
}

async function test() {
  requireCreds();
  const [rawPhone, name] = args;
  const to = rawPhone && normalizePhone(rawPhone);
  if (!to) {
    console.log('\nUsage: npm run whatsapp -- test <phone> [template]\n');
    process.exit(1);
  }
  let template;
  if (!name) {
    // Every new WhatsApp Business Account comes with this approved sample
    template = { name: 'hello_world', language: { code: 'en_US' } };
  } else {
    const t = TEMPLATES[name];
    if (!t) {
      console.log(`\nUnknown template "${name}". Choose one of: ${Object.keys(TEMPLATES).join(', ')}\n`);
      process.exit(1);
    }
    const components = [{ type: 'body', parameters: t.example.map((v) => ({ type: 'text', text: cleanParam(v) })) }];
    if (t.category === 'AUTHENTICATION') components.push({ type: 'button', sub_type: 'url', index: '0', parameters: [{ type: 'text', text: t.example[0] }] });
    template = { name, language: { code: templateLang }, components };
    console.log(`\nSending:\n${renderTemplate(name, t.example)}\n`);
  }
  try {
    const r = await graph(`${phoneNumberId}/messages`, { method: 'POST', body: { messaging_product: 'whatsapp', to: to.replace(/^\+/, ''), type: 'template', template } });
    ok(`Sent ${template.name} to ${to} (id ${r.messages?.[0]?.id})`);
  } catch (e) {
    bad(`Send failed: ${e.message}`);
    if (/131030|recipient/i.test(e.message)) info('With Meta\'s test number you can only message numbers added under "To" in the app\'s API Setup page.');
    process.exit(1);
  }
}

const commands = { check, templates: printTemplates, create, test };
if (!commands[cmd]) {
  console.log(`\nUnknown command "${cmd}". Use: check, templates, create, test\n`);
  process.exit(1);
}
await commands[cmd]();
