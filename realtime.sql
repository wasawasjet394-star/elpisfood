begin;

-- 1. Send a signal when an order's status or rider changes.
--    The signal holds only the order number.
create or replace function public.notify_order_change() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  begin
    perform realtime.send(
      jsonb_build_object('order_id', new.id),
      'order_changed',
      'orders:' || new.customer_id::text,
      true);  -- true = private channel
  exception when others then
    -- A failed signal must never stop an order update
    raise warning 'Order signal failed: %', sqlerrm;
  end;
  return null;
end $$;
revoke execute on function public.notify_order_change() from public, anon, authenticated;

drop trigger if exists order_signal on public.orders;
create trigger order_signal after update on public.orders
for each row when (
  old.status is distinct from new.status
  or old.rider_id is distinct from new.rider_id
  or old.rider_accepted is distinct from new.rider_accepted)
execute function public.notify_order_change();

-- 2. A signed-in user may receive only the channel named after their own ID.
--    There is no insert rule, so app users cannot send signals.
drop policy if exists "receive own order signals" on realtime.messages;
create policy "receive own order signals" on realtime.messages
for select to authenticated
using (
  extension = 'broadcast'
  and (select realtime.topic()) = 'orders:' || (select auth.uid())::text);

commit;

-- Should list only the rule above. Send a screenshot if you see others.
select policyname, cmd, roles, qual from pg_policies
where schemaname = 'realtime' and tablename = 'messages';
