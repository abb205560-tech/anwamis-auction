-- Re-derive bid amounts from the canonical stored comment, including on duplicate delivery.
-- This is an additive function replacement; it does not alter tables or auction/user data.
-- Apply after 202612070004_atomic_tiktok_event_ingestion.sql.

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
  normalized_comment text;
  amount_text text;
  match_count integer := 0;
  parsed_amount numeric;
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
    -- Keep the first accepted event as canonical; retries cannot change its author/comment.
    select * into event_row
      from public.tiktok_live_events
      where provider_event_id = trim(p_provider_event_id);
    if not found then
      raise exception 'Could not resolve concurrent duplicate event' using errcode = '40001';
    end if;
  end if;

  -- Parse only the canonical stored comment. Handles ASCII, Arabic-Indic and Persian
  -- digits, optional thousands separators, and one unambiguous amount per comment.
  normalized_comment := translate(
    replace(replace(event_row.comment_text, '٬', ''), ',', ''),
    '٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹',
    '01234567890123456789'
  );
  normalized_comment := replace(normalized_comment, '٫', '.');

  select count(*), min((captures)[2])
    into match_count, amount_text
    from regexp_matches(
      normalized_comment,
      '(^|[[:space:]])([0-9]{2,12}([.][0-9]{1,2})?)([[:space:]]|$|ر|ريال|﷼)',
      'g'
    ) as captures;

  if match_count = 1 then
    begin
      parsed_amount := amount_text::numeric;
    exception when invalid_text_representation or numeric_value_out_of_range then
      parsed_amount := null;
    end;
    if parsed_amount is not null and (parsed_amount <= 0 or parsed_amount > 999999999999.99) then
      parsed_amount := null;
    end if;
  end if;

  -- Kept in the RPC signature for compatibility with the deployed Edge Function;
  -- parsed_amount intentionally comes from the canonical database comment instead.
  if parsed_amount is not null then
    insert into public.tiktok_bid_requests(event_id, amount)
    values (event_row.id, parsed_amount)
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
