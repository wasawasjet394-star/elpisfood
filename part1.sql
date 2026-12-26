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

commit;
