-- Preserve the exact remaining auction time while paused, then resume from that value.
alter table public.auctions
  add column if not exists paused_remaining_seconds integer;

create or replace function public.set_auction_two_minute_timer()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if new.status = 'open' then
      new.ends_at := coalesce(new.ends_at, now() + interval '2 minutes');
    else
      new.ends_at := null;
    end if;
    return new;
  end if;

  if old.status = 'open' and new.status = 'paused' then
    new.paused_remaining_seconds := greatest(
      0,
      ceil(extract(epoch from (coalesce(old.ends_at, now()) - now())))::integer
    );
    new.ends_at := null;
  elsif old.status = 'paused' and new.status = 'open' then
    new.ends_at := now() + make_interval(secs => greatest(coalesce(old.paused_remaining_seconds, 120), 0));
    new.paused_remaining_seconds := null;
  elsif new.status in ('ended', 'draft') then
    new.ends_at := null;
    new.paused_remaining_seconds := null;
  elsif new.status = 'open' and new.ends_at is null then
    new.ends_at := now() + interval '2 minutes';
  end if;
  return new;
end;
$$;

drop trigger if exists auctions_pause_resume_timer on public.auctions;
drop trigger if exists auctions_two_minute_timer on public.auctions;
create trigger auctions_two_minute_timer
before insert or update of status on public.auctions
for each row execute function public.set_auction_two_minute_timer();

-- Preserve the existing insert-time two-minute timer behavior.
drop trigger if exists auctions_two_minute_timer on public.auctions;
create trigger auctions_two_minute_timer
before insert or update of status on public.auctions
for each row execute function public.set_auction_two_minute_timer();

-- Re-derive numeric amounts from the canonical comment and auto-accept only previously verified TikTok identities.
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
  link_row public.tiktok_identity_links%rowtype;
  account public.profiles%rowtype;
  item public.auctions%rowtype;
  target_auction uuid;
  already_approved boolean := false;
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
    select exists(select 1 from public.tiktok_bid_requests where event_id = event_row.id and status = 'approved')
      into already_approved;
    if not already_approved then
      -- Auto-accept only a TikTok handle already verified and linked by an admin.
      select * into link_row
        from public.tiktok_identity_links
        where normalized_username = lower(regexp_replace(trim(event_row.commenter_username), '^@', ''));
      if found then
        select * into account from public.profiles where id = link_row.user_id for update;
        select nullif(value, '')::uuid into target_auction
          from public.platform_settings where key = 'tiktok_live_auction_id';
        if found and account.id is not null and not account.suspended and target_auction is not null then
          select * into item from public.auctions where id = target_auction for update;
          if found and item.status = 'open'
             and parsed_amount > greatest(item.starting_price, item.current_bid) then
            insert into public.bids(auction_id, bidder_id, bidder_name, amount)
              values (item.id, account.id, account.display_name, parsed_amount);
            update public.auctions set current_bid = parsed_amount,
              highest_bidder_id = account.id, highest_bidder_name = account.display_name,
              winner_id = null where id = item.id;
            insert into public.tiktok_bid_requests(event_id, auction_id, amount, status,
              linked_user_id, reviewed_at, review_note)
            values (event_row.id, item.id, parsed_amount, 'approved', account.id, now(),
              'اعتماد تلقائي: حساب TikTok موثق مسبقاً')
            on conflict (event_id) do update set
              auction_id = excluded.auction_id, amount = excluded.amount, status = 'approved',
              linked_user_id = excluded.linked_user_id, reviewed_at = excluded.reviewed_at,
              review_note = excluded.review_note;
          else
            insert into public.tiktok_bid_requests(event_id, amount)
            values (event_row.id, parsed_amount) on conflict (event_id) do nothing;
          end if;
        else
          insert into public.tiktok_bid_requests(event_id, amount)
          values (event_row.id, parsed_amount) on conflict (event_id) do nothing;
        end if;
      else
        insert into public.tiktok_bid_requests(event_id, amount)
        values (event_row.id, parsed_amount) on conflict (event_id) do nothing;
      end if;
    end if;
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
