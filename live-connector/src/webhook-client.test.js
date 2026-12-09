import test from 'node:test';
import assert from 'node:assert/strict';
import { extractBidAmount, makeProviderEventId, serializeComment, serializeSubscription, signWebhookBody } from './webhook-client.js';

test('parses plain ASCII and English currency comments', () => {
  assert.equal(extractBidAmount('5000'), 5000);
  assert.equal(extractBidAmount('5000 SAR'), 5000);
  assert.equal(extractBidAmount('5000 ريال'), 5000);
});

test('parses Arabic-Indic and Persian numerals', () => {
  assert.equal(extractBidAmount('٥٠٠٠'), 5000);
  assert.equal(extractBidAmount('۵۰۰۰ ريال'), 5000);
});

test('ignores normal or ambiguous comments', () => {
  assert.equal(extractBidAmount('ما شاء الله'), null);
  assert.equal(extractBidAmount('سومتي 5000 أو 6000'), null);
});

test('builds a stable ID for the same message and a different ID for a different message', () => {
  const base = { roomId: 'room-1', msgId: 'message-1', userId: 'user-1', username: 'name', comment: '5000', timestamp: 123 };
  assert.equal(makeProviderEventId(base), makeProviderEventId(base));
  assert.notEqual(makeProviderEventId(base), makeProviderEventId({ ...base, msgId: 'message-2' }));
});

test('serializes a connector chat event without credentials', () => {
  const result = serializeComment({
    roomId: 'room-1', msgId: 'message-1', timestamp: 123,
    user: { uniqueId: 'bidder', userId: 'account-1' }, comment: '٥٠٠٠ ريال',
  });
  assert.equal(result.username, 'bidder');
  assert.equal(result.commenter_id, 'account-1');
  assert.equal(result.bid_amount_candidate, 5000);
  assert.match(result.provider_event_id, /^ttlc:[a-f0-9]{64}$/);
});

test('signs the exact JSON request body with expected HMAC header format', () => {
  const signature = signWebhookBody('{"comment":"5000"}', 'a'.repeat(32));
  assert.match(signature, /^sha256=[a-f0-9]{64}$/);
});


test('serializes only successful TikTok subscription notifications', () => {
  const result = serializeSubscription({
    common: { roomId: 'room-1', msgId: 'sub-1' },
    messageType: 0,
    user: { uniqueId: 'newmember', nickname: 'عضو جديد', userId: 'user-9' },
    subMonth: 1,
  });
  assert.equal(result.event_type, 'subscription');
  assert.equal(result.username, 'newmember');
  assert.equal(result.display_name, 'عضو جديد');
  assert.match(result.provider_event_id, /^ttlc-sub:[a-f0-9]{64}$/);
  assert.equal(serializeSubscription({ messageType: 1, user: { uniqueId: 'anchor' } }), null);
});
