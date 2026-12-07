-- مزاد النواميس الإلكتروني: core schema and least-privilege policies.
-- Run once in Supabase SQL Editor. No service-role key belongs in the browser.

create extension if not exists pgcrypto;

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  display_name text not null default 'مشارك' check (char_length(display_name) between 1 and 60),
  suspended boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists public.user_roles (
  user_id uuid not null references auth.users(id) on delete cascade,
  role text not null check (role in ('admin')),
  created_at timestamptz not null default now(),
  primary key (user_id, role)
);

create table if not exists public.auctions (
  id uuid primary key default gen_random_uuid(),
  title text not null check (char_length(title) between 1 and 140),
  category text not null default 'other' check (category in ('cars','plates','other')),
  details text not null default '' check (char_length(details) <= 4000),
  image_url text,
  starting_price numeric(14,2) not null check (starting_price > 0),
  current_bid numeric(14,2) not null check (current_bid >= starting_price),
  highest_bidder_id uuid references public.profiles(id) on delete set null,
  highest_bidder_name text,
  winner_id uuid references public.profiles(id) on delete set null,
  status text not null default 'draft' check (status in ('draft','open','paused','ended')),
  created_by uuid references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  ended_at timestamptz
);

create table if not exists public.bids (
  id uuid primary key default gen_random_uuid(),
  auction_id uuid not null references public.auctions(id) on delete cascade,
  bidder_id uuid not null references public.profiles(id) on delete restrict,
  bidder_name text not null,
  amount numeric(14,2) not null check (amount > 0),
  created_at timestamptz not null default now()
);
create index if not exists bids_auction_created_idx on public.bids (auction_id, created_at desc);
create index if not exists auctions_created_idx on public.auctions (created_at desc);

create table if not exists public.audit_logs (
  id uuid primary key default gen_random_uuid(),
  actor_id uuid references public.profiles(id) on delete set null,
  action text not null,
  entity_type text not null,
  entity_id uuid,
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
create index if not exists audit_logs_created_idx on public.audit_logs (created_at desc);

create table if not exists public.platform_settings (
  key text primary key,
  value text not null default '',
  updated_by uuid references public.profiles(id) on delete set null,
  updated_at timestamptz not null default now()
);

-- Automatically create a participant profile after Supabase Auth signup.
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  insert into public.profiles (id, display_name)
  values (new.id, coalesce(nullif(left(trim(new.raw_user_meta_data ->> 'display_name'), 60), ''), 'مشارك'))
  on conflict (id) do nothing;
  return new;
end;
$$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
for each row execute function public.handle_new_user();

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.user_roles where user_id = (select auth.uid()) and role = 'admin');
$$;
revoke all on function public.is_admin() from public;
grant execute on function public.is_admin() to anon, authenticated;

create or replace function public.touch_updated_at()
returns trigger language plpgsql set search_path = '' as $$
begin new.updated_at = now(); return new; end;
$$;
drop trigger if exists auctions_touch_updated_at on public.auctions;
create trigger auctions_touch_updated_at before update on public.auctions
for each row execute function public.touch_updated_at();
drop trigger if exists settings_touch_updated_at on public.platform_settings;
create trigger settings_touch_updated_at before update on public.platform_settings
for each row execute function public.touch_updated_at();

create or replace function public.write_audit_log()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  entity_uuid uuid;
  action_name text;
begin
  if tg_op = 'INSERT' then entity_uuid := new.id; action_name := 'create';
  elsif tg_op = 'UPDATE' then entity_uuid := new.id; action_name := 'update';
  else entity_uuid := old.id; action_name := 'delete'; end if;
  insert into public.audit_logs(actor_id, action, entity_type, entity_id, details)
  values ((select auth.uid()), action_name, tg_table_name, entity_uuid,
    case when tg_table_name = 'bids' and tg_op = 'INSERT'
      then jsonb_build_object('auction_id', new.auction_id, 'amount', new.amount, 'bidder_name', new.bidder_name)
      when tg_table_name = 'auctions' and tg_op = 'INSERT'
      then jsonb_build_object('title', new.title, 'status', new.status)
      when tg_table_name = 'auctions' and tg_op = 'UPDATE'
      then jsonb_build_object('title', new.title, 'status', new.status)
      else '{}'::jsonb end);
  return coalesce(new, old);
end;
$$;
drop trigger if exists auctions_audit on public.auctions;
create trigger auctions_audit after insert or update or delete on public.auctions
for each row execute function public.write_audit_log();
drop trigger if exists bids_audit on public.bids;
create trigger bids_audit after insert on public.bids
for each row execute function public.write_audit_log();

-- One serialized transaction validates and records each bid, preventing races and stale-client tampering.
create or replace function public.place_bid(p_auction_id uuid, p_amount numeric)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  caller uuid := auth.uid();
  account public.profiles%rowtype;
  item public.auctions%rowtype;
  new_bid public.bids%rowtype;
begin
  if caller is null then raise exception 'سجّل الدخول قبل المزايدة.' using errcode = '28000'; end if;
  select * into account from public.profiles where id = caller;
  if not found then raise exception 'ملف المستخدم غير موجود.' using errcode = 'P0002'; end if;
  if account.suspended then raise exception 'تم إيقاف حسابك عن المزايدة.' using errcode = '42501'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'قيمة السومة غير صحيحة.' using errcode = '22023'; end if;
  select * into item from public.auctions where id = p_auction_id for update;
  if not found then raise exception 'المزاد غير موجود.' using errcode = 'P0002'; end if;
  if item.status <> 'open' then raise exception 'المزاد غير مفتوح للمزايدة.' using errcode = '55000'; end if;
  if p_amount <= greatest(item.starting_price, item.current_bid) then raise exception 'يجب أن تكون السومة أعلى من السعر الحالي.' using errcode = '22023'; end if;
  insert into public.bids(auction_id, bidder_id, bidder_name, amount)
  values (item.id, caller, account.display_name, p_amount) returning * into new_bid;
  update public.auctions set current_bid = p_amount, highest_bidder_id = caller,
    highest_bidder_name = account.display_name, winner_id = null where id = item.id;
  return jsonb_build_object('id', new_bid.id, 'auction_id', new_bid.auction_id, 'amount', new_bid.amount, 'created_at', new_bid.created_at);
end;
$$;
revoke all on function public.place_bid(uuid, numeric) from public;
grant execute on function public.place_bid(uuid, numeric) to authenticated;

alter table public.profiles enable row level security;
alter table public.user_roles enable row level security;
alter table public.auctions enable row level security;
alter table public.bids enable row level security;
alter table public.audit_logs enable row level security;
alter table public.platform_settings enable row level security;

-- Profiles: own profile or administrators may read; only admins may change moderation state.
drop policy if exists "profiles_read_self_or_admin" on public.profiles;
create policy "profiles_read_self_or_admin" on public.profiles for select to authenticated
using (id = (select auth.uid()) or (select public.is_admin()));
drop policy if exists "profiles_admin_update" on public.profiles;
create policy "profiles_admin_update" on public.profiles for update to authenticated
using ((select public.is_admin())) with check ((select public.is_admin()));

-- Role assignments are only readable by the owner (to display their own authorization) and admins.
drop policy if exists "roles_read_self_or_admin" on public.user_roles;
create policy "roles_read_self_or_admin" on public.user_roles for select to authenticated
using (user_id = (select auth.uid()) or (select public.is_admin()));

-- Public can view published (non-draft) auctions. Mutations are administrator-only.
drop policy if exists "auctions_read_published" on public.auctions;
create policy "auctions_read_published" on public.auctions for select to anon, authenticated
using (status <> 'draft' or (select public.is_admin()));
drop policy if exists "auctions_admin_insert" on public.auctions;
create policy "auctions_admin_insert" on public.auctions for insert to authenticated
with check ((select public.is_admin()));
drop policy if exists "auctions_admin_update" on public.auctions;
create policy "auctions_admin_update" on public.auctions for update to authenticated
using ((select public.is_admin())) with check ((select public.is_admin()));
drop policy if exists "auctions_admin_delete" on public.auctions;
create policy "auctions_admin_delete" on public.auctions for delete to authenticated
using ((select public.is_admin()));

-- Bid history is publicly readable; writes must go through place_bid().
drop policy if exists "bids_read_all" on public.bids;
create policy "bids_read_all" on public.bids for select to anon, authenticated using (true);

-- Audit trail is administrator-only, and direct writes are not granted.
drop policy if exists "audit_admin_read" on public.audit_logs;
create policy "audit_admin_read" on public.audit_logs for select to authenticated using ((select public.is_admin()));

-- Public can read the configured live link; only administrators may edit settings.
drop policy if exists "settings_read_all" on public.platform_settings;
create policy "settings_read_all" on public.platform_settings for select to anon, authenticated using (true);
drop policy if exists "settings_admin_insert" on public.platform_settings;
create policy "settings_admin_insert" on public.platform_settings for insert to authenticated with check ((select public.is_admin()));
drop policy if exists "settings_admin_update" on public.platform_settings;
create policy "settings_admin_update" on public.platform_settings for update to authenticated using ((select public.is_admin())) with check ((select public.is_admin()));

-- Explicit grants complement RLS; there are intentionally no direct bid or role write grants.
grant usage on schema public to anon, authenticated;
grant select on public.auctions, public.bids, public.platform_settings to anon, authenticated;
grant select on public.profiles, public.user_roles, public.audit_logs to authenticated;
grant insert, update, delete on public.auctions to authenticated;
grant update on public.profiles to authenticated;
grant insert, update on public.platform_settings to authenticated;
revoke all on public.user_roles, public.audit_logs from anon, authenticated;
grant select on public.user_roles, public.audit_logs to authenticated;
revoke insert, update, delete on public.bids from anon, authenticated;
revoke insert, update, delete on public.user_roles, public.audit_logs from anon, authenticated;

-- Enable realtime updates (the publication exists on Supabase projects).
do $$ begin
  alter publication supabase_realtime add table public.auctions;
exception when duplicate_object then null;
end $$;
do $$ begin
  alter publication supabase_realtime add table public.bids;
exception when duplicate_object then null;
end $$;
