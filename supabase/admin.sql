-- 공릉천교 앱 · 앱 안에서 사용자 관리 (본사 직원이 아이디 · 권한을 직접 부여)
-- 홈 서버 Supabase 스튜디오 SQL Editor 에 전체를 붙여넣고 Run. 한 번만 실행하면 되고, 여러 번 실행해도 안전합니다.
-- setup.sql (docs · gn_members · gn_allowed) 이 먼저 실행돼 있어야 합니다 (실서버는 이미 되어 있음).
--
-- 권한 3가지 (gn_members.role)
--   hq   본사 직원  : 모든 기능 + 앱의 「사용자 관리」(계정 만들기 · 권한 부여)
--   site 현장관리자 : 모든 기능 (계정 부여만 빼고)
--   crew 작업팀     : 공지 보기 · 댓글(자기 것만 고치고 지움) · 작업일보 · TBM 쓰기 · 현장사진 보기(기존 사진 전부) · 올리기 · 도면 보기
--                     (홈 · 공정률 · 보고서 · 제출서류 · 기성 · 준공 · 클라우드 탭은 앱에서 숨기고,
--                      제출서류 · 기성 · 준공 기록과 files 버킷은 서버에서도 막음. 도면 메모 · 올리기도 서버가 거절)
--  · worknium@gmail.com 은 본사 직원이 되고, 이미 목록에 있던 사람은 현장관리자로 이어집니다.
--    (이 파일의 예전 판을 실행했던 서버면 admin → 본사 직원, edit → 현장관리자, view → 작업팀 으로 바뀝니다)
--  · 본사 직원은 앱 → 동기화 단추 → 「사용자 관리」에서 사람 추가(새 로그인 계정 만들기 포함) · 권한 바꾸기 ·
--    비밀번호 다시 정하기 · 클라우드 공유 · 권한 빼기를 합니다. 스튜디오나 SQL 이 필요 없습니다.
--  · 로그인 계정(auth.users)은 그룹웨어 · 호비스와 같이 쓰므로, 권한을 빼도 계정 자체는 지우지 않습니다.
--    이미 다른 앱에서 쓰는 계정은 비밀번호를 그대로 두고 권한만 줍니다.

-- 1) 권한 칸
alter table public.gn_members add column if not exists role text;
alter table public.gn_members add column if not exists added_by text;
alter table public.gn_members drop constraint if exists gn_members_role_chk;
update public.gn_members set role = case role when 'admin' then 'hq' when 'edit' then 'site' when 'view' then 'crew'
                                              when 'hq' then 'hq' when 'crew' then 'crew' else 'site' end;
alter table public.gn_members alter column role set default 'site';
alter table public.gn_members alter column role set not null;
alter table public.gn_members add constraint gn_members_role_chk check (role in ('hq', 'site', 'crew'));

insert into public.gn_members (email, name, role) values ('worknium@gmail.com', '대표', 'hq')
on conflict (email) do update set role = 'hq';

-- 2) 권한 확인 함수
create or replace function public.gn_my_role() returns text
language sql stable security definer set search_path = public as $$
  select role from public.gn_members where email = lower(coalesce(auth.jwt() ->> 'email', ''))
$$;
create or replace function public.gn_can_write() returns boolean      -- 모든 기록 쓰기 (본사 · 현장관리자)
language sql stable security definer set search_path = public as $$
  select coalesce(public.gn_my_role() in ('hq', 'site'), false)
$$;
create or replace function public.gn_is_admin() returns boolean       -- 계정 부여 (본사 직원)
language sql stable security definer set search_path = public as $$
  select coalesce(public.gn_my_role() = 'hq', false)
$$;
-- 기록 읽기: 목록에 있으면 모두, 작업팀은 제출서류 · 기성 · 준공 기록 제외
create or replace function public.gn_doc_read(p_col text, p_id text) returns boolean
language sql stable security definer set search_path = public as $$
  select case public.gn_my_role()
    when 'hq' then true when 'site' then true
    when 'crew' then p_col not in ('subm', 'gisung', 'gisungr', 'jungong') and not (p_col = 'config' and p_id = 'jungong')
    else false end
$$;
-- 기록 쓰기: 본사 · 현장관리자는 모두, 작업팀은 작업일보(reports + 일보 저장 때 같이 저장되는 현장 정보 config/site)
--           · 현장사진(photos, photoimg) · 자기 공지 댓글(ncmt/<내 ID>_…)만. 누구든 자기 표시 이름(users/<내 ID>)은 저장 가능
create or replace function public.gn_doc_write(p_col text, p_id text) returns boolean
language sql stable security definer set search_path = public as $$
  select case public.gn_my_role()
    when 'hq' then true when 'site' then true
    when 'crew' then p_col in ('reports', 'photos', 'photoimg') or (p_col = 'config' and p_id = 'site')
                     or (p_col = 'users' and p_id = auth.uid()::text)
                     or (p_col = 'ncmt' and starts_with(p_id, auth.uid()::text || '_'))
    else false end
$$;
revoke all on function public.gn_my_role(), public.gn_can_write(), public.gn_is_admin(),
  public.gn_doc_read(text, text), public.gn_doc_write(text, text) from public, anon;
grant execute on function public.gn_my_role(), public.gn_can_write(), public.gn_is_admin(),
  public.gn_doc_read(text, text), public.gn_doc_write(text, text) to authenticated;

-- 3) 기록(docs)
drop policy if exists docs_read   on public.docs;
drop policy if exists docs_insert on public.docs;
drop policy if exists docs_update on public.docs;
create policy docs_read   on public.docs for select to authenticated using (public.gn_doc_read(col, id));
create policy docs_insert on public.docs for insert to authenticated with check (public.gn_doc_write(col, id));
create policy docs_update on public.docs for update to authenticated
  using (public.gn_doc_read(col, id)) with check (public.gn_doc_write(col, id));

-- 4) 파일: photos 버킷(현장사진 · 도면 그림)은 목록에 있으면 보기 · 올리기 (작업팀 사진 올리기 포함)
--          files 버킷(제출서류 · 기성 · 준공 첨부)은 본사 · 현장관리자만
drop policy if exists gn_select on storage.objects;
drop policy if exists gn_insert on storage.objects;
drop policy if exists gn_update on storage.objects;
drop policy if exists gn_delete on storage.objects;
create policy gn_select on storage.objects for select to authenticated using (
  (bucket_id = 'photos' and public.gn_allowed()) or (bucket_id = 'files' and public.gn_can_write()));
create policy gn_insert on storage.objects for insert to authenticated with check (
  (bucket_id = 'photos' and public.gn_allowed()) or (bucket_id = 'files' and public.gn_can_write()));
create policy gn_update on storage.objects for update to authenticated
  using ((bucket_id = 'photos' and public.gn_allowed()) or (bucket_id = 'files' and public.gn_can_write()))
  with check ((bucket_id = 'photos' and public.gn_allowed()) or (bucket_id = 'files' and public.gn_can_write()));
create policy gn_delete on storage.objects for delete to authenticated using (
  (bucket_id = 'photos' and public.gn_allowed()) or (bucket_id = 'files' and public.gn_can_write()));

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

-- 6) 사용자 관리 화면용 함수 (본사 직원만 실행됨, 아니면 오류)
create or replace function public.gn_admin_guard() returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.gn_is_admin() then
    raise exception '본사 직원만 할 수 있습니다' using errcode = '42501';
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
  order by case m.role when 'hq' then 0 when 'site' then 1 else 2 end, m.added_at;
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
  if p_role not in ('hq', 'site', 'crew') then raise exception '권한 값이 맞지 않습니다'; end if;
  if coalesce(p_cloud, 'none') not in ('none', 'read', 'write') then raise exception '클라우드 값이 맞지 않습니다'; end if;
  if v_email = v_me and p_role <> 'hq' then raise exception '내 본사 직원 권한은 내가 뺄 수 없습니다'; end if;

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

-- 확인: worknium@gmail.com 이 hq(본사 직원)로 나오면 됩니다
select email, name, role, added_at from public.gn_members order by added_at;
