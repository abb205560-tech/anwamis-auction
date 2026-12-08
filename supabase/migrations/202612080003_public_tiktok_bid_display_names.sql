-- Expose only display names for approved LIVE bids; never expose TikTok handles or internal IDs.
create or replace function public.get_public_tiktok_bid_names(p_request_ids uuid[])
returns table(request_id uuid, display_name text)
language sql
stable
security definer
set search_path = ''
as $$
  select r.id,
         coalesce(nullif(trim(p.display_name), ''), 'مشارك موثق')::text
    from public.tiktok_bid_requests r
    join public.profiles p on p.id = r.linked_user_id
   where r.id = any(coalesce(p_request_ids, array[]::uuid[]))
     and r.status = 'approved'
     and auth.uid() is not null;
$$;

revoke all on function public.get_public_tiktok_bid_names(uuid[]) from public, anon;
grant execute on function public.get_public_tiktok_bid_names(uuid[]) to authenticated;
