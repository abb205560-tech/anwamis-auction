-- TikTok LIVE event intake scaffold. This migration does NOT connect to TikTok by itself.
-- Apply after the existing initial schema migration.

create table if not exists public.tiktok_live_events (
  id uuid primary key default gen_random_uuid(),
  provider_event_id text not null unique,
  live_id text,
  commenter_id text,
  commenter_username text not null,
  commenter_avatar_url text,
  comment_text text not null,
  received_at timestamptz not null default now()
);
create index if not exists tiktok_live_events_received_idx on public.tiktok_live_events(received_at desc);

create table if not exists public.tiktok_bid_requests (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null unique references public.tiktok_live_events(id) on delete cascade,
  auction_id uuid references public.auctions(id) on delete set null,
  amount numeric(14,2) not null check (amount > 0),
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  linked_user_id uuid references public.profiles(id) on delete set null,
  reviewed_by uuid references public.profiles(id) on delete set null,
  reviewed_at timestamptz,
  review_note text,
  created_at timestamptz not null default now()
);
create index if not exists tiktok_bid_requests_created_idx on public.tiktok_bid_requests(created_at desc);

-- External TikTok handles must be manually verified by an administrator before they can bid.
create table if not exists public.tiktok_identity_links (
  id uuid primary key default gen_random_uuid(),
  normalized_username text not null unique,
  user_id uuid not null references public.profiles(id) on delete cascade,
  verified_by uuid not null references public.profiles(id) on delete restrict,
  verified_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  check (normalized_username = lower(regexp_replace(trim(normalized_username), '^@', '')))
);

alter table public.tiktok_live_events enable row level security;
alter table public.tiktok_bid_requests enable row level security;
alter table public.tiktok_identity_links enable row level security;

drop policy if exists "tiktok_events_admin_read" on public.tiktok_live_events;
create policy "tiktok_events_admin_read" on public.tiktok_live_events
  for select to authenticated using ((select public.is_admin()));
drop policy if exists "tiktok_requests_admin_read" on public.tiktok_bid_requests;
create policy "tiktok_requests_admin_read" on public.tiktok_bid_requests
  for select to authenticated using ((select public.is_admin()));
drop policy if exists "tiktok_links_admin_read" on public.tiktok_identity_links;
create policy "tiktok_links_admin_read" on public.tiktok_identity_links
  for select to authenticated using ((select public.is_admin()));
drop policy if exists "tiktok_links_admin_insert" on public.tiktok_identity_links;
create policy "tiktok_links_admin_insert" on public.tiktok_identity_links
  for insert to authenticated with check ((select public.is_admin()) and verified_by = (select auth.uid()));
drop policy if exists "tiktok_links_admin_update" on public.tiktok_identity_links;
create policy "tiktok_links_admin_update" on public.tiktok_identity_links
  for update to authenticated using ((select public.is_admin()))
  with check ((select public.is_admin()) and verified_by = (select auth.uid()));
drop policy if exists "tiktok_links_admin_delete" on public.tiktok_identity_links;
create policy "tiktok_links_admin_delete" on public.tiktok_identity_links
  for delete to authenticated using ((select public.is_admin()));

grant select on public.tiktok_live_events, public.tiktok_bid_requests, public.tiktok_identity_links to authenticated;
grant insert, update, delete on public.tiktok_identity_links to authenticated;
revoke insert, update, delete on public.tiktok_live_events, public.tiktok_bid_requests from anon, authenticated;

-- Admin decisions only. Approval requires a verified handle-to-account link and then uses
-- a row lock plus the same invariants as place_bid; no LIVE comment is auto-approved.
create or replace function public.review_tiktok_bid_request(p_request_id uuid, p_accept boolean, p_note text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  caller uuid := auth.uid();
  request_row public.tiktok_bid_requests%rowtype;
  event_row public.tiktok_live_events%rowtype;
  link_row public.tiktok_identity_links%rowtype;
  account public.profiles%rowtype;
  item public.auctions%rowtype;
  target_auction uuid;
begin
  if caller is null or not public.is_admin() then
    raise exception 'صلاحية المدير مطلوبة لمراجعة الطلب.' using errcode = '42501';
  end if;
  select * into request_row from public.tiktok_bid_requests where id = p_request_id for update;
  if not found then raise exception 'طلب المزايدة غير موجود.' using errcode = 'P0002'; end if;
  if request_row.status <> 'pending' then raise exception 'تمت مراجعة هذا الطلب مسبقاً.' using errcode = '55000'; end if;
  select * into event_row from public.tiktok_live_events where id = request_row.event_id;
  if not found then raise exception 'تعليق TikTok المرتبط غير موجود.' using errcode = 'P0002'; end if;

  if not p_accept then
    update public.tiktok_bid_requests set status = 'rejected', reviewed_by = caller,
      reviewed_at = now(), review_note = left(coalesce(p_note, ''), 500)
      where id = request_row.id;
    return jsonb_build_object('status', 'rejected');
  end if;

  select * into link_row from public.tiktok_identity_links
    where normalized_username = lower(regexp_replace(trim(event_row.commenter_username), '^@', ''));
  if not found then
    raise exception 'لا يوجد حساب مشارك مرتبط ومتحقق من اسم TikTok هذا. تحقق من هوية صاحبه واربطه أولاً.' using errcode = '23503';
  end if;
  select * into account from public.profiles where id = link_row.user_id for update;
  if not found or account.suspended then raise exception 'حساب المشارك غير موجود أو موقوف.' using errcode = '42501'; end if;
  select nullif(value, '')::uuid into target_auction from public.platform_settings where key = 'tiktok_live_auction_id';
  if target_auction is null then raise exception 'حدد مزاداً للبث من لوحة الربط أولاً.' using errcode = '22023'; end if;
  select * into item from public.auctions where id = target_auction for update;
  if not found or item.status <> 'open' then raise exception 'المزاد المرتبط بالبث غير موجود أو غير مفتوح.' using errcode = '55000'; end if;
  if request_row.amount <= greatest(item.starting_price, item.current_bid) then
    raise exception 'قيمة الطلب لم تعد أعلى من السعر الحالي؛ ارفضه أو اطلب من المشارك إرسال سومة جديدة.' using errcode = '22023';
  end if;
  insert into public.bids(auction_id, bidder_id, bidder_name, amount)
    values (item.id, account.id, account.display_name, request_row.amount);
  update public.auctions set current_bid = request_row.amount, highest_bidder_id = account.id,
    highest_bidder_name = account.display_name, winner_id = null where id = item.id;
  update public.tiktok_bid_requests set status = 'approved', auction_id = item.id,
    linked_user_id = account.id, reviewed_by = caller, reviewed_at = now(),
    review_note = left(coalesce(p_note, ''), 500) where id = request_row.id;
  return jsonb_build_object('status', 'approved', 'auction_id', item.id, 'amount', request_row.amount);
end;
$$;
revoke all on function public.review_tiktok_bid_request(uuid, boolean, text) from public, anon;
grant execute on function public.review_tiktok_bid_request(uuid, boolean, text) to authenticated;

-- Add new tables to Supabase Realtime where publication changes are permitted.
do $$ begin alter publication supabase_realtime add table public.tiktok_live_events;
exception when duplicate_object then null; when insufficient_privilege then null; end $$;
do $$ begin alter publication supabase_realtime add table public.tiktok_bid_requests;
exception when duplicate_object then null; when insufficient_privilege then null; end $$;
