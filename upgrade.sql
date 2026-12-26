begin;
create table public.profiles (
  id uuid primary key references auth.users on delete cascade,
  full_name text not null default '', phone text not null default '',
  barangay text not null default '', landmark text not null default '',
  is_admin boolean not null default false, suspended boolean not null default false,
  archived boolean not null default false, consent_at timestamptz,
  created_at timestamptz not null default now());
create table public.settings (
  id int primary key default 1 check (id = 1),
  base_fee numeric not null default 30, per_km numeric not null default 10,
  tricycle_extra numeric not null default 10, per_item numeric not null default 0.5,
  commission_pct numeric not null default 10, max_active int not null default 3,
  open_hour int not null default 0, close_hour int not null default 24);
insert into public.settings default values;
create table public.barangays (name text primary key, km numeric not null, active boolean not null default true);
insert into public.barangays (name, km) values
  ('Burgos',1),('Gomez',1),('Magsaysay',1),('Rizal (Poblacion)',1),('Talolong',1),('Bocboc',1.5),('Danlagan',1.5),
  ('Del Pilar',2),('Peñafrancia',2.5),('Villa Hermosa',3.5),('Canda Ilaya',4),('Pansol',5),('Canda Ibaba',6);
create table public.complaints (
  id bigint generated always as identity primary key, user_id uuid not null references auth.users,
  order_id bigint references public.orders on delete set null, message text not null,
  reply text not null default '', status text not null default 'open', created_at timestamptz not null default now());
create table public.admin_log (
  id bigint generated always as identity primary key, admin_id uuid not null, action text not null,
  created_at timestamptz not null default now());

alter table public.shops add status text not null default 'pending', add barangay text not null default '',
  add address text not null default '', add phone text not null default '', add description text not null default '',
  add archived boolean not null default false;
alter table public.riders add status text not null default 'pending', add online boolean not null default false,
  add archived boolean not null default false;
alter table public.menu_items add photo_url text not null default '', add deleted boolean not null default false;
alter table public.orders add notes text not null default '', add barangay text not null default '',
  add subtotal numeric not null default 0, add rider_fee numeric not null default 0,
  add commission numeric not null default 0, add rider_accepted boolean not null default false,
  add passed uuid[] not null default '{}', add delivered_at timestamptz;
update public.shops set status = 'approved';
update public.riders set status = 'approved';
update public.orders set subtotal = total - delivery_fee, rider_fee = delivery_fee,
  rider_accepted = rider_id is not null, delivered_at = case when status = 'delivered' then created_at end;
insert into public.profiles (id, full_name, is_admin)
  select id, 'Admin', true from auth.users where email is not null order by created_at limit 1;

-- All access now goes through the checked functions below
do $$ declare r record; begin
  for r in select tablename, policyname from pg_policies where schemaname = 'public' loop
    execute format('drop policy %I on public.%I', r.policyname, r.tablename);
  end loop;
end $$;
alter table public.profiles enable row level security;
alter table public.settings enable row level security;
alter table public.barangays enable row level security;
alter table public.complaints enable row level security;
alter table public.admin_log enable row level security;
revoke all on all tables in schema public from anon, authenticated;
drop function public.place_order, public.claim_order, public.set_status;

create function public.is_admin() returns boolean language sql stable security definer set search_path = public as
$$ select exists (select 1 from profiles where id = auth.uid() and is_admin and not suspended and not archived) $$;

create function public.need_user() returns profiles language plpgsql security definer set search_path = public as $$
declare p profiles;
begin
  select * into p from profiles where id = auth.uid();
  if not found then raise exception 'Please register or sign in'; end if;
  if p.suspended or p.archived then raise exception 'This account is suspended. Contact Elpisfood.'; end if;
  return p;
end $$;

create function public.config() returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'settings', (select to_jsonb(s) from settings s),
    'barangays', (select jsonb_agg(b order by b.km, b.name) from barangays b where active),
    'me', (select to_jsonb(p) from profiles p where id = auth.uid())) $$;

create function public.save_profile(p_name text, p_phone text, p_barangay text, p_landmark text, p_consent boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Please sign in'; end if;
  if trim(p_name) = '' or trim(p_phone) = '' then raise exception 'Name and phone are required'; end if;
  if not p_consent and not exists (select 1 from profiles where id = auth.uid() and consent_at is not null) then
    raise exception 'Please agree to the privacy notice'; end if;
  insert into profiles (id, full_name, phone, barangay, landmark, consent_at)
  values (auth.uid(), trim(p_name), trim(p_phone), p_barangay, p_landmark, now())
  on conflict (id) do update set full_name = excluded.full_name, phone = excluded.phone,
    barangay = excluded.barangay, landmark = excluded.landmark,
    consent_at = coalesce(profiles.consent_at, now());
end $$;

create function public.list_shops() returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(to_jsonb(s) - 'owner_id' order by s.free_delivery desc, s.name), '[]')
  from shops s where status = 'approved' and not archived $$;

create function public.shop_menu(p_shop bigint) returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(m order by m.name), '[]') from menu_items m
  where shop_id = p_shop and available and not deleted $$;

create function public.match_riders() returns void language plpgsql security definer set search_path = public as $$
declare o record;
begin
  for o in select * from orders where rider_id is null and status in ('accepted','ready') order by id for update loop
    update orders set rider_id = (
      select r.user_id from riders r left join profiles p on p.id = r.user_id
      where r.status = 'approved' and r.online and not r.archived and r.vehicle = o.vehicle
        and not coalesce(p.suspended or p.archived, false) and not r.user_id = any(o.passed)
      order by (select count(*) from orders x where x.rider_id = r.user_id
                and x.status in ('accepted','ready','picked_up')), random()
      limit 1)
    where id = o.id;
  end loop;
end $$;

create function public.place_order(p_shop bigint, p_barangay text, p_landmark text, p_vehicle text, p_notes text, p_items jsonb)
returns bigint language plpgsql security definer set search_path = public as $$
declare
  me profiles := need_user(); cfg settings; v_shop shops; v_menu menu_items; v_item record;
  v_km numeric; v_order bigint; v_fee numeric; v_sum numeric := 0; v_qty int := 0;
  v_hour int := extract(hour from now() at time zone 'Asia/Manila');
begin
  select * into cfg from settings;
  if v_hour < cfg.open_hour or v_hour >= cfg.close_hour then raise exception 'Ordering is closed at this hour'; end if;
  if trim(p_landmark) = '' then raise exception 'Add a street or landmark'; end if;
  select km into v_km from barangays where name = p_barangay and active;
  if v_km is null then raise exception 'We do not deliver there yet'; end if;
  if (select count(*) from orders where customer_id = me.id and status not in ('delivered','cancelled')) >= cfg.max_active then
    raise exception 'You have too many active orders'; end if;
  select * into v_shop from shops where id = p_shop and is_open and status = 'approved' and not archived;
  if not found then raise exception 'Shop is closed'; end if;
  if coalesce(jsonb_array_length(p_items), 0) = 0 then raise exception 'Cart is empty'; end if;
  insert into orders (customer_id, shop_id, customer_name, phone, address, barangay, vehicle, notes, delivery_fee, total)
  values (me.id, p_shop, me.full_name, me.phone, p_barangay || ', ' || p_landmark, p_barangay, p_vehicle, left(p_notes, 300), 0, 0)
  returning id into v_order;
  for v_item in select * from jsonb_to_recordset(p_items) as x(id bigint, qty int) loop
    select * into v_menu from menu_items where id = v_item.id and shop_id = p_shop and available and not deleted;
    if not found or v_item.qty is null or v_item.qty not between 1 and 20 then raise exception 'An item is not available'; end if;
    insert into order_items (order_id, name, price, qty) values (v_order, v_menu.name, v_menu.price, v_item.qty);
    v_sum := v_sum + v_menu.price * v_item.qty; v_qty := v_qty + v_item.qty;
  end loop;
  v_fee := cfg.base_fee + cfg.per_km * greatest(0, v_km - 1)
    + case when p_vehicle = 'tricycle' then cfg.tricycle_extra else 0 end + cfg.per_item * v_qty;
  update orders set subtotal = v_sum, rider_fee = v_fee,
    delivery_fee = case when v_shop.free_delivery then 0 else v_fee end,
    total = v_sum + case when v_shop.free_delivery then 0 else v_fee end,
    commission = round(v_sum * cfg.commission_pct / 100, 2) where id = v_order;
  return v_order;
end $$;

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
