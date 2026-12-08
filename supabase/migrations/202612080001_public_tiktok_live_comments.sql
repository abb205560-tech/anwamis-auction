-- Public, read-only projection of public LIVE comments for the auction page.
-- Keep commenter IDs and provider event IDs private in tiktok_live_events.
-- Apply after migrations 001 through 005; this migration is additive and preserves existing rows.

create table if not exists public.tiktok_live_public_comments (
  event_id uuid primary key references public.tiktok_live_events(id) on delete cascade,
  commenter_username text not null,
  commenter_avatar_url text,
  comment_text text not null,
  received_at timestamptz not null
);

alter table public.tiktok_live_public_comments enable row level security;

drop policy if exists "tiktok_live_public_comments_read" on public.tiktok_live_public_comments;
create policy "tiktok_live_public_comments_read"
  on public.tiktok_live_public_comments
  for select to anon, authenticated
  using (true);

revoke all on public.tiktok_live_public_comments from anon, authenticated;
grant select on public.tiktok_live_public_comments to anon, authenticated;

create or replace function public.publish_tiktok_live_comment()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.tiktok_live_public_comments (
    event_id, commenter_username, commenter_avatar_url, comment_text, received_at
  ) values (
    new.id, new.commenter_username, new.commenter_avatar_url, new.comment_text, new.received_at
  )
  on conflict (event_id) do nothing;
  return new;
end;
$$;

revoke all on function public.publish_tiktok_live_comment() from public, anon, authenticated;

drop trigger if exists tiktok_live_event_public_projection on public.tiktok_live_events;
create trigger tiktok_live_event_public_projection
  after insert on public.tiktok_live_events
  for each row execute function public.publish_tiktok_live_comment();

-- Backfill comments already received before this projection was installed.
insert into public.tiktok_live_public_comments (
  event_id, commenter_username, commenter_avatar_url, comment_text, received_at
)
select id, commenter_username, commenter_avatar_url, comment_text, received_at
from public.tiktok_live_events
on conflict (event_id) do nothing;

-- Public comment updates can be delivered to the auction page over Supabase Realtime.
do $$ begin
  alter publication supabase_realtime add table public.tiktok_live_public_comments;
exception when duplicate_object then null; when insufficient_privilege then null;
end $$;
