// A provider-neutral, signed webhook receiver for normalized LIVE comments.
// This does not connect to TikTok itself. Do not deploy until the chosen provider is
// reviewed for authorization/terms and configured to POST the documented payload.
import { createClient } from 'npm:@supabase/supabase-js@2';

const encoder = new TextEncoder();
function hex(bytes: ArrayBuffer): string {
  return [...new Uint8Array(bytes)].map((b) => b.toString(16).padStart(2, '0')).join('');
}
async function hmac(secret: string, body: string): Promise<string> {
  const key = await crypto.subtle.importKey('raw', encoder.encode(secret), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  return hex(await crypto.subtle.sign('HMAC', key, encoder.encode(body)));
}
function equalSafe(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}
function normalizeDigits(value: string): string {
  return value.replace(/[٠-٩]/g, (d) => String('٠١٢٣٤٥٦٧٨٩'.indexOf(d))).replace(/[۰-۹]/g, (d) => String('۰۱۲۳۴۵۶۷۸۹'.indexOf(d)));
}
function extractBid(text: string): number | null {
  const normalized = normalizeDigits(text).replace(/[٬,]/g, '').replace(/٫/g, '.');
  const matches = [...normalized.matchAll(/(?:^|\s)(\d{2,12}(?:\.\d{1,2})?)(?=\s|$|ر|ريال|﷼)/g)];
  if (matches.length !== 1) return null; // ambiguous comment, keep it as a comment only
  const amount = Number(matches[0][1]);
  return Number.isFinite(amount) && amount > 0 ? amount : null;
}
Deno.serve(async (req: Request) => {
  if (req.method !== 'POST') return new Response('Method not allowed', { status: 405 });
  const secret = Deno.env.get('TIKTOK_WEBHOOK_SECRET');
  const url = Deno.env.get('SUPABASE_URL');
  const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  if (!secret || !url || !serviceKey) return new Response('Webhook is not configured', { status: 503 });
  const raw = await req.text();
  const signature = (req.headers.get('x-webhook-signature') || '').replace(/^sha256=/i, '').toLowerCase();
  const expected = await hmac(secret, raw);
  if (!/^[a-f0-9]{64}$/.test(signature) || !equalSafe(signature, expected)) return new Response('Invalid signature', { status: 401 });
  let body: Record<string, unknown>;
  try { body = JSON.parse(raw); } catch { return new Response('Invalid JSON', { status: 400 }); }
  const eventId = String(body.provider_event_id || '').trim();
  const username = String(body.username || '').trim().replace(/^@/, '').slice(0, 100);
  const comment = String(body.comment || '').trim().slice(0, 2000);
  const commenterId = String(body.commenter_id || '').trim().slice(0, 160) || null;
  const avatar = String(body.avatar_url || '').trim();
  const liveId = String(body.live_id || '').trim().slice(0, 160) || null;
  if (!eventId || !username || !comment) return new Response('Required fields: provider_event_id, username, comment', { status: 400 });
  let avatarUrl: string | null = null;
  try { const parsed = new URL(avatar); if (parsed.protocol === 'https:') avatarUrl = parsed.href; } catch { /* optional */ }

  const db = createClient(url, serviceKey, { auth: { persistSession: false, autoRefreshToken: false } });
  const { data: inserted, error } = await db.from('tiktok_live_events').insert({
    provider_event_id: eventId, live_id: liveId, commenter_id: commenterId,
    commenter_username: username, commenter_avatar_url: avatarUrl, comment_text: comment,
  }).select('id').single();
  if (error?.code === '23505') return Response.json({ accepted: true, duplicate: true });
  if (error) return Response.json({ error: 'Could not store event', code: error.code }, { status: 500 });
  const amount = extractBid(comment);
  if (amount !== null) {
    const { error: requestError } = await db.from('tiktok_bid_requests').insert({ event_id: inserted.id, amount });
    if (requestError) return Response.json({ error: 'Comment stored, bid request creation failed', code: requestError.code }, { status: 500 });
  }
  return Response.json({ accepted: true, duplicate: false, bid_request: amount !== null });
});
