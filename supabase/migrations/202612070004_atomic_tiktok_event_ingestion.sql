-- Atomic, idempotent event ingestion for the already-created TikTok inbox tables.
-- Does not create, drop, truncate, or modify any auction/user data or existing table policy.
-- Apply after 202612070003_tiktok_live_inbox.sql.

create or replace function public.ingest_tiktok_live_event(
  p_provider_event_id text,
  p_live_id text,
  p_commenter_id text,
  p_username text,
  p_avatar_url text,
  p_comment_text text,
  p_bid_amount numeric
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  event_row public.tiktok_live_events%rowtype;
  did_insert boolean := false;
  has_request boolean := false;
begin
  if p_provider_event_id is null or length(trim(p_provider_event_id)) not between 1 and 256 then
    raise exception 'Invalid provider event ID' using errcode = '22023';
  end if;
  if p_username is null or length(trim(p_username)) not between 1 and 100 then
    raise exception 'Invalid commenter username' using errcode = '22023';
  end if;
  if p_comment_text is null or length(trim(p_comment_text)) not between 1 and 2000 then
    raise exception 'Invalid comment text' using errcode = '22023';
  end if;
  if p_live_id is not null and length(p_live_id) > 160 then
    raise exception 'Invalid LIVE ID' using errcode = '22023';
  end if;
  if p_commenter_id is not null and length(p_commenter_id) > 160 then
    raise exception 'Invalid commenter ID' using errcode = '22023';
  end if;
  if p_avatar_url is not null and (length(p_avatar_url) > 2048 or p_avatar_url !~ '^https://') then
    raise exception 'Invalid avatar URL' using errcode = '22023';
  end if;
  if p_bid_amount is not null and (p_bid_amount <= 0 or p_bid_amount > 999999999999.99) then
    raise exception 'Invalid bid amount' using errcode = '22023';
  end if;

  insert into public.tiktok_live_events(
    provider_event_id, live_id, commenter_id, commenter_username,
    commenter_avatar_url, comment_text
  ) values (
    trim(p_provider_event_id), p_live_id, p_commenter_id, trim(p_username),
    p_avatar_url, trim(p_comment_text)
  )
  on conflict (provider_event_id) do nothing
  returning * into event_row;

  if found then
    did_insert := true;
  else
    -- If this is a retry, use the canonical first event body. Do not let a replay
    -- with the same provider ID mutate the original comment or bidder identity.
    select * into event_row
      from public.tiktok_live_events
      where provider_event_id = trim(p_provider_event_id);
    if not found then
      raise exception 'Could not resolve concurrent duplicate event' using errcode = '40001';
    end if;
  end if;

  -- Idempotently repair a previously stored event that has no bid request yet, while
  -- keeping event + request writes within one database transaction.
  if p_bid_amount is not null then
    insert into public.tiktok_bid_requests(event_id, amount)
    values (event_row.id, p_bid_amount)
    on conflict (event_id) do nothing;
  end if;

  select exists (
    select 1 from public.tiktok_bid_requests where event_id = event_row.id
  ) into has_request;

  return jsonb_build_object(
    'event_id', event_row.id,
    'duplicate', not did_insert,
    'bid_request', has_request
  );
end;
$$;

revoke all on function public.ingest_tiktok_live_event(text, text, text, text, text, text, numeric)
  from public, anon, authenticated;
grant execute on function public.ingest_tiktok_live_event(text, text, text, text, text, text, numeric)
  to service_role;
