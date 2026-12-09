// Signed, provider-neutral TikTok LIVE event receiver.
// This does not connect to TikTok. Use only a provider whose access/terms you have reviewed.
import { createClient } from 'npm:@supabase/supabase-js@2';

const MAX_BODY_BYTES = 64 * 1024;
const encoder = new TextEncoder();

type JsonObject = Record<string, unknown>;

function respond(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' },
  });
}

class PayloadTooLargeError extends Error {}

async function readBodyBounded(request: Request): Promise<Uint8Array> {
  const contentLength = request.headers.get('content-length');
  if (contentLength !== null) {
    const declared = Number(contentLength);
    if (!Number.isFinite(declared) || declared < 0) throw new Error('Invalid Content-Length');
    if (declared > MAX_BODY_BYTES) throw new PayloadTooLargeError();
  }
  if (!request.body) return new Uint8Array();

  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!value) continue;
      total += value.byteLength;
      if (total > MAX_BODY_BYTES) {
        await reader.cancel();
        throw new PayloadTooLargeError();
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }

  const result = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    result.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return result;
}

function toHex(buffer: ArrayBuffer): string {
  return [...new Uint8Array(buffer)].map((byte) => byte.toString(16).padStart(2, '0')).join('');
}

async function signRawBody(secret: string, rawBody: Uint8Array): Promise<string> {
  const key = await crypto.subtle.importKey(
    'raw', encoder.encode(secret), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign'],
  );
  return toHex(await crypto.subtle.sign('HMAC', key, rawBody));
}

function constantTimeHexEqual(actual: string, expected: string): boolean {
  if (actual.length !== expected.length) return false;
  let difference = 0;
  for (let i = 0; i < actual.length; i++) difference |= actual.charCodeAt(i) ^ expected.charCodeAt(i);
  return difference === 0;
}

function isObject(value: unknown): value is JsonObject {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function optionalString(value: unknown, field: string, maxLength: number): string | null {
  if (value === undefined || value === null || value === '') return null;
  if (typeof value !== 'string') throw new Error(`Invalid ${field}`);
  const result = value.trim();
  if (result.length > maxLength) throw new Error(`Invalid ${field}`);
  return result || null;
}

Deno.serve(async (request: Request) => {
  if (request.method !== 'POST') return respond({ error: 'Method not allowed' }, 405);
  if (!(request.headers.get('content-type') || '').toLowerCase().includes('application/json')) {
    return respond({ error: 'Content-Type must be application/json' }, 415);
  }

  const secret = Deno.env.get('TIKTOK_WEBHOOK_SECRET');
  const supabaseUrl = Deno.env.get('SUPABASE_URL');
  const serviceRoleKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  if (!secret || !supabaseUrl || !serviceRoleKey) {
    console.error('Webhook server configuration is incomplete');
    return respond({ error: 'Webhook is not configured' }, 503);
  }

  let rawBody: Uint8Array;
  try {
    rawBody = await readBodyBounded(request);
  } catch (error) {
    if (error instanceof PayloadTooLargeError) return respond({ error: 'Request body exceeds 64 KiB limit' }, 413);
    return respond({ error: 'Could not read request body' }, 400);
  }

  // Validate signature on exact raw bytes before decoding or parsing JSON.
  const signature = (request.headers.get('x-webhook-signature') || '').replace(/^sha256=/i, '').toLowerCase();
  if (!/^[a-f0-9]{64}$/.test(signature)) return respond({ error: 'Invalid signature' }, 401);
  let expected: string;
  try {
    expected = await signRawBody(secret, rawBody);
  } catch {
    console.error('Webhook HMAC calculation failed');
    return respond({ error: 'Signature verification failed' }, 500);
  }
  if (!constantTimeHexEqual(signature, expected)) return respond({ error: 'Invalid signature' }, 401);

  let payload: unknown;
  try {
    payload = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(rawBody));
  } catch {
    return respond({ error: 'Request body must be valid UTF-8 JSON' }, 400);
  }
  if (!isObject(payload)) return respond({ error: 'JSON body must be an object' }, 400);

  const eventIdValue = payload.provider_event_id;
  const usernameValue = payload.username;
  const commentValue = payload.comment;
  const eventType = payload.event_type === 'subscription' ? 'subscription' : 'comment';
  if (typeof eventIdValue !== 'string' || typeof usernameValue !== 'string' || (eventType === 'comment' && typeof commentValue !== 'string')) {
    return respond({ error: 'provider_event_id, username, and comment must be strings for chat events' }, 400);
  }

  const providerEventId = eventIdValue.trim();
  const username = usernameValue.trim().replace(/^@/, '');
  const comment = typeof commentValue === 'string' ? commentValue.trim() : '';
  const displayName = typeof payload.display_name === 'string' ? payload.display_name.trim().slice(0, 80) : '';
  if (!providerEventId || providerEventId.length > 256 || !username || username.length > 100 || (eventType === 'comment' && (!comment || comment.length > 2000))) {
    return respond({ error: 'Required fields are empty or exceed their allowed lengths' }, 400);
  }

  let commenterId: string | null;
  let liveId: string | null;
  let avatarUrl: string | null;
  try {
    commenterId = optionalString(payload.commenter_id, 'commenter_id', 160);
    liveId = optionalString(payload.live_id, 'live_id', 160);
    const rawAvatarUrl = optionalString(payload.avatar_url, 'avatar_url', 2048);
    avatarUrl = null;
    if (rawAvatarUrl) {
      try {
        const parsed = new URL(rawAvatarUrl);
        if (parsed.protocol === 'https:') avatarUrl = parsed.href;
      } catch { /* Optional avatar URL is ignored if invalid. */ }
    }
  } catch (error) {
    return respond({ error: error instanceof Error ? error.message : 'Invalid optional field' }, 400);
  }

  const db = createClient(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  if (eventType === 'subscription') {
    try {
      const { error } = await db.from('tiktok_live_subscriptions').upsert({
        provider_event_id: providerEventId,
        live_id: liveId,
        subscriber_username: username,
        subscriber_display_name: displayName || username,
      }, { onConflict: 'provider_event_id', ignoreDuplicates: true });
      if (error) {
        console.error('Subscription event persistence failed', error.code);
        return respond({ error: 'Could not persist subscription event; retry is safe' }, 503);
      }
      return respond({ accepted: true, event_type: 'subscription' });
    } catch {
      console.error('Subscription event transport failure');
      return respond({ error: 'Temporary subscription ingestion failure; retry is safe' }, 503);
    }
  }

  try {
    const { data, error } = await db.rpc('ingest_tiktok_live_event', {
      p_provider_event_id: providerEventId,
      p_live_id: liveId,
      p_commenter_id: commenterId,
      p_username: username,
      p_avatar_url: avatarUrl,
      p_comment_text: comment,
      // Retained for backward-compatible RPC signature. The DB reparses its canonical event.
      p_bid_amount: null,
    });

    if (error) {
      console.error('Atomic event ingestion failed', error.code);
      return respond({ error: 'Could not persist event; retry is safe', code: error.code }, 503);
    }
    if (!isObject(data) || typeof data.event_id !== 'string' || typeof data.duplicate !== 'boolean') {
      console.error('Atomic event ingestion returned an unexpected result');
      return respond({ error: 'Unexpected ingestion response' }, 500);
    }

    if (displayName) {
      const { error: nameError } = await db.from('tiktok_live_events')
        .update({ commenter_display_name: displayName }).eq('id', data.event_id);
      if (nameError) {
        console.error('Could not save TikTok display name', nameError.code);
        return respond({ error: 'Comment saved but display name update failed; retry is safe' }, 503);
      }
    }

    return respond({
      accepted: true,
      duplicate: data.duplicate,
      bid_request: data.bid_request === true,
    });
  } catch {
    // Network/transport failures are retryable. The RPC transaction is atomic.
    console.error('Atomic event ingestion transport failure');
    return respond({ error: 'Temporary ingestion failure; retry is safe' }, 503);
  }
});
