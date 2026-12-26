-- ===== CHARO Bazar full setup (একবারে চালান) =====

-- 1) products-এর নতুন কলাম
alter table products add column if not exists compare_at_price numeric;
alter table products add column if not exists is_active boolean not null default true;
alter table products add column if not exists is_new boolean not null default false;
alter table products add column if not exists is_best_seller boolean not null default false;
alter table products add column if not exists sizes text[] default '{}';
alter table products add column if not exists colors text[] default '{}';
alter table products add column if not exists created_at timestamptz not null default now();

-- 2) টেবিল
create sequence if not exists order_seq start 1001;

create table if not exists profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  full_name text, phone text, created_at timestamptz not null default now());

create table if not exists orders (
  id bigint generated always as identity primary key,
  created_at timestamptz not null default now());
alter table orders add column if not exists order_number text;
alter table orders add column if not exists user_id uuid references auth.users(id) on delete set null;
alter table orders add column if not exists customer_name text;
alter table orders add column if not exists phone text;
alter table orders add column if not exists address text;
alter table orders add column if not exists payment_method text default 'cod';
alter table orders add column if not exists trx_id text;
alter table orders add column if not exists subtotal numeric default 0;
alter table orders add column if not exists delivery_fee numeric default 0;
alter table orders add column if not exists discount numeric default 0;
alter table orders add column if not exists total numeric not null default 0;
alter table orders add column if not exists coupon_code text;
alter table orders add column if not exists status text not null default 'Pending';
alter table orders drop column if exists items;
alter table orders drop column if exists payment;
create unique index if not exists orders_number_key on orders(order_number);

create table if not exists order_items (
  id bigint generated always as identity primary key,
  order_id bigint not null references orders(id) on delete cascade,
  product_id text, product_name text, price numeric, quantity int not null default 1, options text);

create table if not exists addresses (
  id bigint generated always as identity primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  recipient_name text, phone text, address_line text,
  created_at timestamptz not null default now());

create table if not exists coupons (
  code text primary key,
  discount_type text not null default 'percentage',
  discount_value numeric not null,
  is_active boolean not null default true,
  expires_at date,
  created_at timestamptz not null default now());

create table if not exists reviews (
  id bigint generated always as identity primary key,
  product_id text not null,
  user_id uuid not null references auth.users(id) on delete cascade,
  rating int not null check (rating between 1 and 5),
  review_text text,
  created_at timestamptz not null default now(),
  unique (product_id, user_id));

create table if not exists contact_messages (
  id bigint generated always as identity primary key,
  name text, phone text, message text,
  created_at timestamptz not null default now());

-- 3) নতুন ইউজার হলে profile তৈরি
create or replace function handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into profiles(id, full_name, phone)
  values (new.id, new.raw_user_meta_data->>'full_name', new.raw_user_meta_data->>'phone')
  on conflict do nothing;
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
for each row execute function handle_new_user();
insert into profiles(id, full_name, phone)
select id, raw_user_meta_data->>'full_name', raw_user_meta_data->>'phone' from auth.users
on conflict do nothing;

-- 4) নিরাপত্তা (RLS)
alter table products enable row level security;
alter table profiles enable row level security;
alter table orders enable row level security;
alter table order_items enable row level security;
alter table addresses enable row level security;
alter table coupons enable row level security;
alter table reviews enable row level security;
alter table contact_messages enable row level security;

drop policy if exists "public read products" on products;
drop policy if exists "read active products" on products;
create policy "read active products" on products for select using (coalesce(is_active, true) or is_admin());
drop policy if exists "admin write products" on products;
create policy "admin write products" on products for all to authenticated using (is_admin()) with check (is_admin());

drop policy if exists "anyone can place order" on orders;
drop policy if exists "admin read orders" on orders;
drop policy if exists "admin update orders" on orders;
drop policy if exists "own orders" on orders;
create policy "own orders" on orders for select to authenticated using (user_id = auth.uid() or is_admin());
create policy "admin update orders" on orders for update to authenticated using (is_admin()) with check (is_admin());

drop policy if exists "own order items" on order_items;
create policy "own order items" on order_items for select to authenticated
using (exists (select 1 from orders o where o.id = order_id and (o.user_id = auth.uid() or is_admin())));

drop policy if exists "own profile read" on profiles;
create policy "own profile read" on profiles for select to authenticated using (id = auth.uid() or is_admin());
drop policy if exists "own profile update" on profiles;
create policy "own profile update" on profiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

drop policy if exists "own addresses" on addresses;
create policy "own addresses" on addresses for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists "admin coupons" on coupons;
create policy "admin coupons" on coupons for all to authenticated using (is_admin()) with check (is_admin());

drop policy if exists "read reviews" on reviews;
create policy "read reviews" on reviews for select using (true);
drop policy if exists "write own review" on reviews;
create policy "write own review" on reviews for insert to authenticated with check (user_id = auth.uid());
drop policy if exists "update own review" on reviews;
create policy "update own review" on reviews for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists "admin delete review" on reviews;
create policy "admin delete review" on reviews for delete to authenticated using (is_admin());

drop policy if exists "send message" on contact_messages;
create policy "send message" on contact_messages for insert to anon, authenticated with check (true);
drop policy if exists "admin read messages" on contact_messages;
create policy "admin read messages" on contact_messages for select to authenticated using (is_admin());

-- 5) ছবির বাকেট
insert into storage.buckets (id, name, public) values ('product-images', 'product-images', true) on conflict (id) do nothing;
drop policy if exists "public read images" on storage.objects;
create policy "public read images" on storage.objects for select using (bucket_id = 'product-images');
drop policy if exists "admin upload images" on storage.objects;
create policy "admin upload images" on storage.objects for insert to authenticated with check (bucket_id = 'product-images' and is_admin());

-- 6) কুপন যাচাই
create or replace function check_coupon(p_code text)
returns table(code text, discount_type text, discount_value numeric)
language sql security definer set search_path = public as $$
  select c.code, c.discount_type, c.discount_value from coupons c
  where upper(c.code) = upper(trim(p_code)) and c.is_active
    and (c.expires_at is null or c.expires_at >= current_date)
$$;
grant execute on function check_coupon(text) to anon, authenticated;

-- 7) নিরাপদ অর্ডার (দাম ও স্টক সার্ভারে যাচাই হয়)
create or replace function place_order(p_items jsonb, p_name text, p_phone text, p_address text,
  p_payment text, p_coupon text, p_trx text)
returns text language plpgsql security definer set search_path = public as $$
declare
  it jsonb; l jsonb; pr record; c record; q int;
  sub numeric := 0; fee numeric := 0; disc numeric := 0;
  oid bigint; onum text; lines jsonb := '[]'::jsonb; pay text;
begin
  if p_name is null or length(trim(p_name)) < 2 then raise exception 'নাম দিন'; end if;
  if p_phone is null or p_phone !~ '^(\+?88)?01[3-9][0-9]{8}$' then raise exception 'সঠিক মোবাইল নম্বর দিন'; end if;
  if p_address is null or length(trim(p_address)) < 8 then raise exception 'পুরো ঠিকানা দিন'; end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then raise exception 'ব্যাগ খালি'; end if;
  if jsonb_array_length(p_items) > 30 then raise exception 'অনেক বেশি পণ্য'; end if;
  pay := case when p_payment = 'bkash' then 'bkash' else 'cod' end;
  if pay = 'bkash' and (p_trx is null or length(trim(p_trx)) < 6) then raise exception 'bKash TrxID দিন'; end if;

  for it in select value from jsonb_array_elements(p_items) loop
    q := coalesce((it->>'qty')::int, 0);
    if q < 1 or q > 20 then raise exception 'পরিমাণ সঠিক নয়'; end if;
    select * into pr from products where id::text = it->>'id' and coalesce(is_active, true) for update;
    if not found then raise exception 'পণ্য পাওয়া যায়নি'; end if;
    if pr.stock < q then raise exception '% স্টকে নেই', pr.name; end if;
    update products set stock = stock - q where id = pr.id;
    sub := sub + pr.price * q;
    lines := lines || jsonb_build_object('id', pr.id::text, 'name', pr.name, 'price', pr.price, 'qty', q, 'opt', coalesce(it->>'opt', ''));
  end loop;

  if p_coupon is not null and length(trim(p_coupon)) > 0 then
    select * into c from coupons where upper(code) = upper(trim(p_coupon)) and is_active
      and (expires_at is null or expires_at >= current_date);
    if found then
      if c.discount_type = 'percentage' then disc := round(sub * c.discount_value / 100);
      else disc := least(c.discount_value, sub); end if;
    end if;
  end if;

  fee := case when sub >= 2500 then 0 else 80 end;
  onum := 'CB' || to_char(now() at time zone 'Asia/Dhaka', 'YYMMDD') || '-' || nextval('order_seq');

  insert into orders(order_number, user_id, customer_name, phone, address, payment_method, trx_id,
                     subtotal, delivery_fee, discount, total, coupon_code, status)
  values (onum, auth.uid(), trim(p_name), p_phone, trim(p_address), pay, nullif(trim(coalesce(p_trx, '')), ''),
          sub, fee, disc, sub - disc + fee, case when disc > 0 then upper(trim(p_coupon)) end, 'Pending')
  returning id into oid;

  for l in select value from jsonb_array_elements(lines) loop
    insert into order_items(order_id, product_id, product_name, price, quantity, options)
    values (oid, l->>'id', l->>'name', (l->>'price')::numeric, (l->>'qty')::int, nullif(l->>'opt', ''));
  end loop;
  return onum;
end $$;
grant execute on function place_order(jsonb, text, text, text, text, text, text) to anon, authenticated;

-- 8) নমুনা কুপন ও পণ্য (পরে অ্যাডমিন থেকে বদলাতে পারবেন)
insert into coupons(code, discount_type, discount_value) values ('WELCOME10', 'percentage', 10) on conflict do nothing;

insert into products (name, category, price, compare_at_price, stock, image_url, description, sizes, colors, is_new, is_best_seller, is_active)
select * from (values
 ('রিভাইটালাইজিং সিরাম','Skincare',1850::numeric,2300::numeric,30,'p1-serum.jpg','হায়ালুরনিক অ্যাসিড ও ভিটামিন সি-র হালকা সিরাম। ত্বক আর্দ্র ও উজ্জ্বল রাখে।','{30ml,50ml}'::text[],'{}'::text[],false,true,true),
 ('পেটাল পিঙ্ক লিপ টিন্ট','Cosmetics',950,1200,40,'p2-tint.jpg','নরম ভেলভেট ফিনিশের টিন্ট। ঠোঁট ও গালে ব্যবহার করা যায়।','{}','{পেটাল পিঙ্ক,বেরি,টেরাকোটা}',true,false,true),
 ('গ্লো রুটিন সেট','Skincare',2650,3100,15,'p3-set.jpg','সিরাম ও লিপ টিন্ট একসঙ্গে, উপহার দেওয়ার জন্যও সুন্দর।','{}','{}',true,false,true),
 ('লিনেন শার্ট','Fashion',2250,2700,25,'p4-shirt.jpg','হালকা লিনেন মিক্স কাপড়ের ক্রিম শার্ট, গরমে আরামদায়ক।','{S,M,L,XL}','{}',false,true,true),
 ('প্লিটেড ট্রাউজার','Fashion',2850,3400,20,'p5-trouser.jpg','গাঢ় সবুজ ওয়াইড-লেগ ট্রাউজার, অফিস ও পার্টি দুই জায়গায় মানানসই।','{S,M,L,XL}','{}',false,false,true),
 ('নিট ভেস্ট','Fashion',1950,2400,18,'p6-vest.jpg','বেইজ রঙের নিট ভেস্ট, শার্টের ওপর পরলে সুন্দর লাগে।','{S,M,L}','{}',true,false,true),
 ('ইকাত ক্লাচ','Accessories',1450,1800,12,'p7-clutch.jpg','ঐতিহ্যবাহী নকশার হালকা ক্লাচ, ফোন ও কার্ড রাখার জায়গা আছে।','{}','{}',false,false,true),
 ('ক্রসবডি ব্যাগ','Accessories',3450,4200,10,'p8-bag.jpg','গোল্ডেন বাকলসহ নরম ক্রসবডি ব্যাগ, প্রতিদিনের জন্য।','{}','{বেইজ,ব্রাউন}',false,true,true)
) as v(name, category, price, compare_at_price, stock, image_url, description, sizes, colors, is_new, is_best_seller, is_active)
where not exists (select 1 from products p where p.name = v.name);
