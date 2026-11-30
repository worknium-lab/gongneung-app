-- 공릉천교 앱 · 앱 안에서 사용자 관리 (시스템 관리자가 아이디 · 권한을 직접 부여)
-- 홈 서버 Supabase 스튜디오 SQL Editor 에 전체를 붙여넣고 Run. 한 번만 실행하면 되고, 여러 번 실행해도 안전합니다.
-- setup.sql (docs · gn_members · gn_allowed) 이 먼저 실행돼 있어야 합니다 (실서버는 이미 되어 있음).
--
-- 이 파일을 실행하면
--  · 사용 허용 목록(gn_members)에 「권한」 칸이 생깁니다: admin(관리자) · edit(입력) · view(보기만)
--      관리자: 모든 기록 읽기 · 쓰기 + 앱의 「사용자 관리」 화면
--      입력  : 모든 기록 읽기 · 쓰기 (지금까지의 모든 사용자와 같음)
--      보기만: 읽기 · 내려받기만. 기록 · 사진 · 파일 저장은 서버가 거절 (자기 표시 이름만 저장 가능)
--  · worknium@gmail.com 은 관리자가 되고, 이미 목록에 있던 사람은 「입력」 그대로입니다.
--  · 관리자는 앱 → 동기화 단추 → 「사용자 관리」에서 사람 추가(새 로그인 계정 만들기 포함) · 권한 바꾸기 ·
--    비밀번호 다시 정하기 · 클라우드 공유 · 권한 빼기를 합니다. 더 이상 스튜디오나 SQL 이 필요 없습니다.
--  · 로그인 계정(auth.users)은 그룹웨어 · 호비스와 같이 쓰므로, 권한을 빼도 계정 자체는 지우지 않습니다.
--    이미 다른 앱에서 쓰는 계정은 비밀번호를 그대로 두고 권한만 줍니다.

-- 1) 권한 칸
alter table public.gn_members add column if not exists role text not null default 'edit';
do $$ begin
  alter table public.gn_members add constraint gn_members_role_chk check (role in ('admin', 'edit', 'view'));
exception when duplicate_object then null; end $$;
alter table public.gn_members add column if not exists added_by text;

insert into public.gn_members (email, name, role) values ('worknium@gmail.com', '대표', 'admin')
on conflict (email) do update set role = 'admin';

-- 2) 권한 확인 함수
create or replace function public.gn_my_role() returns text
language sql stable security definer set search_path = public as $$
  select role from public.gn_members where email = lower(coalesce(auth.jwt() ->> 'email', ''))
$$;
create or replace function public.gn_can_write() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.gn_my_role() in ('admin', 'edit'), false)
$$;
create or replace function public.gn_is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.gn_my_role() = 'admin', false)
$$;
revoke all on function public.gn_my_role(), public.gn_can_write(), public.gn_is_admin() from public, anon;
grant execute on function public.gn_my_role(), public.gn_can_write(), public.gn_is_admin() to authenticated;

-- 3) 기록(docs): 목록에 있으면 읽기, 입력 · 관리자만 쓰기 (보기만 계정도 자기 이름 users/<내 ID> 는 저장 가능)
drop policy if exists docs_insert on public.docs;
drop policy if exists docs_update on public.docs;
create policy docs_insert on public.docs for insert to authenticated
  with check (public.gn_can_write() or (public.gn_allowed() and col = 'users' and id = auth.uid()::text));
create policy docs_update on public.docs for update to authenticated
  using (public.gn_allowed())
  with check (public.gn_can_write() or (public.gn_allowed() and col = 'users' and id = auth.uid()::text));

-- 4) 파일(photos · files 버킷): 목록에 있으면 보기, 입력 · 관리자만 올리기 · 바꾸기 · 지우기
drop policy if exists gn_insert on storage.objects;
drop policy if exists gn_update on storage.objects;
drop policy if exists gn_delete on storage.objects;
create policy gn_insert on storage.objects for insert to authenticated
  with check (bucket_id in ('photos', 'files') and public.gn_can_write());
create policy gn_update on storage.objects for update to authenticated
  using (bucket_id in ('photos', 'files') and public.gn_can_write())
  with check (bucket_id in ('photos', 'files') and public.gn_can_write());
create policy gn_delete on storage.objects for delete to authenticated
  using (bucket_id in ('photos', 'files') and public.gn_can_write());

-- 5) 클라우드 탭에 열어 줄 현장 폴더 (니움클라우드 admin 의 '01 공릉천교 내진보강공사')
create or replace function public.gn_site_folder() returns uuid
language plpgsql stable security definer set search_path = '' as $$
declare v uuid;
begin
  if to_regclass('groupware.cloud_grants') is null then return null; end if;
  execute $q$
    select i.id from groupware.cloud_items i
    where i.name = '01 공릉천교 내진보강공사' and i.parent_id is null and i.trashed_at is null
      and i.owner = (select id from groupware.profiles where login_id = 'admin')
    limit 1 $q$ into v;
  return v;
end $$;
revoke all on function public.gn_site_folder() from public, anon, authenticated;

-- 6) 관리자 화면용 함수 (관리자만 실행됨, 아니면 오류)
create or replace function public.gn_admin_guard() returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.gn_is_admin() then
    raise exception '관리자만 할 수 있습니다' using errcode = '42501';
  end if;
end $$;
revoke all on function public.gn_admin_guard() from public, anon, authenticated;

-- 목록: 허용 목록 사람 + 클라우드 공유 상태 + 마지막 로그인
create or replace function public.gn_admin_list()
returns table (email text, name text, role text, cloud text, has_account boolean,
               last_sign_in timestamptz, added_at timestamptz, added_by text)
language plpgsql stable security definer set search_path = public as $$
declare v_folder uuid := public.gn_site_folder();
begin
  perform public.gn_admin_guard();
  return query
  select m.email, m.name, m.role,
         case when v_folder is null or u.id is null then 'none'
              else coalesce((select case when g.can_write then 'write' else 'read' end
                             from groupware.cloud_grants g where g.folder_id = v_folder and g.user_id = u.id), 'none') end,
         u.id is not null, u.last_sign_in_at, m.added_at, m.added_by
  from public.gn_members m
  left join auth.users u on lower(u.email) = m.email
  order by case m.role when 'admin' then 0 when 'edit' then 1 else 2 end, m.added_at;
end $$;

-- 이메일로 로그인 계정이 이미 있는지 (추가 화면에서 비밀번호 칸을 보일지 정함)
create or replace function public.gn_admin_account(p_email text)
returns table (exists_account boolean, member boolean)
language plpgsql stable security definer set search_path = public as $$
begin
  perform public.gn_admin_guard();
  return query select
    exists (select 1 from auth.users where lower(email) = lower(trim(p_email))),
    exists (select 1 from public.gn_members where email = lower(trim(p_email)));
end $$;

-- 로그인 계정 만들기 (이메일 확인 없이 바로 사용)
create or replace function public.gn_create_account(p_email text, p_password text)
returns uuid language plpgsql volatile security definer set search_path = '' as $$
declare v_id uuid := gen_random_uuid(); v_now timestamptz := now();
begin
  insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
                          raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
                          confirmation_token, recovery_token, email_change, email_change_token_new)
  values ('00000000-0000-0000-0000-000000000000', v_id, 'authenticated', 'authenticated', p_email,
          extensions.crypt(p_password, extensions.gen_salt('bf')), v_now,
          '{"provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, v_now, v_now, '', '', '', '');
  if exists (select 1 from information_schema.columns
             where table_schema = 'auth' and table_name = 'identities' and column_name = 'provider_id') then
    execute 'insert into auth.identities (id, provider_id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
             values (gen_random_uuid(), $1::text, $1, $2, ''email'', $3, $3, $3)'
      using v_id, jsonb_build_object('sub', v_id::text, 'email', p_email, 'email_verified', true), v_now;
  else
    execute 'insert into auth.identities (id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
             values ($1::text, $1, $2, ''email'', $3, $3, $3)'
      using v_id, jsonb_build_object('sub', v_id::text, 'email', p_email), v_now;
  end if;
  return v_id;
end $$;
revoke all on function public.gn_create_account(text, text) from public, anon, authenticated;

-- 사람 넣기 · 바꾸기: 계정이 없으면 p_password 로 새로 만들고, 있으면 비밀번호는 건드리지 않음
--   p_cloud: 'none' 공유 안 함 · 'read' 보기만 · 'write' 보기 · 올리기 · 새 폴더
create or replace function public.gn_admin_save(p_email text, p_name text, p_role text,
                                                p_cloud text default 'none', p_password text default null)
returns text language plpgsql volatile security definer set search_path = public as $$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_me text := lower(coalesce(auth.jwt() ->> 'email', ''));
  v_uid uuid; v_folder uuid; v_new boolean := false;
begin
  perform public.gn_admin_guard();
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception '이메일 형식이 맞지 않습니다'; end if;
  if p_role not in ('admin', 'edit', 'view') then raise exception '권한 값이 맞지 않습니다'; end if;
  if coalesce(p_cloud, 'none') not in ('none', 'read', 'write') then raise exception '클라우드 값이 맞지 않습니다'; end if;
  if v_email = v_me and p_role <> 'admin' then raise exception '내 관리자 권한은 내가 뺄 수 없습니다'; end if;

  select id into v_uid from auth.users where lower(email) = v_email;
  if v_uid is null then
    if coalesce(length(p_password), 0) < 6 then raise exception '새 계정입니다. 비밀번호를 6자 이상 정해 주세요'; end if;
    v_uid := public.gn_create_account(v_email, p_password);
    v_new := true;
  end if;

  insert into public.gn_members (email, name, role, added_by)
  values (v_email, nullif(trim(coalesce(p_name, '')), ''), p_role, v_me)
  on conflict (email) do update set name = excluded.name, role = excluded.role;

  v_folder := public.gn_site_folder();
  if v_folder is not null then
    if coalesce(p_cloud, 'none') = 'none' then
      delete from groupware.cloud_grants where folder_id = v_folder and user_id = v_uid;
    else
      insert into groupware.cloud_grants (folder_id, user_id, can_write)
      values (v_folder, v_uid, p_cloud = 'write')
      on conflict (folder_id, user_id) do update set can_write = excluded.can_write;
    end if;
  end if;
  return case when v_new then 'created' else 'updated' end;
end $$;

-- 비밀번호 다시 정하기 (이 앱 허용 목록에 있는 사람만. 그룹웨어 · 호비스도 같은 비밀번호로 바뀜)
create or replace function public.gn_admin_password(p_email text, p_password text)
returns void language plpgsql volatile security definer set search_path = public as $$
declare v_email text := lower(trim(coalesce(p_email, '')));
begin
  perform public.gn_admin_guard();
  if not exists (select 1 from public.gn_members where email = v_email) then raise exception '목록에 없는 사람입니다'; end if;
  if coalesce(length(p_password), 0) < 6 then raise exception '비밀번호는 6자 이상이어야 합니다'; end if;
  update auth.users set encrypted_password = extensions.crypt(p_password, extensions.gen_salt('bf')), updated_at = now()
  where lower(email) = v_email;
end $$;

-- 권한 빼기 (로그인 계정은 남김 — 다른 앱에서 쓸 수 있음)
create or replace function public.gn_admin_remove(p_email text)
returns void language plpgsql volatile security definer set search_path = public as $$
declare v_email text := lower(trim(coalesce(p_email, ''))); v_folder uuid := public.gn_site_folder();
begin
  perform public.gn_admin_guard();
  if v_email = lower(coalesce(auth.jwt() ->> 'email', '')) then raise exception '나 자신은 뺄 수 없습니다'; end if;
  delete from public.gn_members where email = v_email;
  if v_folder is not null then
    delete from groupware.cloud_grants where folder_id = v_folder
      and user_id in (select id from auth.users where lower(email) = v_email);
  end if;
end $$;

revoke all on function public.gn_admin_list(), public.gn_admin_account(text),
  public.gn_admin_save(text, text, text, text, text), public.gn_admin_password(text, text),
  public.gn_admin_remove(text) from public, anon;
grant execute on function public.gn_admin_list(), public.gn_admin_account(text),
  public.gn_admin_save(text, text, text, text, text), public.gn_admin_password(text, text),
  public.gn_admin_remove(text) to authenticated;

notify pgrst, 'reload schema';

-- 확인: worknium@gmail.com 이 admin 으로 나오면 됩니다
select email, name, role, added_at from public.gn_members order by added_at;
