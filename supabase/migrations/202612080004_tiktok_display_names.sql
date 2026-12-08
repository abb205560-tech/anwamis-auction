-- Store TikTok's public nickname separately from the private account handle.
alter table public.tiktok_live_events add column if not exists commenter_display_name text;
alter table public.tiktok_live_public_comments add column if not exists commenter_display_name text;

create or replace function public.publish_tiktok_live_comment()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  insert into public.tiktok_live_public_comments (
    event_id, commenter_display_name, commenter_username, commenter_avatar_url, comment_text, received_at
  ) values (
    new.id, new.commenter_display_name, new.commenter_username, new.commenter_avatar_url, new.comment_text, new.received_at
  )
  on conflict (event_id) do update set commenter_display_name = excluded.commenter_display_name;
  return new;
end;
$$;
revoke all on function public.publish_tiktok_live_comment() from public, anon, authenticated;
drop trigger if exists tiktok_live_event_public_projection on public.tiktok_live_events;
create trigger tiktok_live_event_public_projection
  after insert or update of commenter_display_name on public.tiktok_live_events
  for each row execute function public.publish_tiktok_live_comment();

update public.tiktok_live_public_comments p
set commenter_display_name = e.commenter_display_name
from public.tiktok_live_events e
where p.event_id = e.id and p.commenter_display_name is distinct from e.commenter_display_name;
