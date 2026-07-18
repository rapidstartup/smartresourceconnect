-- Smart Resource Connect database contract.
--
-- The application has no trusted server-side authorization layer. All data
-- exposed through Supabase therefore has an explicit grant and RLS policy.

create extension if not exists pgcrypto with schema extensions;

create type public.app_role as enum ('admin', 'provider', 'requester');
create type public.listing_status as enum ('available', 'reserved', 'fulfilled', 'closed');

create table public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  email text not null,
  role public.app_role not null default 'requester',
  created_at timestamptz not null default now()
);

create table public.surplus (
  id uuid primary key default extensions.gen_random_uuid(),
  provider_id uuid not null references public.profiles (id) on delete cascade,
  title text not null check (length(trim(title)) > 0),
  description text,
  category text not null check (length(trim(category)) > 0),
  quantity numeric not null check (quantity > 0),
  unit text not null check (length(trim(unit)) > 0),
  location text not null check (length(trim(location)) > 0),
  available_until timestamptz not null,
  status public.listing_status not null default 'available',
  posted_at timestamptz not null default now()
);

create table public.demand (
  id uuid primary key default extensions.gen_random_uuid(),
  requester_id uuid not null references public.profiles (id) on delete cascade,
  title text not null check (length(trim(title)) > 0),
  description text,
  category text not null check (length(trim(category)) > 0),
  quantity numeric not null check (quantity > 0),
  unit text not null check (length(trim(unit)) > 0),
  location text not null check (length(trim(location)) > 0),
  needed_by timestamptz not null,
  status public.listing_status not null default 'available',
  posted_at timestamptz not null default now()
);

create index surplus_provider_id_idx on public.surplus (provider_id);
create index surplus_matching_idx on public.surplus (category, location, status);
create index demand_requester_id_idx on public.demand (requester_id);
create index demand_matching_idx on public.demand (category, location, status);

-- These helpers are SECURITY DEFINER so policies can consult the caller's
-- profile without recursively evaluating the profiles policy.
create or replace function public.current_user_role()
returns public.app_role
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select p.role
  from public.profiles as p
  where p.id = auth.uid();
$$;

create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1
    from public.profiles as p
    where p.id = auth.uid()
      and p.role = 'admin'::public.app_role
  );
$$;

-- Keep profiles in sync with Supabase Auth. Role is deliberately not copied
-- from user metadata: only an administrator may grant administrator access.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  insert into public.profiles (id, email)
  values (new.id, new.email)
  on conflict (id) do update set email = excluded.email;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute procedure public.handle_new_user();

alter table public.profiles enable row level security;
alter table public.surplus enable row level security;
alter table public.demand enable row level security;

create policy profiles_select_own_or_admin
  on public.profiles for select
  to authenticated
  using (id = auth.uid() or public.is_admin());

create policy profiles_insert_admin
  on public.profiles for insert
  to authenticated
  with check (public.is_admin());

create policy profiles_update_own_or_admin
  on public.profiles for update
  to authenticated
  using (id = auth.uid() or public.is_admin())
  with check (
    public.is_admin()
    or (id = auth.uid() and role = public.current_user_role())
  );

create policy profiles_delete_admin
  on public.profiles for delete
  to authenticated
  using (public.is_admin());

create policy surplus_select_own_or_admin
  on public.surplus for select
  to authenticated
  using (provider_id = auth.uid() or public.is_admin());

create policy surplus_insert_owner_or_admin
  on public.surplus for insert
  to authenticated
  with check (
    public.is_admin()
    or (
      provider_id = auth.uid()
      and public.current_user_role() = 'provider'::public.app_role
    )
  );

create policy surplus_update_owner_or_admin
  on public.surplus for update
  to authenticated
  using (provider_id = auth.uid() or public.is_admin())
  with check (provider_id = auth.uid() or public.is_admin());

create policy surplus_delete_owner_or_admin
  on public.surplus for delete
  to authenticated
  using (provider_id = auth.uid() or public.is_admin());

create policy demand_select_own_or_admin
  on public.demand for select
  to authenticated
  using (requester_id = auth.uid() or public.is_admin());

create policy demand_insert_owner_or_admin
  on public.demand for insert
  to authenticated
  with check (
    public.is_admin()
    or (
      requester_id = auth.uid()
      and public.current_user_role() = 'requester'::public.app_role
    )
  );

create policy demand_update_owner_or_admin
  on public.demand for update
  to authenticated
  using (requester_id = auth.uid() or public.is_admin())
  with check (requester_id = auth.uid() or public.is_admin());

create policy demand_delete_owner_or_admin
  on public.demand for delete
  to authenticated
  using (requester_id = auth.uid() or public.is_admin());

-- This is the only cross-owner read path. It checks ownership of the source
-- listing, then returns only matching IDs, score, and match dimensions. A
-- caller cannot use it to read an arbitrary owner's source record.
create or replace function public.match_resources(
  p_surplus_id uuid default null,
  p_demand_id uuid default null
)
returns table (
  surplus_id uuid,
  demand_id uuid,
  score numeric,
  category_match boolean,
  location_match boolean,
  sufficient_quantity boolean,
  valid_timeframe boolean
)
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  caller uuid := auth.uid();
  source_owner uuid;
begin
  if caller is null then
    raise exception 'authentication required' using errcode = '42501';
  end if;

  if (p_surplus_id is null) = (p_demand_id is null) then
    raise exception 'provide exactly one source listing' using errcode = '22023';
  end if;

  if p_surplus_id is not null then
    select s.provider_id
      into source_owner
      from public.surplus as s
      where s.id = p_surplus_id;

    if source_owner is null or (source_owner <> caller and not public.is_admin()) then
      raise exception 'source listing is not accessible' using errcode = '42501';
    end if;

    return query
      select
        s.id,
        d.id,
        round((
          case when s.category = d.category then 0.4::numeric else 0 end
          + case when s.location = d.location then 0.3::numeric else 0 end
          + case when s.quantity >= d.quantity then 0.2::numeric else 0 end
          + case when s.available_until >= d.needed_by then 0.1::numeric else 0 end
        ), 4),
        s.category = d.category,
        s.location = d.location,
        s.quantity >= d.quantity,
        s.available_until >= d.needed_by
      from public.surplus as s
      cross join public.demand as d
      where s.id = p_surplus_id
        and s.status = 'available'::public.listing_status
        and d.status = 'available'::public.listing_status
      order by 3 desc, d.posted_at desc;
  else
    select d.requester_id
      into source_owner
      from public.demand as d
      where d.id = p_demand_id;

    if source_owner is null or (source_owner <> caller and not public.is_admin()) then
      raise exception 'source listing is not accessible' using errcode = '42501';
    end if;

    return query
      select
        s.id,
        d.id,
        round((
          case when s.category = d.category then 0.4::numeric else 0 end
          + case when s.location = d.location then 0.3::numeric else 0 end
          + case when s.quantity >= d.quantity then 0.2::numeric else 0 end
          + case when s.available_until >= d.needed_by then 0.1::numeric else 0 end
        ), 4),
        s.category = d.category,
        s.location = d.location,
        s.quantity >= d.quantity,
        s.available_until >= d.needed_by
      from public.surplus as s
      cross join public.demand as d
      where d.id = p_demand_id
        and s.status = 'available'::public.listing_status
        and d.status = 'available'::public.listing_status
      order by 3 desc, s.posted_at desc;
  end if;
end;
$$;

-- Explicit grants make the API surface auditable. Service-role access is not
-- granted here; Supabase's service role bypasses RLS.
revoke all on table public.profiles, public.surplus, public.demand from public, anon;
grant select, insert, update, delete on table public.profiles, public.surplus, public.demand to authenticated;

revoke all on function public.current_user_role() from public, anon, authenticated;
revoke all on function public.is_admin() from public, anon, authenticated;
revoke all on function public.handle_new_user() from public, anon, authenticated;
revoke all on function public.match_resources(uuid, uuid) from public, anon;
grant execute on function public.current_user_role() to authenticated;
grant execute on function public.is_admin() to authenticated;
grant execute on function public.match_resources(uuid, uuid) to authenticated;

-- Attachments are private and must be stored below a caller-owned UUID path,
-- for example: <user-id>/receipt.pdf. This keeps storage authorization in
-- the repository rather than relying on a dashboard-only bucket setting.
insert into storage.buckets (id, name, public)
values ('resource-attachments', 'resource-attachments', false)
on conflict (id) do update set public = false;

alter table storage.objects enable row level security;
revoke all on table storage.objects from public, anon;
grant select, insert, update, delete on table storage.objects to authenticated;

create policy storage_insert_own_or_admin
  on storage.objects for insert
  to authenticated
  with check (
    bucket_id = 'resource-attachments'
    and (
      public.is_admin()
      or (storage.foldername(name))[1] = auth.uid()::text
    )
  );

create policy storage_select_own_or_admin
  on storage.objects for select
  to authenticated
  using (
    bucket_id = 'resource-attachments'
    and (
      public.is_admin()
      or (storage.foldername(name))[1] = auth.uid()::text
    )
  );

create policy storage_update_own_or_admin
  on storage.objects for update
  to authenticated
  using (
    bucket_id = 'resource-attachments'
    and (
      public.is_admin()
      or (storage.foldername(name))[1] = auth.uid()::text
    )
  )
  with check (
    bucket_id = 'resource-attachments'
    and (
      public.is_admin()
      or (storage.foldername(name))[1] = auth.uid()::text
    )
  );

create policy storage_delete_own_or_admin
  on storage.objects for delete
  to authenticated
  using (
    bucket_id = 'resource-attachments'
    and (
      public.is_admin()
      or (storage.foldername(name))[1] = auth.uid()::text
    )
  );
