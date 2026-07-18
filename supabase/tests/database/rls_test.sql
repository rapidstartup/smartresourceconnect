begin;

select no_plan();

-- The fixtures use real auth.users rows so the profile trigger and auth.uid()
-- behavior are tested in the same way as the Supabase API.
set local role postgres;

insert into auth.users (
  id,
  aud,
  role,
  email,
  encrypted_password,
  email_confirmed_at,
  raw_app_meta_data,
  raw_user_meta_data
)
values
  (
    '00000000-0000-0000-0000-000000000001',
    'authenticated',
    'authenticated',
    'provider@example.com',
    extensions.crypt('test-password', extensions.gen_salt('bf')),
    now(),
    '{}'::jsonb,
    '{}'::jsonb
  ),
  (
    '00000000-0000-0000-0000-000000000002',
    'authenticated',
    'authenticated',
    'requester@example.com',
    extensions.crypt('test-password', extensions.gen_salt('bf')),
    now(),
    '{}'::jsonb,
    '{}'::jsonb
  ),
  (
    '00000000-0000-0000-0000-000000000003',
    'authenticated',
    'authenticated',
    'admin@example.com',
    extensions.crypt('test-password', extensions.gen_salt('bf')),
    now(),
    '{}'::jsonb,
    '{}'::jsonb
  );

update public.profiles
set role = case id
  when '00000000-0000-0000-0000-000000000001'::uuid then 'provider'::public.app_role
  when '00000000-0000-0000-0000-000000000002'::uuid then 'requester'::public.app_role
  when '00000000-0000-0000-0000-000000000003'::uuid then 'admin'::public.app_role
end
where id in (
  '00000000-0000-0000-0000-000000000001'::uuid,
  '00000000-0000-0000-0000-000000000002'::uuid,
  '00000000-0000-0000-0000-000000000003'::uuid
);

insert into public.surplus (
  id, provider_id, title, description, category, quantity, unit, location, available_until
)
values
  (
    '10000000-0000-0000-0000-000000000001',
    '00000000-0000-0000-0000-000000000001',
    'Provider surplus',
    'A provider-owned listing',
    'food',
    100,
    'kg',
    'Lagos',
    '2030-01-01T00:00:00Z'
  ),
  (
    '10000000-0000-0000-0000-000000000002',
    '00000000-0000-0000-0000-000000000001',
    'Provider surplus to delete',
    'An owner delete fixture',
    'food',
    25,
    'kg',
    'Lagos',
    '2030-01-01T00:00:00Z'
  );

insert into public.demand (
  id, requester_id, title, description, category, quantity, unit, location, needed_by
)
values
  (
    '20000000-0000-0000-0000-000000000001',
    '00000000-0000-0000-0000-000000000002',
    'Requester demand',
    'A requester-owned listing',
    'food',
    50,
    'kg',
    'Lagos',
    '2029-01-01T00:00:00Z'
  ),
  (
    '20000000-0000-0000-0000-000000000002',
    '00000000-0000-0000-0000-000000000002',
    'Requester demand to delete',
    'An owner delete fixture',
    'food',
    10,
    'kg',
    'Lagos',
    '2029-01-01T00:00:00Z'
  );

insert into storage.objects (bucket_id, name, metadata)
values (
  'resource-attachments',
  '00000000-0000-0000-0000-000000000001/receipt.txt',
  '{}'::jsonb
);

select has_table('public', 'profiles', 'profiles table exists');
select has_table('public', 'surplus', 'surplus table exists');
select has_table('public', 'demand', 'demand table exists');
select ok(
  (select relrowsecurity from pg_class where oid = 'public.profiles'::regclass),
  'profiles has RLS enabled'
);
select ok(
  (select relrowsecurity from pg_class where oid = 'public.surplus'::regclass),
  'surplus has RLS enabled'
);
select ok(
  (select relrowsecurity from pg_class where oid = 'public.demand'::regclass),
  'demand has RLS enabled'
);
select ok(
  (select relrowsecurity from pg_class where oid = 'storage.objects'::regclass),
  'storage objects have RLS enabled'
);
select has_function(
  'public',
  'match_resources',
  array['uuid', 'uuid'],
  'match_resources function exists'
);
select is(
  (select public from storage.buckets where id = 'resource-attachments'),
  false,
  'attachment bucket is private'
);

-- Anonymous callers have neither table grants nor function execute grants.
set local role anon;
do $$
begin
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('request.jwt.claim.role', 'anon', true);
end
$$;

select throws_ok($$select * from public.profiles$$, '42501', null, 'anonymous cannot read profiles');
select throws_ok($$select * from public.surplus$$, '42501', null, 'anonymous cannot read surplus');
select throws_ok($$select * from public.demand$$, '42501', null, 'anonymous cannot read demand');
select throws_ok($$select * from storage.objects$$, '42501', null, 'anonymous cannot read storage objects');
select throws_ok(
  $$select * from public.match_resources('10000000-0000-0000-0000-000000000001'::uuid, null)$$,
  '42501',
  null,
  'anonymous cannot execute matchmaking'
);
select throws_ok($$select public.current_user_role()$$, '42501', null, 'anonymous cannot inspect user role');
select throws_ok($$select public.is_admin()$$, '42501', null, 'anonymous cannot inspect admin status');

-- The provider can read and change only provider-owned records. Role changes
-- are not self-service, even though the provider may update its email.
set local role authenticated;
do $$
begin
  perform set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000001', true);
  perform set_config('request.jwt.claim.role', 'authenticated', true);
end
$$;

select is((select count(*) from public.profiles), 1::bigint, 'provider sees only its profile');
select is(public.current_user_role(), 'provider'::public.app_role, 'provider role is resolved from profile');
select is(public.is_admin(), false, 'provider is not an administrator');
select is((select count(*) from public.surplus), 2::bigint, 'provider sees its surplus');
select is((select count(*) from public.demand), 0::bigint, 'provider cannot see requester demand');
select is(
  (select count(*) from storage.objects where bucket_id = 'resource-attachments'),
  1::bigint,
  'provider sees its attachment'
);

update public.profiles
set email = 'provider-updated@example.com'
where id = '00000000-0000-0000-0000-000000000001';
select is(
  (select email from public.profiles where id = '00000000-0000-0000-0000-000000000001'),
  'provider-updated@example.com',
  'provider can update its profile'
);
select throws_ok(
  $$update public.profiles set role = 'admin' where id = '00000000-0000-0000-0000-000000000001'$$,
  '42501',
  null,
  'provider cannot promote itself'
);

update public.surplus
set title = 'Provider surplus updated'
where id = '10000000-0000-0000-0000-000000000001';
select is(
  (select title from public.surplus where id = '10000000-0000-0000-0000-000000000001'),
  'Provider surplus updated',
  'provider can update its surplus'
);
select throws_ok(
  $$update public.surplus set provider_id = '00000000-0000-0000-0000-000000000002' where id = '10000000-0000-0000-0000-000000000001'$$,
  '42501',
  null,
  'provider cannot transfer surplus ownership'
);
delete from public.surplus where id = '10000000-0000-0000-0000-000000000002';
select is((select count(*) from public.surplus), 1::bigint, 'provider can delete its surplus');
select is(
  (select count(*) from public.match_resources('10000000-0000-0000-0000-000000000001'::uuid, null)),
  1::bigint,
  'provider can match from its surplus'
);
select throws_ok(
  $$select * from public.match_resources(null, '20000000-0000-0000-0000-000000000001'::uuid)$$,
  '42501',
  null,
  'provider cannot match from a requester demand'
);

-- A requester is a cross-tenant user for the provider rows and vice versa.
do $$
begin
  perform set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000002', true);
end
$$;

select is((select count(*) from public.profiles), 1::bigint, 'requester sees only its profile');
select is(public.current_user_role(), 'requester'::public.app_role, 'requester role is resolved from profile');
select is(public.is_admin(), false, 'requester is not an administrator');
select is((select count(*) from public.surplus), 0::bigint, 'cross-tenant surplus is hidden');
select is((select count(*) from public.demand), 2::bigint, 'requester sees its demand');
select is(
  (select count(*) from storage.objects where bucket_id = 'resource-attachments'),
  0::bigint,
  'cross-tenant attachment is hidden'
);

update public.surplus
set title = 'Cross-tenant update'
where id = '10000000-0000-0000-0000-000000000001';
delete from public.surplus where id = '10000000-0000-0000-0000-000000000001';
select is(
  (select count(*) from public.surplus where id = '10000000-0000-0000-0000-000000000001'),
  0::bigint,
  'cross-tenant user cannot see provider surplus'
);
update public.demand
set title = 'Requester demand updated'
where id = '20000000-0000-0000-0000-000000000001';
delete from public.demand where id = '20000000-0000-0000-0000-000000000002';
select is((select count(*) from public.demand), 1::bigint, 'requester can update and delete its demand');
select is(
  (select count(*) from public.match_resources(null, '20000000-0000-0000-0000-000000000001'::uuid)),
  1::bigint,
  'requester can match from its demand'
);
select throws_ok(
  $$select * from public.match_resources('10000000-0000-0000-0000-000000000001'::uuid, null)$$,
  '42501',
  null,
  'requester cannot match from a provider surplus'
);

-- Storage ownership is based on the first path component, so changing a path
-- cannot be used to move an object into another tenant.
select throws_ok(
  $$insert into storage.objects (bucket_id, name, metadata) values ('resource-attachments', '00000000-0000-0000-0000-000000000001/new.txt', '{}'::jsonb)$$,
  '42501',
  null,
  'requester cannot upload to a provider path'
);

-- Administrators can audit and manage every tenant's record, while the
-- matchmaking function still requires a valid source ID.
do $$
begin
  perform set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000003', true);
end
$$;

select is((select count(*) from public.profiles), 3::bigint, 'admin sees all profiles');
select is(public.current_user_role(), 'admin'::public.app_role, 'admin role is resolved from profile');
select is(public.is_admin(), true, 'admin status is resolved from profile');
select is((select count(*) from public.surplus), 1::bigint, 'admin sees all surplus');
select is((select count(*) from public.demand), 1::bigint, 'admin sees all demand');
select is(
  (select count(*) from storage.objects where bucket_id = 'resource-attachments'),
  1::bigint,
  'admin sees all attachments'
);

select is(
  (select title from public.surplus where id = '10000000-0000-0000-0000-000000000001'),
  'Provider surplus updated',
  'cross-tenant update and delete did not change surplus'
);
select is(
  (select count(*) from public.match_resources('10000000-0000-0000-0000-000000000001'::uuid, null)),
  1::bigint,
  'admin can match from another tenant surplus'
);
update public.surplus
set status = 'reserved'
where id = '10000000-0000-0000-0000-000000000001';
select is(
  (select status from public.surplus where id = '10000000-0000-0000-0000-000000000001'),
  'reserved'::public.listing_status,
  'admin can update another tenant surplus'
);
update public.demand
set status = 'reserved'
where id = '20000000-0000-0000-0000-000000000001';
select is(
  (select status from public.demand where id = '20000000-0000-0000-0000-000000000001'),
  'reserved'::public.listing_status,
  'admin can update another tenant demand'
);
select is(
  (select count(*) from public.match_resources('10000000-0000-0000-0000-000000000001'::uuid, null)),
  0::bigint,
  'closed or reserved listings do not produce matches'
);
delete from storage.objects
where bucket_id = 'resource-attachments'
  and name = '00000000-0000-0000-0000-000000000001/receipt.txt';
select is(
  (select count(*) from storage.objects where bucket_id = 'resource-attachments'),
  0::bigint,
  'admin can delete another tenant attachment'
);

select * from finish();
rollback;
