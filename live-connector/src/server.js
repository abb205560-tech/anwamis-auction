import 'dotenv/config';
import { createServer } from 'node:http';
import { ControlEvent, TikTokLiveConnection, WebcastEvent } from 'tiktok-live-connector';
import { serializeComment, serializeSubscription, signWebhookBody } from './webhook-client.js';

const username = (process.env.TIKTOK_USERNAME || 'al_nawamis').replace(/^@/, '').trim();
const webhookUrl = process.env.SUPABASE_WEBHOOK_URL;
const webhookSecret = process.env.TIKTOK_WEBHOOK_SECRET;
const port = Number(process.env.PORT || 8080);

if (!username) throw new Error('TIKTOK_USERNAME is required');
if (!webhookUrl || !URL.canParse(webhookUrl) || new URL(webhookUrl).protocol !== 'https:') {
  throw new Error('SUPABASE_WEBHOOK_URL must be a valid HTTPS URL');
}
if (!webhookSecret || webhookSecret.length < 32) {
  throw new Error('TIKTOK_WEBHOOK_SECRET is required and must be at least 32 characters');
}
if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error('PORT must be a valid TCP port');

let stopping = false;
let activeConnection = null;
const health = { state: 'starting', username, roomId: null, connectedAt: null, lastCommentAt: null, lastError: null, reconnects: 0 };

const httpServer = createServer((request, response) => {
  if (request.method === 'GET' && request.url === '/health') {
    response.writeHead(200, { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' });
    response.end(JSON.stringify({ service: 'anwamis-tiktok-live-connector', ...health }));
    return;
  }
  response.writeHead(404, { 'content-type': 'application/json; charset=utf-8' });
  response.end(JSON.stringify({ error: 'Not found' }));
});
httpServer.listen(port, '0.0.0.0', () => console.log(`Health endpoint listening on :${port}/health`));

function wait(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function cleanError(error) {
  // Do not dump request headers, cookies, or environment into hosted logs.
  const message = error instanceof Error ? error.message : String(error || 'Unknown connector error');
  return message.replace(/https?:\/\/\S+/g, '[url]').slice(0, 300);
}

async function sendToWebhook(event) {
  const rawBody = JSON.stringify({
    provider_event_id: event.provider_event_id,
    live_id: event.live_id,
    commenter_id: event.commenter_id,
    username: event.username,
    display_name: event.display_name,
    avatar_url: event.avatar_url,
    event_type: event.event_type || 'comment',
    comment: event.comment,
  });
  const signature = signWebhookBody(rawBody, webhookSecret);

  let lastError;
  for (let attempt = 0; attempt < 5 && !stopping; attempt++) {
    try {
      const response = await fetch(webhookUrl, {
        method: 'POST',
        headers: { 'content-type': 'application/json', 'x-webhook-signature': signature },
        body: rawBody,
        signal: AbortSignal.timeout(12000),
      });
      if (response.ok) {
        if (event.event_type !== 'subscription') console.log('Supabase accepted LIVE comment event.');
        return;
      }
      const retryable = response.status === 429 || response.status >= 500;
      if (!retryable) {
        const body = (await response.text()).slice(0, 200);
        throw new Error(`Webhook rejected event (${response.status}): ${body}`);
      }
      lastError = new Error(`Webhook temporary response ${response.status}`);
    } catch (error) {
      lastError = error;
      if (error instanceof Error && /Webhook rejected event \((400|401|403|404|415)/.test(error.message)) break;
    }
    if (attempt < 4) await wait(Math.min(1000 * (2 ** attempt), 12000));
  }
  throw lastError || new Error('Webhook delivery failed');
}

async function runConnector() {
  let backoffMs = 3000;
  while (!stopping) {
    health.state = 'connecting';
    health.lastError = null;
    const connection = new TikTokLiveConnection(username, {
      processInitialData: false,
      enableExtendedGiftInfo: false,
    });
    activeConnection = connection;
    let closeConnection;
    const closed = new Promise((resolve) => { closeConnection = resolve; });
    let connectedAt = 0;

    connection.on(ControlEvent.DECODED_DATA, (type) => {
      console.log(`TikTok decoded event: ${String(type).slice(0, 100)}`);
    });

    connection.on(ControlEvent.CONNECTED, (state) => {
      health.state = 'connected';
      health.roomId = String(state?.roomId || '') || null;
      health.connectedAt = new Date().toISOString();
      connectedAt = Date.now();
      console.log(`Connected to public LIVE for @${username}; room=${health.roomId || 'unknown'}`);
    });
    connection.on(ControlEvent.DISCONNECTED, (details) => {
      health.state = stopping ? 'stopping' : 'disconnected';
      health.lastError = cleanError(details?.reason || `disconnect code ${details?.code ?? 'unknown'}`);
      closeConnection();
    });
    connection.on(ControlEvent.ERROR, (error) => {
      health.lastError = cleanError(error);
      console.error(`TikTok connector error: ${health.lastError}`);
      // Let the loop perform one controlled reconnect rather than piling up sockets.
      closeConnection();
    });
    connection.on(WebcastEvent.SUB_NOTIFY, (data) => {
      const event = serializeSubscription(data);
      if (!event) return;
      console.log(`TikTok LIVE subscription notification from @${event.username}`);
      void sendToWebhook(event).catch((error) => {
        health.lastError = cleanError(error);
        console.error(`Subscription webhook delivery failed: ${health.lastError}`);
      });
    });

    const forwardChatEvent = (data, source) => {
      const event = serializeComment(data);
      if (!event) {
        console.warn(`TikTok ${source} comment payload could not be parsed.`);
        return;
      }
      health.lastCommentAt = new Date().toISOString();
      console.log(`Parsed LIVE comment from @${event.username} via ${source}; forwarding to Supabase.`);
      if (event.bid_amount_candidate !== null) {
        console.log(`Amount-like LIVE comment received from @${event.username}; awaiting DB/admin review.`);
      }
      void sendToWebhook(event).catch((error) => {
        health.lastError = cleanError(error);
        console.error(`Webhook delivery failed: ${health.lastError}`);
      });
    };

    // Standard named event.
    connection.on(WebcastEvent.CHAT, (data) => {
      console.log('TikTok CHAT event received.');
      forwardChatEvent(data, 'CHAT');
    });

    // Fallback: some connector builds expose the decoded protobuf wrapper before
    // dispatching named events. Its actual message is inside decoded.data.
    connection.on(ControlEvent.DECODED_DATA, (method, decoded) => {
      if (method !== 'WebcastChatMessage') return;
      console.log('TikTok decoded WebcastChatMessage received.');
      forwardChatEvent(decoded?.data ?? decoded, 'DECODED_DATA');
    });

    try {
      const state = await connection.connect();
      if (health.state !== 'connected') {
        health.state = 'connected';
        health.roomId = String(state?.roomId || '') || null;
        health.connectedAt = new Date().toISOString();
        connectedAt = Date.now();
      }
      backoffMs = 3000;
      await closed;
    } catch (error) {
      health.state = 'disconnected';
      health.lastError = cleanError(error);
      console.error(`Unable to connect to @${username}: ${health.lastError}`);
    } finally {
      if (activeConnection === connection) activeConnection = null;
      try { await connection.disconnect(); } catch { /* Already closed. */ }
    }

    if (stopping) break;
    health.reconnects += 1;
    if (connectedAt && Date.now() - connectedAt > 60000) backoffMs = 3000;
    const jittered = Math.round(backoffMs * (0.8 + Math.random() * 0.4));
    console.log(`Reconnecting to @${username} in ${jittered}ms (attempt ${health.reconnects})`);
    await wait(jittered);
    backoffMs = Math.min(backoffMs * 2, 60000);
  }
}

async function shutdown(signal) {
  if (stopping) return;
  stopping = true;
  health.state = 'stopping';
  console.log(`Received ${signal}; shutting down.`);
  try { await activeConnection?.disconnect(); } catch { /* Best effort. */ }
  httpServer.close(() => process.exit(0));
  setTimeout(() => process.exit(0), 8000).unref();
}

process.on('SIGINT', () => void shutdown('SIGINT'));
process.on('SIGTERM', () => void shutdown('SIGTERM'));
runConnector().catch((error) => {
  health.state = 'error';
  health.lastError = cleanError(error);
  console.error(`Connector stopped unexpectedly: ${health.lastError}`);
  process.exitCode = 1;
});
