-- Store public TikTok LIVE subscription notifications separately from chat comments.
create table if not exists public.tiktok_live_subscriptions (
  id uuid primary key default gen_random_uuid(),
  provider_event_id text not null unique,
  live_id text,
  subscriber_username text not null,
  subscriber_display_name text not null,
  received_at timestamptz not null default now()
);
create index if not exists tiktok_live_subscriptions_received_idx
  on public.tiktok_live_subscriptions(received_at desc);

alter table public.tiktok_live_subscriptions enable row level security;
drop policy if exists "tiktok_live_subscriptions_read" on public.tiktok_live_subscriptions;
create policy "tiktok_live_subscriptions_read"
  on public.tiktok_live_subscriptions for select to anon, authenticated using (true);
revoke all on public.tiktok_live_subscriptions from anon, authenticated;
grant select on public.tiktok_live_subscriptions to anon, authenticated;

do $$ begin
  alter publication supabase_realtime add table public.tiktok_live_subscriptions;
exception when duplicate_object then null; when insufficient_privilege then null;
end $$;
