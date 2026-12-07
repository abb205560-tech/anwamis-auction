# TikTok LIVE connector (unofficial)

This directory contains a standalone Node.js worker that attempts to receive public LIVE chat events for `@al_nawamis` using the community package `tiktok-live-connector`, then forwards normalized comments to the existing Supabase Edge Function with the shared HMAC signature. The package is **unofficial, unaffiliated with TikTok/ByteDance, and reverse-engineered**; it is not a TikTok-approved API. TikTok can change or block the protocol, connections can fail, and use may have platform-terms/compliance risks. Review the package license and TikTok terms for your use before deployment. No TikTok login or password is requested or stored.

## Files

- `src/server.js` — connection lifecycle, reconnect loop, minimal `/health`, and signed delivery with retries.
- `src/webhook-client.js` — safe normalized event IDs, amount parser for common Arabic/English formats, payload shaping and HMAC.
- `src/webhook-client.test.js` — local tests (no TikTok or Supabase requests).
- `Dockerfile` — container deployment for a persistent worker host.

The worker forwards all actual comments so the existing admin inbox can display regular chat. Only clear single-amount comments are marked as amount candidates; the existing database RPC re-parses the canonical comment and creates a pending review request atomically. DB uniqueness on provider event ID prevents duplicate events/requests. Bid approval remains manual, and the DB rechecks that a verified account is not suspended and the amount exceeds the current auction bid.

## Local run

Requirements: Node.js 20+ and a public LIVE that is currently active for `@al_nawamis`. A username by itself cannot validate the connector while that account is offline.

```sh
cd live-connector
cp .env.example .env
# Fill TIKTOK_WEBHOOK_SECRET with the same secret configured on the Supabase Edge Function.
npm install
npm test
npm start
```

Health endpoint: `http://localhost:8080/health`. It reports connector state/room and last event timestamp, but not secret values. Stop with Ctrl+C. To test actual connection, start a public LIVE from `@al_nawamis` and inspect process logs plus `/health`; no test stream or fake event is generated.

## Secrets and Supabase

Required runtime variables:

- `TIKTOK_USERNAME=al_nawamis` (defaults to this username)
- `SUPABASE_WEBHOOK_URL=https://wjpxcttpldxxddaeitqw.supabase.co/functions/v1/tiktok-live-webhook`
- `TIKTOK_WEBHOOK_SECRET` — strong random shared secret; put the exact same value in Supabase **Edge Functions → Secrets** and in the host's secret manager. Never commit `.env`.
- `PORT` — supplied by many hosts; defaults to `8080`.

The connector needs no Supabase service-role key, no Supabase database password, no TikTok password and no API key. Keep `TIKTOK_WEBHOOK_SECRET` only in server/Edge Function secret stores. The Edge Function must already be deployed, configured with this secret and set to accept requests without Supabase JWT verification because it validates the HMAC itself. The five existing migrations include the inbox and parser; do not recreate tables. If migrations 001–005 are not applied, apply them in order using the existing project setup instructions.

## Persistent hosting

Use a persistent Node/Docker worker host such as Render Background Worker, Railway service, or Fly.io machine. GitHub Pages cannot run a Node process or maintain the WebSocket. Configure the repository root as `live-connector` (or build from repo root with `live-connector/Dockerfile`), command `npm start`, health path `/health`, and the four environment variables in the host's secrets/environment configuration. Keep at least one instance running and enable automatic restarts. Pricing depends on provider/region/current plan; check the host's current pricing.

## Actual activation checklist

1. Apply migration 005 if it is not yet applied, and ensure the Edge Function version matches `supabase/functions/tiktok-live-webhook/index.ts` from the repository.
2. Deploy the Edge Function and set `TIKTOK_WEBHOOK_SECRET` in Supabase secrets. Set the same secret in the persistent host.
3. Start the worker on the chosen host. Check `/health` says `connected` and reports a room ID while `@al_nawamis` is actually LIVE.
4. From the actual public LIVE, send one single amount comment (for example `5000`), confirm it appears in the admin inbox and as one pending bid request, then replay/observe duplicate behavior. Approve only after linking and verifying the commenter identity; check the auction updates via Realtime.

This repository change does not deploy the worker, deploy Supabase functions, configure host secrets, or prove a real LIVE connection. Do not claim real-time operation until the live-session checklist succeeds.
