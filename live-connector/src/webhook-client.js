import { createHash, createHmac } from 'node:crypto';

const arabicIndic = '٠١٢٣٤٥٦٧٨٩';
const persian = '۰۱۲۳۴۵۶۷۸۹';

export function normalizeDigits(value) {
  return value
    .replace(/[٠-٩]/g, (digit) => String(arabicIndic.indexOf(digit)))
    .replace(/[۰-۹]/g, (digit) => String(persian.indexOf(digit)))
    .replace(/[٬,]/g, '')
    .replace(/٫/g, '.');
}

// A clear, single amount only. Comments with no amount or multiple possible amounts
// return null; the original comment is still forwarded so admins can see all chat.
export function extractBidAmount(comment) {
  if (typeof comment !== 'string') return null;
  const normalized = normalizeDigits(comment);
  const matches = [...normalized.matchAll(/(?:^|[^\p{L}\p{N}])(\d{2,12}(?:\.\d{1,2})?)(?=$|[^\p{L}\p{N}])/gu)];
  if (matches.length !== 1) return null;
  const amount = Number(matches[0][1]);
  return Number.isFinite(amount) && amount > 0 && amount <= 999999999999.99 ? amount : null;
}

export function makeProviderEventId({ roomId, msgId, userId, username, comment, timestamp }) {
  // Prefer TikTok's event/message identifier. Hashing keeps the DB id short and
  // avoids leaking untrusted strings into logs or provider_event_id.
  const stablePart = msgId ? `message:${msgId}` : `fallback:${userId || username || ''}:${timestamp || ''}:${comment || ''}`;
  const digest = createHash('sha256').update(`${roomId || 'unknown-room'}:${stablePart}`).digest('hex');
  return `ttlc:${digest}`;
}

export function serializeComment(data) {
  // v2.5.0 emits modern protobuf fields: content + user.displayId.
  // Keep legacy aliases too, so older payloads remain supported.
  const rawComment = data?.content ?? data?.comment;
  const comment = typeof rawComment === 'string' ? rawComment.trim() : '';
  const rawUsername = data?.user?.displayId ?? data?.user?.uniqueId;
  const username = typeof rawUsername === 'string' ? rawUsername.trim().replace(/^@/, '') : '';
  const rawDisplayName = data?.user?.nickname ?? data?.user?.nickName ?? data?.user?.displayName ?? data?.user?.profile?.nickname ?? data?.user?.profile?.displayName ?? data?.user?.profile?.name ?? data?.userInfo?.nickname ?? data?.userInfo?.nickName ?? data?.userInfo?.displayName ?? data?.nickname ?? data?.displayName;
  const display_name = typeof rawDisplayName === 'string' ? rawDisplayName.trim().slice(0, 80) : '';
  if (!comment || !username) return null;

  const roomId = String(data.roomId || data.room_id || data.common?.roomId || '');
  const messageId = data.msgId ?? data.messageId ?? data.common?.msgId ?? data.common?.msg_id ?? null;
  const userId = data.user?.userId ?? data.user?.id ?? null;
  const timestamp = data.timestamp ?? data.createTime ?? data.common?.createTime ?? null;
  const avatarCandidate = data.user?.avatarThumb?.urlList?.[0]
    ?? data.user?.profilePicture?.url
    ?? data.user?.avatarUrl
    ?? null;
  let avatarUrl = null;
  if (typeof avatarCandidate === 'string') {
    try {
      const parsed = new URL(avatarCandidate);
      if (parsed.protocol === 'https:') avatarUrl = parsed.href;
    } catch { /* Optional, provider may omit or return a non-URL image object. */ }
  }

  return {
    provider_event_id: makeProviderEventId({ roomId, msgId: messageId, userId, username, comment, timestamp }),
    live_id: roomId || null,
    commenter_id: userId === null ? null : String(userId),
    username,
    display_name,
    avatar_url: avatarUrl,
    comment,
    bid_amount_candidate: extractBidAmount(comment),
  };
}

export function signWebhookBody(rawBody, secret) {
  return `sha256=${createHmac('sha256', secret).update(rawBody, 'utf8').digest('hex')}`;
}

// Only SUB_NOTIFY messages with TikTok's SUB_SUCCESS message type are treated as new subscriptions.
export function serializeSubscription(data) {
  // TikTok SUB_NOTIFY uses messageType 0 for a successful subscription;
  // ignore other notification types (for example, renewals/other notices).
  if (data?.messageType !== 0) return null;
  const user = data?.user ?? data?.subscriber ?? {};
  const rawUsername = user?.displayId ?? user?.uniqueId ?? user?.unique_id;
  const username = typeof rawUsername === 'string' ? rawUsername.trim().replace(/^@/, '') : '';
  const rawDisplayName = user?.nickname ?? user?.nickName ?? user?.displayName ?? user?.profile?.nickname ?? rawUsername;
  const display_name = typeof rawDisplayName === 'string' ? rawDisplayName.trim().slice(0, 80) : '';
  if (!username) return null;
  const roomId = String(data?.common?.roomId ?? data?.roomId ?? data?.room_id ?? '');
  const messageId = data?.common?.msgId ?? data?.common?.msg_id ?? data?.msgId ?? data?.messageId ?? null;
  const userId = user?.userId ?? user?.id ?? null;
  const timestamp = data?.common?.createTime ?? data?.timestamp ?? data?.createTime ?? '';
  const stablePart = messageId ? `message:${messageId}` : `subscription:${userId || username}:${timestamp}:${data?.subMonth ?? ''}`;
  const digest = createHash('sha256').update(`${roomId || 'unknown-room'}:${stablePart}`).digest('hex');
  return {
    event_type: 'subscription',
    comment: '',
    provider_event_id: `ttlc-sub:${digest}`,
    live_id: roomId || null,
    username,
    display_name: display_name || username,
  };
}
