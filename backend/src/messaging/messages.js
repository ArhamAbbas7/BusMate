// Message catalogue. Each message has:
//  - template: the WhatsApp template name registered in Meta (wording lives in ./templates.js)
//  - params:   ordered body variables {{1}}, {{2}}, ... for that template
//  - text:     the template rendered with params (shown in the console Outbox, used in plain-text mode)
import { config } from '../config.js';
import { formatDate } from '../lib/time.js';
import { renderTemplate } from './templates.js';

const base = () => config.publicBaseUrl;
export const liveMapUrl = (token, direction) => `${base()}/live/?t=${encodeURIComponent(token)}&dir=${direction}`;
export const signupUrl = (slug) => `${base()}/join/?op=${encodeURIComponent(slug)}`;

const message = (template, params, extra = {}) => ({ template, params, text: renderTemplate(template, params), ...extra });
const windowText = (start, end) => `${formatDate(start)} - ${formatDate(end)}`;

export function otpMessage(code) {
  return message('conductor_login_code', [code], { otpCode: code });
}

/** FR-A-14 / FR-P-08: invite links for both directions of the subscriber's cohort. */
export function inviteMessage({ name, operatorName, routeCode, routeName, expiry, towardsLabel, backwardLabel, towardsLink, backwardLink, liveToken }) {
  return message('subscription_invite', [
    name,
    `${routeCode} ${routeName}`,
    operatorName,
    formatDate(expiry),
    `${towardsLabel}: ${towardsLink || 'link coming soon'}`,
    `${backwardLabel}: ${backwardLink || 'link coming soon'}`,
    `${towardsLabel}: ${liveMapUrl(liveToken, 'towards')}`,
    `${backwardLabel}: ${liveMapUrl(liveToken, 'backward')}`,
  ]);
}

export function signupReceivedMessage({ name, routeCode, operatorName }) {
  return message('signup_received', [name, operatorName, routeCode]);
}

export function paymentRejectedMessage({ name, routeCode, reason, slug }) {
  return message('payment_rejected', [name, routeCode, reason, signupUrl(slug)]);
}

/** FR-P-12: renewal reminders at T-7 and T-3 */
export function renewalReminderMessage({ name, routeCode, expiry, daysLeft, nextWindowStart, nextWindowEnd, slug }) {
  return message(
    'renewal_reminder',
    [name, routeCode, `${daysLeft} day${daysLeft === 1 ? '' : 's'}`, formatDate(expiry), windowText(nextWindowStart, nextWindowEnd), signupUrl(slug)],
    { switchKey: daysLeft > 3 ? 'renewal_reminder_7' : 'renewal_reminder_3' },
  );
}

export function expiredMessage({ name, routeCode, slug, nextWindowStart, nextWindowEnd }) {
  return message('subscription_expired', [name, routeCode, windowText(nextWindowStart, nextWindowEnd), signupUrl(slug)]);
}

export function waitlistJoinedMessage({ name, routeCode, nextWindowStart }) {
  return message('waitlist_joined', [name, routeCode, formatDate(nextWindowStart)]);
}

export function windowOpenMessage({ name, routeCode, windowEnd, slug }) {
  return message('signup_window_open', [name, routeCode, formatDate(windowEnd), signupUrl(slug)]);
}

export function cohortSwitchedMessage({ name, routeCode, cohort, expiry }) {
  return message('cohort_switched', [name, routeCode, cohort, formatDate(expiry)]);
}

/** Text the conductor / admin copies into the WhatsApp group (FR-C-08, FR-A-19). Not sent automatically. */
export function tripGroupMessage({ routeCode, routeName, directionLabel, conductorName, startedAt, liveToken, direction, status }) {
  const time = new Date(startedAt).toLocaleTimeString('en-GB', { hour: '2-digit', minute: '2-digit', timeZone: config.timezone });
  if (status && status !== 'active') {
    return `🚏 ${routeCode} ${directionLabel} trip has ended. Thank you for riding!`;
  }
  return (
    `🚌 ${routeCode} (${routeName}) is now LIVE - ${directionLabel}\n` +
    `Started ${time} by ${conductorName}\n\n` +
    `📍 Track the bus live: ${liveMapUrl(liveToken, direction)}`
  );
}
