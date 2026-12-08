-- Two-minute anti-sniping countdown for open auctions.
-- A valid bid (including an administrator-approved TikTok LIVE bid) resets the timer.
-- Ordinary chat comments and pending bid requests do not extend the auction.

alter table public.auctions
  add column if not exists ends_at timestamptz;

create or replace function public.set_auction_two_minute_timer()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.status <> 'open' then
    new.ends_at := null;
  elsif tg_op = 'INSERT' then
    new.ends_at := coalesce(new.ends_at, now() + interval '2 minutes');
  elsif old.status is distinct from 'open' then
    new.ends_at := now() + interval '2 minutes';
  elsif new.ends_at is null then
    new.ends_at := now() + interval '2 minutes';
  end if;
  return new;
end;
$$;

drop trigger if exists auctions_two_minute_timer on public.auctions;
create trigger auctions_two_minute_timer
before insert or update of status on public.auctions
for each row execute function public.set_auction_two_minute_timer();

create or replace function public.reset_auction_timer_after_bid()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.auctions
     set ends_at = now() + interval '2 minutes'
   where id = new.auction_id
     and status = 'open';
  return new;
end;
$$;

drop trigger if exists bids_reset_auction_timer on public.bids;
create trigger bids_reset_auction_timer
after insert on public.bids
for each row execute function public.reset_auction_timer_after_bid();

-- Safe for public clients to call: it can only end the specified auction after
-- its persisted deadline has passed. The database clock is authoritative.
create or replace function public.expire_auction_if_due(p_auction_id uuid)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  changed_rows integer;
begin
  update public.auctions
     set status = 'ended',
         ended_at = coalesce(ended_at, now()),
         winner_id = highest_bidder_id,
         ends_at = null
   where id = p_auction_id
     and status = 'open'
     and ends_at is not null
     and ends_at <= now();

  get diagnostics changed_rows = row_count;
  return changed_rows > 0;
end;
$$;

revoke all on function public.expire_auction_if_due(uuid) from public;
grant execute on function public.expire_auction_if_due(uuid) to anon, authenticated;
