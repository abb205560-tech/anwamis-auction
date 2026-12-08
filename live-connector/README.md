# TikTok LIVE connector (unofficial)

This directory contains a standalone Node.js worker that attempts to receive public LIVE chat events for `@al_nawamis` using the community package `tiktok-live-connector`, then forwards normalized comments to the existing Supabase Edge Function with a shared HMAC signature. The package is unofficial, unaffiliated with TikTok/ByteDance, and reverse-engineered; TikTok can change or block the protocol. Review the package license and TikTok terms before use. No TikTok login or password is requested or stored.

## Files

- `src/server.js` — connection lifecycle, reconnect loop, minimal `/health`, and signed delivery with retries.
- `src/webhook-client.js` — event shaping, Arabic/English amount parsing, provider event IDs, and HMAC.
- `src/webhook-client.test.js` — local unit tests; they do not contact TikTok or Supabase.
- `Dockerfile` — persistent Node container. It uses `npm install --omit=dev` because this repository does not include a package lockfile; Docker starts the worker using `CMD ["npm", "start"]`.

## Data flow and auction safety

The worker forwards actual received chat comments to `tiktok-live-webhook`. Migration `202612080001_public_tiktok_live_comments.sql` creates a read-only public projection for the auction page at `/live-comments.html` and enables Realtime on that projection. The projection deliberately omits TikTok commenter IDs and provider event IDs. Duplicate provider events are protected by the unique event ID and atomic ingestion RPC.

Amounts such as `5000`, `٥٠٠٠`, and `5000 ريال` are parsed from the canonical stored comment by migration 005 and shown as pending bid requests. A LIVE comment is not an approved auction bid: an administrator must verify the TikTok identity and review the request. The approval RPC locks the auction and rejects any amount that is not greater than the current bid. This preserves the existing anti-fraud flow rather than automatically treating an unverified comment as a bid.

## Configuration

Set these only in the persistent host's secret/environment settings, except the webhook URL and username which are not credentials:

- `TIKTOK_USERNAME=al_nawamis`
- `SUPABASE_WEBHOOK_URL=https://wjpxcttpldxxddaeitqw.supabase.co/functions/v1/tiktok-live-webhook`
- `TIKTOK_WEBHOOK_SECRET` — strong random shared value (at least 32 characters), identical in the Supabase Edge Function secret and worker environment.
- `PORT` — host-provided port, defaults to `8080`.

The Edge Function uses Supabase-provided `SUPABASE_URL` and `SUPABASE_SERVICE_ROLE_KEY` on the server only. Never put those values, or the HMAC secret, in the browser or Git. The Edge Function must be deployed with gateway JWT verification disabled because it verifies the HMAC header itself; `supabase/config.toml` configures this.

## Render settings

- Root Directory: `live-connector`
- Runtime: Docker
- Dockerfile Path: `Dockerfile`
- Start Command: leave empty; Docker `CMD` executes `npm start`.
- Health Check Path (Web Service only): `/health`.

Render's free web services sleep after inactivity and are not suitable for a continuously connected TikTok WebSocket worker. A free tier that sleeps may miss comments; use a host that explicitly supports always-on background processes if uninterrupted operation is required. Check current provider terms before deployment.

## Testing and activation

`npm test` checks amount parsing, event ID stability, and the HMAC format without creating fake comments. A deployed `GET /health` response is not proof of TikTok connectivity; check `state: "connected"` while `@al_nawamis` is actually LIVE. Confirm an actual public comment appears at `/live-comments.html` before claiming the end-to-end integration works. This repository change alone does not deploy Supabase, apply migrations, configure host secrets, or prove a real LIVE connection.
