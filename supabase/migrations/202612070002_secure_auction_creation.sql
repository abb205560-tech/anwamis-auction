-- Reliable admin auction creation for the existing schema.
-- Safe to apply after 202612070001_initial_schema.sql; does not alter users, roles, or existing auctions.

-- Existing Auth users created before the profile trigger may not yet have a public.profiles row.
-- Create just the caller's profile on demand inside create_auction, using auth metadata only.
create or replace function public.create_auction(
  p_title text,
  p_category text,
  p_details text,
  p_image_url text,
  p_starting_price numeric
)
returns public.auctions
language plpgsql
security definer
set search_path = ''
as $$
declare
  caller uuid := auth.uid();
  auth_user auth.users%rowtype;
  created_auction public.auctions%rowtype;
  safe_title text := trim(coalesce(p_title, ''));
  safe_category text := coalesce(p_category, 'other');
  safe_details text := coalesce(p_details, '');
begin
  if caller is null then
    raise exception 'سجّل الدخول قبل إنشاء المزاد.' using errcode = '28000';
  end if;
  if not public.is_admin() then
    raise exception 'ليست لديك صلاحية إنشاء المزادات.' using errcode = '42501';
  end if;
  if char_length(safe_title) not between 1 and 140 then
    raise exception 'عنوان المزاد مطلوب ويجب ألا يتجاوز 140 حرفاً.' using errcode = '22023';
  end if;
  if safe_category not in ('cars', 'plates', 'other') then
    raise exception 'تصنيف المزاد غير صالح.' using errcode = '22023';
  end if;
  if char_length(safe_details) > 4000 then
    raise exception 'تفاصيل المزاد تتجاوز الحد المسموح.' using errcode = '22023';
  end if;
  if p_starting_price is null or p_starting_price <= 0 then
    raise exception 'سعر الافتتاح يجب أن يكون أكبر من صفر.' using errcode = '22023';
  end if;
  if p_image_url is not null and length(trim(p_image_url)) > 0
     and (length(trim(p_image_url)) > 2048 or trim(p_image_url) !~ '^https://') then
    raise exception 'رابط الصورة يجب أن يبدأ بـ https:// وألا يتجاوز 2048 حرفاً.' using errcode = '22023';
  end if;

  select * into auth_user from auth.users where id = caller;
  if not found then
    raise exception 'تعذر التحقق من حساب المستخدم الحالي.' using errcode = '28000';
  end if;

  insert into public.profiles(id, display_name)
  values (
    caller,
    coalesce(nullif(left(trim(coalesce(auth_user.raw_user_meta_data ->> 'display_name', '')), 60), ''), 'مدير')
  )
  on conflict (id) do nothing;

  insert into public.auctions(
    title, category, details, image_url, starting_price, current_bid, status, created_by
  ) values (
    safe_title, safe_category, safe_details, nullif(trim(coalesce(p_image_url, '')), ''),
    p_starting_price, p_starting_price, 'open', caller
  ) returning * into created_auction;

  return created_auction;
end;
$$;

revoke all on function public.create_auction(text, text, text, text, numeric) from public, anon;
grant execute on function public.create_auction(text, text, text, text, numeric) to authenticated;
