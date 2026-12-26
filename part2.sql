begin;
create function public.order_list(p_kind text, p_shop bigint default null) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(x order by x.id desc), '[]') from (
    select o.*, s.name shop_name, s.phone shop_phone,
      concat_ws(', ', nullif(s.barangay,''), nullif(s.address,'')) pickup,
      r.name rider_name, r.phone rider_phone,
      (select jsonb_agg(i) from order_items i where i.order_id = o.id) items
    from orders o join shops s on s.id = o.shop_id left join riders r on r.user_id = o.rider_id
    where (p_kind = 'customer' and o.customer_id = auth.uid())
       or (p_kind = 'shop' and s.id = p_shop and (s.owner_id = auth.uid() or is_admin()))
       or (p_kind = 'rider' and o.rider_id = auth.uid())
       or (p_kind = 'admin' and is_admin())
    order by o.id desc limit 100) x $$;

create function public.set_status(p_order bigint, p_status text) returns void
language plpgsql security definer set search_path = public as $$
declare me profiles := need_user(); o orders; v_owner uuid;
begin
  select * into o from orders where id = p_order for update;
  select owner_id into v_owner from shops where id = o.shop_id;
  if not coalesce(
       (p_status = 'cancelled' and me.is_admin and o.status not in ('delivered','cancelled'))
    or (p_status = 'cancelled' and o.customer_id = me.id and o.status = 'new')
    or ((v_owner = me.id or me.is_admin) and ((o.status = 'new' and p_status in ('accepted','cancelled'))
                          or (o.status = 'accepted' and p_status = 'ready')))
    or (o.rider_id = me.id and o.rider_accepted and ((o.status = 'ready' and p_status = 'picked_up')
                          or (o.status = 'picked_up' and p_status = 'delivered'))), false)
  then raise exception 'That change is not allowed'; end if;
  update orders set status = p_status, delivered_at = case when p_status = 'delivered' then now() end where id = p_order;
  perform match_riders();
end $$;

create function public.rider_answer(p_order bigint, p_accept boolean) returns void
language plpgsql security definer set search_path = public as $$
declare me profiles := need_user();
begin
  if not exists (select 1 from riders where user_id = me.id and status = 'approved' and not archived) then
    raise exception 'Rider is not approved'; end if;
  update orders set rider_accepted = p_accept,
    rider_id = case when p_accept then rider_id end,
    passed = case when p_accept then passed else passed || me.id end
  where id = p_order and rider_id = me.id and not rider_accepted and status in ('accepted','ready');
  if not found then raise exception 'This delivery is no longer yours'; end if;
  perform match_riders();
end $$;

create function public.my_shop(p_shop bigint default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me profiles := need_user(); s shops;
begin
  select * into s from shops where not archived and
    case when p_shop is not null and me.is_admin then id = p_shop else owner_id = me.id end order by id limit 1;
  return jsonb_build_object('shop', case when s.id is not null then to_jsonb(s) end,
    'menu', (select coalesce(jsonb_agg(m order by m.name), '[]') from menu_items m where shop_id = s.id and not deleted),
    'all', case when me.is_admin then (select jsonb_agg(jsonb_build_object('id', id, 'name', name) order by name) from shops where not archived) end,
    'today', (select jsonb_build_object('orders', count(*), 'sales', coalesce(sum(subtotal),0), 'commission', coalesce(sum(commission),0))
      from orders where shop_id = s.id and status = 'delivered'
      and (delivered_at at time zone 'Asia/Manila')::date = (now() at time zone 'Asia/Manila')::date),
    'total', (select jsonb_build_object('orders', count(*), 'sales', coalesce(sum(subtotal),0), 'commission', coalesce(sum(commission),0))
      from orders where shop_id = s.id and status = 'delivered'));
end $$;

create function public.save_shop(p_id bigint, p_name text, p_category text, p_barangay text, p_address text,
  p_phone text, p_description text, p_open boolean, p_free boolean) returns void
language plpgsql security definer set search_path = public as $$
declare me profiles := need_user();
begin
  if trim(p_name) = '' then raise exception 'Shop name is required'; end if;
  if p_id is null then
    if exists (select 1 from shops where owner_id = me.id and not archived) then raise exception 'You already have a shop'; end if;
    insert into shops (owner_id, name, category, barangay, address, phone, description)
    values (me.id, p_name, p_category, p_barangay, p_address, p_phone, p_description);
  else
    update shops set name = p_name, category = p_category, barangay = p_barangay, address = p_address,
      phone = p_phone, description = p_description, is_open = p_open, free_delivery = p_free
    where id = p_id and (owner_id = me.id or me.is_admin);
    if not found then raise exception 'Not your shop'; end if;
  end if;
end $$;

create function public.save_item(p_shop bigint, p_id bigint, p_name text, p_price numeric,
  p_available boolean, p_photo text, p_delete boolean default false) returns void
language plpgsql security definer set search_path = public as $$
declare me profiles := need_user();
begin
  if not exists (select 1 from shops where id = p_shop and (owner_id = me.id or me.is_admin)) then
    raise exception 'Not your shop'; end if;
  if trim(p_name) = '' or p_price is null or p_price < 0 then raise exception 'Enter a name and price'; end if;
  if p_id is null then
    insert into menu_items (shop_id, name, price, photo_url) values (p_shop, p_name, p_price, coalesce(p_photo,''));
  else
    update menu_items set name = p_name, price = p_price, available = p_available,
      photo_url = coalesce(p_photo, photo_url), deleted = p_delete where id = p_id and shop_id = p_shop;
  end if;
end $$;

create function public.my_rider() returns jsonb language plpgsql security definer set search_path = public as $$
declare me profiles := need_user();
begin
  perform match_riders();
  return jsonb_build_object('rider', (select to_jsonb(r) from riders r where user_id = me.id and not archived),
    'today', (select jsonb_build_object('n', count(*), 'earned', coalesce(sum(rider_fee),0)) from orders
      where rider_id = me.id and status = 'delivered'
      and (delivered_at at time zone 'Asia/Manila')::date = (now() at time zone 'Asia/Manila')::date),
    'total', (select jsonb_build_object('n', count(*), 'earned', coalesce(sum(rider_fee),0)) from orders
      where rider_id = me.id and status = 'delivered'));
end $$;

create function public.register_rider(p_vehicle text) returns void language plpgsql security definer set search_path = public as $$
declare me profiles := need_user();
begin
  insert into riders (user_id, name, phone, vehicle) values (me.id, me.full_name, me.phone, p_vehicle)
  on conflict (user_id) do nothing;
end $$;

create function public.set_online(p_online boolean) returns void language plpgsql security definer set search_path = public as $$
declare me profiles := need_user();
begin
  update riders set online = p_online where user_id = me.id and status = 'approved';
  if not found then raise exception 'Rider is not approved yet'; end if;
  if not p_online then
    update orders set rider_id = null where rider_id = me.id and not rider_accepted and status in ('accepted','ready');
  end if;
  perform match_riders();
end $$;

create function public.send_complaint(p_order bigint, p_message text) returns void
language plpgsql security definer set search_path = public as $$
declare me profiles := need_user();
begin
  if trim(p_message) = '' then raise exception 'Write your complaint first'; end if;
  if not exists (select 1 from orders where id = p_order and customer_id = me.id) then raise exception 'Not your order'; end if;
  insert into complaints (user_id, order_id, message) values (me.id, p_order, left(p_message, 500));
end $$;

create function public.my_complaints() returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(c order by c.id desc), '[]') from complaints c where user_id = auth.uid() $$;

create function public.admin_data() returns jsonb language plpgsql security definer set search_path = public as $$
declare today date := (now() at time zone 'Asia/Manila')::date;
begin
  if not is_admin() then raise exception 'Admins only'; end if;
  return jsonb_build_object(
    'users', (select coalesce(jsonb_agg(x order by x.created_at desc), '[]') from (
        select p.*, u.email from profiles p join auth.users u on u.id = p.id) x),
    'shops', (select coalesce(jsonb_agg(x order by x.id), '[]') from (
        select s.*, u.email from shops s join auth.users u on u.id = s.owner_id) x),
    'riders', (select coalesce(jsonb_agg(x order by x.name), '[]') from (
        select r.*, u.email from riders r join auth.users u on u.id = r.user_id) x),
    'barangays', (select jsonb_agg(b order by km, name) from barangays b),
    'complaints', (select coalesce(jsonb_agg(x order by x.id desc), '[]') from (
        select c.*, p.full_name, p.phone from complaints c left join profiles p on p.id = c.user_id) x),
    'daily', (select coalesce(jsonb_agg(x order by x.period desc), '[]') from (
        select to_char(delivered_at at time zone 'Asia/Manila', 'YYYY-MM-DD') period, count(*) orders,
          sum(subtotal) sales, sum(commission) commission, sum(rider_fee) fees
        from orders where status = 'delivered' group by 1 order by 1 desc limit 14) x),
    'monthly', (select coalesce(jsonb_agg(x order by x.period desc), '[]') from (
        select to_char(delivered_at at time zone 'Asia/Manila', 'YYYY-MM') period, count(*) orders,
          sum(subtotal) sales, sum(commission) commission, sum(rider_fee) fees
        from orders where status = 'delivered' group by 1 order by 1 desc limit 12) x),
    'areas', (select coalesce(jsonb_agg(x order by x.orders desc), '[]') from (
        select barangay, count(*) orders, count(distinct customer_id) customers
        from orders where barangay <> '' group by 1) x),
    'live', jsonb_build_object(
        'today', (select count(*) from orders where (created_at at time zone 'Asia/Manila')::date = today),
        'active', (select count(*) from orders where status not in ('delivered','cancelled')),
        'online', (select count(*) from riders where online and status = 'approved')),
    'log', (select coalesce(jsonb_agg(x order by x.id desc), '[]') from (
        select l.*, p.full_name from admin_log l left join profiles p on p.id = l.admin_id order by l.id desc limit 30) x));
end $$;

create function public.admin_set(p_kind text, p_id text, p_value text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only'; end if;
  if p_kind in ('user_suspend','user_archive','user_admin') and p_id = auth.uid()::text then
    raise exception 'You cannot do that to your own account'; end if;
  case p_kind
    when 'user_suspend' then update profiles set suspended = p_value::boolean where id = p_id::uuid;
    when 'user_archive' then update profiles set archived = p_value::boolean where id = p_id::uuid;
    when 'user_admin' then update profiles set is_admin = p_value::boolean where id = p_id::uuid;
    when 'shop_status' then update shops set status = p_value where id = p_id::bigint;
    when 'shop_archive' then update shops set archived = p_value::boolean where id = p_id::bigint;
    when 'rider_status' then update riders set status = p_value, online = false where user_id = p_id::uuid;
    when 'rider_archive' then update riders set archived = p_value::boolean, online = false where user_id = p_id::uuid;
    when 'setting' then
      if p_value::numeric < 0 then raise exception 'Use zero or more'; end if;
      execute format('update settings set %I = $1::numeric where id = 1', p_id) using p_value;
    when 'barangay' then insert into barangays (name, km) values (p_id, p_value::numeric)
      on conflict (name) do update set km = excluded.km, active = true;
    when 'barangay_off' then update barangays set active = false where name = p_id;
    when 'complaint' then update complaints set reply = p_value, status = 'resolved' where id = p_id::bigint;
    else raise exception 'Unknown action';
  end case;
  insert into admin_log (admin_id, action) values (auth.uid(), concat_ws(' ', p_kind, p_id, p_value));
end $$;

revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function public.config, public.list_shops, public.shop_menu to anon, authenticated;
grant execute on function public.is_admin, public.save_profile, public.place_order, public.order_list, public.set_status,
  public.rider_answer, public.my_shop, public.save_shop, public.save_item, public.my_rider, public.register_rider,
  public.set_online, public.send_complaint, public.my_complaints, public.admin_data, public.admin_set to authenticated;

insert into storage.buckets (id, name, public) values ('food', 'food', true) on conflict (id) do nothing;
create policy "upload own food photos" on storage.objects for insert to authenticated
  with check (bucket_id = 'food' and (storage.foldername(name))[1] = auth.uid()::text);
commit;
