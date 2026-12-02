begin;

-- Abort before changing an existing project-wide PostgREST hook or override.
do $$
begin
  if exists (
    select 1 from pg_db_role_setting s
    cross join lateral unnest(s.setconfig) as setting(value)
    where setting.value like 'pgrst.db_pre_request=%'
  ) then
    raise exception 'Existing PostgREST pre-request hook requires integration before V397.';
  end if;
  if exists (select 1 from storage.buckets where id = 'staff-board-files' and public) then
    raise exception 'staff-board-files must be private before V397.';
  end if;
end
$$;

create schema if not exists staff_device;
revoke all on schema staff_device from public;

create table staff_device.policies (
  user_id uuid primary key references public.pjt_profiles(id) on delete cascade,
  policy text not null default 'none'
    check (policy in ('none', 'pc', 'mobile', 'either', 'both'))
);

create table staff_device.registrations (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references staff_device.policies(user_id) on delete cascade,
  proof_hash text not null,
  kind text not null check (kind in ('pc', 'mobile')),
  label text not null,
  created_at timestamptz not null default now(),
  approved_at timestamptz,
  approved_by uuid references public.pjt_profiles(id) on delete set null,
  last_seen timestamptz,
  session_id uuid,
  unique (user_id, proof_hash)
);

create unique index staff_device_one_approved_per_kind on staff_device.registrations (user_id, kind) where approved_at is not null;

create index staff_device_registration_session
  on staff_device.registrations (user_id, session_id) where approved_at is not null;

create table staff_device.audit (
  created_at timestamptz not null default now(),
  actor_id uuid not null,
  user_id uuid not null,
  action text not null,
  registration_id uuid,
  policy text
);

revoke all on all tables in schema staff_device from public, anon, authenticated;

create function public.staff_device_access_v397() returns boolean
language sql stable security definer set search_path = ''
as $$
  select not exists (
    select 1 from staff_device.policies p
    where p.user_id = auth.uid() and p.policy <> 'none'
      and not exists (
        select 1 from staff_device.registrations r
        join auth.sessions s on s.id = r.session_id and s.user_id = r.user_id
        where r.user_id = p.user_id and r.approved_at is not null
          and r.session_id::text = auth.jwt()->>'session_id'
          and (s.not_after is null or s.not_after > now())
      )
  );
$$;

create function public.staff_device_entry_v397(p_proof text, p_kind text, p_label text, p_request boolean)
returns text language plpgsql security definer set search_path = ''
as $$
declare
  actor uuid := auth.uid();
  sid uuid;
  selected_policy text;
  device staff_device.registrations%rowtype;
  hashed text;
begin
  if actor is null or not exists (
    select 1 from public.pjt_profiles p
    where p.id = actor and p.approved and p.can_use_staff_portal
  ) then return 'denied'; end if;
  select policy into selected_policy from staff_device.policies where user_id = actor for update;
  if selected_policy is null or selected_policy = 'none' then return 'allowed'; end if;
  sid := (auth.jwt()->>'session_id')::uuid;
  if not exists (
    select 1 from auth.sessions s where s.id = sid and s.user_id = actor
      and (s.not_after is null or s.not_after > now())
  ) then return 'denied'; end if;
  if p_proof is not null and p_proof !~ '^[0-9a-f]{64}$' then return 'denied'; end if;
  hashed := encode(sha256(convert_to(p_proof, 'UTF8')), 'hex');
  select * into device from staff_device.registrations
    where user_id = actor and proof_hash = hashed;
  if device.approved_at is not null then
    update staff_device.registrations set session_id = null
      where user_id = actor and session_id = sid and id <> device.id;
    update staff_device.registrations set session_id = sid, last_seen = now()
      where id = device.id;
    return 'allowed';
  end if;
  if device.id is not null then return 'pending'; end if;
  if p_kind is null or p_kind not in ('pc', 'mobile')
     or (selected_policy in ('pc', 'mobile') and selected_policy <> p_kind) then
    return 'wrong_kind';
  end if;
  if p_request then
    if (select count(*) from staff_device.registrations where user_id = actor and approved_at is null) >= 10
      then return 'queue_full'; end if;
    insert into staff_device.registrations (user_id, proof_hash, kind, label)
      values (actor, hashed, p_kind, left(coalesce(nullif(trim(p_label), ''), p_kind), 120));
    return 'pending';
  end if;
  return 'unregistered';
end
$$;

create function public.staff_device_admin_v397(p_user uuid, p_action text default 'read',
    p_policy text default null, p_device uuid default null)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  actor uuid := auth.uid();
  selected_policy text;
  device staff_device.registrations%rowtype;
begin
  if actor is null or not public.staff_device_access_v397() or not exists (
    select 1 from public.pjt_profiles p where p.id = actor and p.role = 'admin'
      and p.approved and p.can_use_staff_portal and p.can_manage_staff_users
  ) then raise insufficient_privilege using message = '기기 관리는 사용자 관리 권한이 있는 관리자만 할 수 있습니다.'; end if;
  if not exists (select 1 from public.pjt_profiles where id = p_user)
    then raise exception '대상 직원을 찾을 수 없습니다.'; end if;
  if p_action <> 'read' then
    if actor = p_user then raise exception '내 계정의 기기는 다른 관리자가 변경해야 합니다.'; end if;
    insert into staff_device.policies (user_id) values (p_user) on conflict do nothing;
    select policy into selected_policy from staff_device.policies where user_id = p_user for update;
    if p_action = 'policy' then
      if p_policy is null or p_policy not in ('none', 'pc', 'mobile', 'either', 'both')
        then raise exception '유효하지 않은 접속 정책입니다.'; end if;
      if selected_policy <> p_policy then
        delete from staff_device.registrations where user_id = p_user;
        update staff_device.policies set policy = p_policy where user_id = p_user;
      end if;
    elsif p_action = 'revoke' then
      delete from staff_device.registrations where id = p_device and user_id = p_user;
      if not found then raise exception '기기 요청이 이미 처리되었습니다.'; end if;
    elsif p_action in ('approve', 'replace') then
      select * into device from staff_device.registrations
        where id = p_device and user_id = p_user and approved_at is null;
      if not found then raise exception '기기 요청이 이미 처리되었습니다.'; end if;
      if selected_policy = 'none'
        or (selected_policy in ('pc', 'mobile') and selected_policy <> device.kind)
        then raise exception '현재 접속 정책으로 승인할 수 없는 기기입니다.'; end if;
      if exists (
        select 1 from staff_device.registrations r where r.user_id = p_user
          and r.approved_at is not null and (selected_policy <> 'both' or r.kind = device.kind)
      ) then
        if p_action <> 'replace' then raise exception '기기 한도에 도달했습니다. 기기 교체를 선택해 주세요.'; end if;
        delete from staff_device.registrations r where r.user_id = p_user
          and r.approved_at is not null and (selected_policy <> 'both' or r.kind = device.kind);
      end if;
      update staff_device.registrations set approved_at = now(), approved_by = actor where id = device.id;
    else raise exception '지원하지 않는 작업입니다.';
    end if;
    insert into staff_device.audit (actor_id,user_id,action,registration_id,policy)
      values (actor,p_user,p_action,p_device,p_policy);
  end if;
  return jsonb_build_object(
    'policy', coalesce((select policy from staff_device.policies where user_id = p_user), 'none'),
    'devices', coalesce((
      select jsonb_agg(jsonb_build_object('id',id,'kind',kind,'label',label,
        'created_at',created_at,'approved_at',approved_at,'last_seen',last_seen)
        order by approved_at desc nulls last, created_at desc)
      from staff_device.registrations where user_id = p_user
    ), '[]'::jsonb)
  );
end
$$;

create function public.staff_device_pre_request_v397() returns void
language plpgsql security invoker set search_path = ''
as $$
begin
  if current_user <> 'authenticated' then return; end if;
  if current_setting('request.path',true) in (
    '/rpc/staff_device_entry_v397', '/rpc/staff_device_access_v397'
  ) then return; end if;
  if not public.staff_device_access_v397() then
    raise insufficient_privilege using message = 'STAFF_DEVICE_REQUIRED';
  end if;
end
$$;

revoke all on function public.staff_device_access_v397(), public.staff_device_pre_request_v397(),
  public.staff_device_entry_v397(text,text,text,boolean),
  public.staff_device_admin_v397(uuid,text,text,uuid) from public, anon, authenticated;
grant execute on function public.staff_device_pre_request_v397() to anon, authenticated, service_role;
grant execute on function public.staff_device_access_v397(),
  public.staff_device_entry_v397(text,text,text,boolean),
  public.staff_device_admin_v397(uuid,text,text,uuid) to authenticated;

create policy staff_device_board_v397 on storage.objects as restrictive for all to authenticated
  using (bucket_id <> 'staff-board-files' or (select public.staff_device_access_v397()))
  with check (bucket_id <> 'staff-board-files' or (select public.staff_device_access_v397()));

alter role authenticator set pgrst.db_pre_request = 'public.staff_device_pre_request_v397';
notify pgrst, 'reload config';
notify pgrst, 'reload schema';
commit;
