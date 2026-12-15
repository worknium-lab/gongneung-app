-- 공릉천교 현장 앱 전용 DB 의 표 · 함수 · 권한 (빈 DB 에 한 번 실행 — server/up.sh 가 알아서 함)
--   public    : docs(기록) · gn_members(사용 허용 목록) · gn_* 함수
--   groupware : 클라우드 탭의 폴더 · 파일 목록 (앱과 변환기가 쓰는 이름이라 그대로 둠. 그룹웨어 DB 와는 관계없음)
--   cloud_items.owner 는 폴더를 옮겨 올 때의 보관함 번호일 뿐, 로그인 계정이 아님
set client_min_messages = warning;
set check_function_bodies = off;
create schema if not exists groupware authorization postgres;
grant usage on schema groupware to anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION groupware.cloud_can_upload_to(p_owner text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select exists (select 1 from groupware.cloud_grants g join groupware.cloud_items i on i.id = g.folder_id
                 where g.user_id = auth.uid() and g.can_write and i.trashed_at is null and i.owner::text = p_owner)
$function$
;
alter function groupware.cloud_can_upload_to(text) owner to postgres;
revoke all on function groupware.cloud_can_upload_to(text) from public, anon, authenticated, service_role;
grant execute on function groupware.cloud_can_upload_to(text) to authenticated;
grant execute on function groupware.cloud_can_upload_to(text) to service_role;

CREATE OR REPLACE FUNCTION groupware.cloud_grant_owner(p_folder uuid)
 RETURNS uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select i.owner from groupware.cloud_items i
  where i.id = p_folder and i.is_folder and groupware.cloud_granted(p_folder, true)
$function$
;
alter function groupware.cloud_grant_owner(uuid) owner to postgres;
revoke all on function groupware.cloud_grant_owner(uuid) from public, anon, authenticated, service_role;
grant execute on function groupware.cloud_grant_owner(uuid) to authenticated;
grant execute on function groupware.cloud_grant_owner(uuid) to service_role;

CREATE OR REPLACE FUNCTION groupware.cloud_granted(p_item uuid, p_write boolean)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  with recursive up as (
    select id, parent_id, trashed_at from groupware.cloud_items where id = p_item
    union all
    select c.id, c.parent_id, c.trashed_at from groupware.cloud_items c join up on c.id = up.parent_id
  )
  select not exists (select 1 from up where trashed_at is not null)
     and exists (select 1 from up join groupware.cloud_grants g on g.folder_id = up.id
                 where g.user_id = auth.uid() and (g.can_write or not p_write))
$function$
;
alter function groupware.cloud_granted(uuid,boolean) owner to postgres;
revoke all on function groupware.cloud_granted(uuid,boolean) from public, anon, authenticated, service_role;
grant execute on function groupware.cloud_granted(uuid,boolean) to authenticated;
grant execute on function groupware.cloud_granted(uuid,boolean) to service_role;

CREATE OR REPLACE FUNCTION groupware.cloud_no_cycle()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
begin
  if new.parent_id is not null and exists (
    with recursive up as (
      select id, parent_id from groupware.cloud_items where id = new.parent_id
      union all
      select c.id, c.parent_id from groupware.cloud_items c join up on c.id = up.parent_id
    ) select 1 from up where id = new.id
  ) then raise exception '폴더를 자기 안으로 옮길 수 없어요'; end if;
  return new;
end $function$
;
alter function groupware.cloud_no_cycle() owner to postgres;
revoke all on function groupware.cloud_no_cycle() from public, anon, authenticated, service_role;
grant execute on function groupware.cloud_no_cycle() to public;
grant execute on function groupware.cloud_no_cycle() to authenticated;
grant execute on function groupware.cloud_no_cycle() to service_role;

CREATE OR REPLACE FUNCTION groupware.cloud_obj_granted(p_name text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select case when split_part(p_name, '/', 2) ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    then exists (select 1 from groupware.cloud_items i
                 where i.id = split_part(p_name, '/', 2)::uuid and i.owner::text = split_part(p_name, '/', 1)
                   and not i.is_folder and groupware.cloud_granted(i.id, false))
    else false end
$function$
;
alter function groupware.cloud_obj_granted(text) owner to postgres;
revoke all on function groupware.cloud_obj_granted(text) from public, anon, authenticated, service_role;
grant execute on function groupware.cloud_obj_granted(text) to authenticated;
grant execute on function groupware.cloud_obj_granted(text) to service_role;

CREATE OR REPLACE FUNCTION groupware.cloud_quota_check()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_root uuid; v_quota bigint; v_used bigint; v_add bigint;
begin
  if tg_op = 'UPDATE' and new.parent_id is not distinct from old.parent_id and new.size <= old.size then return new; end if;
  if new.parent_id is null then return new; end if;
  v_root := groupware.cloud_quota_root(new.parent_id);
  if v_root is null then return new; end if;
  select quota_bytes into v_quota from groupware.cloud_quotas where folder_id = v_root;
  v_add := case when new.is_folder then (case when tg_op = 'UPDATE' then groupware.cloud_subtree_size(new.id) else 0 end) else new.size end;
  if v_add = 0 then return new; end if;
  v_used := groupware.cloud_subtree_size(v_root, case when tg_op = 'UPDATE' then new.id else null end);
  if v_used + v_add > v_quota then
    raise exception '클라우드 용량 한도를 넘어요 (한도 %, 사용 중 %, 넣으려는 크기 %)',
      pg_size_pretty(v_quota), pg_size_pretty(v_used), pg_size_pretty(v_add) using errcode = '53100';
  end if;
  return new;
end $function$
;
alter function groupware.cloud_quota_check() owner to postgres;
revoke all on function groupware.cloud_quota_check() from public, anon, authenticated, service_role;
grant execute on function groupware.cloud_quota_check() to service_role;

CREATE OR REPLACE FUNCTION groupware.cloud_quota_info(p_folder uuid)
 RETURNS TABLE(folder_id uuid, quota_bytes bigint, used_bytes bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select q.folder_id, q.quota_bytes, groupware.cloud_subtree_size(q.folder_id)
  from groupware.cloud_quotas q
  where q.folder_id = groupware.cloud_quota_root(p_folder)
    and (exists (select 1 from groupware.cloud_items i where i.id = p_folder and i.owner = auth.uid())
         or groupware.cloud_granted(p_folder, false))
$function$
;
alter function groupware.cloud_quota_info(uuid) owner to postgres;
revoke all on function groupware.cloud_quota_info(uuid) from public, anon, authenticated, service_role;
grant execute on function groupware.cloud_quota_info(uuid) to authenticated;
grant execute on function groupware.cloud_quota_info(uuid) to service_role;

CREATE OR REPLACE FUNCTION groupware.cloud_quota_root(p_item uuid)
 RETURNS uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  with recursive up as (
    select id, parent_id, 0 as depth from groupware.cloud_items where id = p_item
    union all
    select c.id, c.parent_id, up.depth + 1 from groupware.cloud_items c join up on c.id = up.parent_id
  )
  select up.id from up join groupware.cloud_quotas q on q.folder_id = up.id order by up.depth limit 1
$function$
;
alter function groupware.cloud_quota_root(uuid) owner to postgres;
revoke all on function groupware.cloud_quota_root(uuid) from public, anon, authenticated, service_role;
grant execute on function groupware.cloud_quota_root(uuid) to service_role;

CREATE OR REPLACE FUNCTION groupware.cloud_set_uploader()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if tg_op = 'INSERT' then new.uploaded_by := coalesce(auth.uid(), new.uploaded_by, new.owner);
  else new.uploaded_by := old.uploaded_by; end if;
  return new;
end $function$
;
alter function groupware.cloud_set_uploader() owner to postgres;
revoke all on function groupware.cloud_set_uploader() from public, anon, authenticated, service_role;
grant execute on function groupware.cloud_set_uploader() to public;
grant execute on function groupware.cloud_set_uploader() to authenticated;
grant execute on function groupware.cloud_set_uploader() to service_role;

CREATE OR REPLACE FUNCTION groupware.cloud_subtree_size(p_folder uuid, p_except uuid DEFAULT NULL::uuid)
 RETURNS bigint
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  with recursive t as (
    select id, size, is_folder from groupware.cloud_items where id = p_folder
    union all
    select c.id, c.size, c.is_folder from groupware.cloud_items c join t on c.parent_id = t.id
    where p_except is null or c.id <> p_except
  )
  select coalesce(sum(size) filter (where not is_folder), 0)::bigint from t
$function$
;
alter function groupware.cloud_subtree_size(uuid,uuid) owner to postgres;
revoke all on function groupware.cloud_subtree_size(uuid,uuid) from public, anon, authenticated, service_role;
grant execute on function groupware.cloud_subtree_size(uuid,uuid) to service_role;

CREATE OR REPLACE FUNCTION public.docs_touch()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  new.rev := nextval('public.docs_rev_seq');
  new.updated_at := now();
  new.updated_by := auth.uid();
  return new;
end $function$
;
alter function docs_touch() owner to postgres;
revoke all on function docs_touch() from public, anon, authenticated, service_role;
grant execute on function docs_touch() to public;
grant execute on function docs_touch() to anon;
grant execute on function docs_touch() to authenticated;
grant execute on function docs_touch() to service_role;

CREATE OR REPLACE FUNCTION public.gn_admin_account(p_email text)
 RETURNS TABLE(exists_account boolean, member boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  perform public.gn_admin_guard();
  return query select
    exists (select 1 from auth.users where lower(email) = lower(trim(p_email))),
    exists (select 1 from public.gn_members where email = lower(trim(p_email)));
end $function$
;
alter function gn_admin_account(text) owner to postgres;
revoke all on function gn_admin_account(text) from public, anon, authenticated, service_role;
grant execute on function gn_admin_account(text) to authenticated;
grant execute on function gn_admin_account(text) to service_role;

CREATE OR REPLACE FUNCTION public.gn_admin_guard()
 RETURNS void
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if not public.gn_is_admin() then
    raise exception '본사 직원만 할 수 있습니다' using errcode = '42501';
  end if;
end $function$
;
alter function gn_admin_guard() owner to postgres;
revoke all on function gn_admin_guard() from public, anon, authenticated, service_role;
grant execute on function gn_admin_guard() to service_role;

CREATE OR REPLACE FUNCTION public.gn_admin_list()
 RETURNS TABLE(email text, name text, role text, cloud text, has_account boolean, last_sign_in timestamp with time zone, added_at timestamp with time zone, added_by text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
end $function$
;
alter function gn_admin_list() owner to postgres;
revoke all on function gn_admin_list() from public, anon, authenticated, service_role;
grant execute on function gn_admin_list() to authenticated;
grant execute on function gn_admin_list() to service_role;

CREATE OR REPLACE FUNCTION public.gn_admin_password(p_email text, p_password text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_email text := lower(trim(coalesce(p_email, '')));
begin
  perform public.gn_admin_guard();
  if not exists (select 1 from public.gn_members where email = v_email) then raise exception '목록에 없는 사람입니다'; end if;
  if coalesce(length(p_password), 0) < 6 then raise exception '비밀번호는 6자 이상이어야 합니다'; end if;
  update auth.users set encrypted_password = extensions.crypt(p_password, extensions.gen_salt('bf')), updated_at = now()
  where lower(email) = v_email;
end $function$
;
alter function gn_admin_password(text,text) owner to postgres;
revoke all on function gn_admin_password(text,text) from public, anon, authenticated, service_role;
grant execute on function gn_admin_password(text,text) to authenticated;
grant execute on function gn_admin_password(text,text) to service_role;

CREATE OR REPLACE FUNCTION public.gn_admin_remove(p_email text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_email text := lower(trim(coalesce(p_email, ''))); v_folder uuid := public.gn_site_folder();
begin
  perform public.gn_admin_guard();
  if v_email = lower(coalesce(auth.jwt() ->> 'email', '')) then raise exception '나 자신은 뺄 수 없습니다'; end if;
  delete from public.gn_members where email = v_email;
  if v_folder is not null then
    delete from groupware.cloud_grants where folder_id = v_folder
      and user_id in (select id from auth.users where lower(email) = v_email);
  end if;
end $function$
;
alter function gn_admin_remove(text) owner to postgres;
revoke all on function gn_admin_remove(text) from public, anon, authenticated, service_role;
grant execute on function gn_admin_remove(text) to authenticated;
grant execute on function gn_admin_remove(text) to service_role;

CREATE OR REPLACE FUNCTION public.gn_admin_save(p_email text, p_name text, p_role text, p_cloud text DEFAULT 'none'::text, p_password text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
end $function$
;
alter function gn_admin_save(text,text,text,text,text) owner to postgres;
revoke all on function gn_admin_save(text,text,text,text,text) from public, anon, authenticated, service_role;
grant execute on function gn_admin_save(text,text,text,text,text) to authenticated;
grant execute on function gn_admin_save(text,text,text,text,text) to service_role;

CREATE OR REPLACE FUNCTION public.gn_allowed()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
    select exists (
      select 1 from public.gn_members
      where email = lower(coalesce(auth.jwt() ->> 'email', ''))
    )
  $function$
;
alter function gn_allowed() owner to postgres;
revoke all on function gn_allowed() from public, anon, authenticated, service_role;
grant execute on function gn_allowed() to anon;
grant execute on function gn_allowed() to authenticated;
grant execute on function gn_allowed() to service_role;

CREATE OR REPLACE FUNCTION public.gn_can_write()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select coalesce(public.gn_my_role() in ('hq', 'site'), false)
$function$
;
alter function gn_can_write() owner to postgres;
revoke all on function gn_can_write() from public, anon, authenticated, service_role;
grant execute on function gn_can_write() to authenticated;
grant execute on function gn_can_write() to service_role;

CREATE OR REPLACE FUNCTION public.gn_create_account(p_email text, p_password text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
end $function$
;
alter function gn_create_account(text,text) owner to postgres;
revoke all on function gn_create_account(text,text) from public, anon, authenticated, service_role;
grant execute on function gn_create_account(text,text) to service_role;

CREATE OR REPLACE FUNCTION public.gn_doc_read(p_col text, p_id text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select case public.gn_my_role()
    when 'hq' then true when 'site' then true
    when 'crew' then p_col not in ('subm', 'gisung', 'gisungr', 'jungong') and not (p_col = 'config' and p_id = 'jungong')
    else false end
$function$
;
alter function gn_doc_read(text,text) owner to postgres;
revoke all on function gn_doc_read(text,text) from public, anon, authenticated, service_role;
grant execute on function gn_doc_read(text,text) to authenticated;
grant execute on function gn_doc_read(text,text) to service_role;

CREATE OR REPLACE FUNCTION public.gn_doc_write(p_col text, p_id text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select case public.gn_my_role()
    when 'hq' then true when 'site' then true
    when 'crew' then p_col in ('reports', 'photos', 'photoimg') or (p_col = 'config' and p_id = 'site')
                     or (p_col = 'users' and p_id = auth.uid()::text)
                     or (p_col = 'ncmt' and starts_with(p_id, auth.uid()::text || '_'))
    else false end
$function$
;
alter function gn_doc_write(text,text) owner to postgres;
revoke all on function gn_doc_write(text,text) from public, anon, authenticated, service_role;
grant execute on function gn_doc_write(text,text) to authenticated;
grant execute on function gn_doc_write(text,text) to service_role;

CREATE OR REPLACE FUNCTION public.gn_is_admin()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select coalesce(public.gn_my_role() = 'hq', false)
$function$
;
alter function gn_is_admin() owner to postgres;
revoke all on function gn_is_admin() from public, anon, authenticated, service_role;
grant execute on function gn_is_admin() to authenticated;
grant execute on function gn_is_admin() to service_role;

CREATE OR REPLACE FUNCTION public.gn_my_role()
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select role from public.gn_members where email = lower(coalesce(auth.jwt() ->> 'email', ''))
$function$
;
alter function gn_my_role() owner to postgres;
revoke all on function gn_my_role() from public, anon, authenticated, service_role;
grant execute on function gn_my_role() to authenticated;
grant execute on function gn_my_role() to service_role;

CREATE OR REPLACE FUNCTION public.gn_site_folder()
 RETURNS uuid
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v uuid;
begin
  if to_regclass('groupware.cloud_grants') is null then return null; end if;
  execute $q$
    select i.id from groupware.cloud_items i
    where i.name = '01 공릉천교 내진보강공사' and i.parent_id is null and i.trashed_at is null
    limit 1 $q$ into v;
  return v;
end $function$
;
alter function gn_site_folder() owner to postgres;
revoke all on function gn_site_folder() from public, anon, authenticated, service_role;
grant execute on function gn_site_folder() to service_role;

CREATE TABLE groupware.cloud_grants (
    folder_id uuid NOT NULL,
    user_id uuid NOT NULL,
    can_write boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);
ALTER TABLE groupware.cloud_grants OWNER TO postgres;
CREATE TABLE groupware.cloud_items (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    owner uuid DEFAULT auth.uid() NOT NULL,
    parent_id uuid,
    name text NOT NULL,
    is_folder boolean DEFAULT false NOT NULL,
    size bigint DEFAULT 0 NOT NULL,
    mime text DEFAULT ''::text NOT NULL,
    trashed_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    uploaded_by uuid,
    CONSTRAINT cloud_items_name_check CHECK (((length(btrim(name)) >= 1) AND (length(btrim(name)) <= 255) AND (name !~ '[/\\]'::text)))
);
ALTER TABLE groupware.cloud_items OWNER TO postgres;
CREATE TABLE groupware.cloud_quotas (
    folder_id uuid NOT NULL,
    quota_bytes bigint NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT cloud_quotas_quota_bytes_check CHECK ((quota_bytes > 0))
);
ALTER TABLE groupware.cloud_quotas OWNER TO postgres;
CREATE TABLE public.docs (
    col text NOT NULL,
    id text NOT NULL,
    data jsonb,
    deleted boolean DEFAULT false NOT NULL,
    rev bigint DEFAULT 0 NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid
);
ALTER TABLE public.docs OWNER TO postgres;
CREATE SEQUENCE public.docs_rev_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;
ALTER SEQUENCE public.docs_rev_seq OWNER TO postgres;
CREATE TABLE public.gn_members (
    email text NOT NULL,
    name text,
    added_at timestamp with time zone DEFAULT now() NOT NULL,
    role text DEFAULT 'site'::text NOT NULL,
    added_by text,
    CONSTRAINT gn_members_role_chk CHECK ((role = ANY (ARRAY['hq'::text, 'site'::text, 'crew'::text])))
);
ALTER TABLE public.gn_members OWNER TO postgres;
ALTER TABLE ONLY groupware.cloud_grants
    ADD CONSTRAINT cloud_grants_pkey PRIMARY KEY (folder_id, user_id);
ALTER TABLE ONLY groupware.cloud_items
    ADD CONSTRAINT cloud_items_pkey PRIMARY KEY (id);
ALTER TABLE ONLY groupware.cloud_quotas
    ADD CONSTRAINT cloud_quotas_pkey PRIMARY KEY (folder_id);
ALTER TABLE ONLY public.docs
    ADD CONSTRAINT docs_pkey PRIMARY KEY (col, id);
ALTER TABLE ONLY public.gn_members
    ADD CONSTRAINT gn_members_pkey PRIMARY KEY (email);
CREATE INDEX cloud_grants_user ON groupware.cloud_grants USING btree (user_id);
CREATE INDEX cloud_items_parent ON groupware.cloud_items USING btree (owner, parent_id);
CREATE UNIQUE INDEX cloud_items_unique_name ON groupware.cloud_items USING btree (owner, COALESCE(parent_id, '00000000-0000-0000-0000-000000000000'::uuid), lower(name)) WHERE (trashed_at IS NULL);
CREATE INDEX docs_rev_idx ON public.docs USING btree (rev);
CREATE TRIGGER cloud_no_cycle BEFORE INSERT OR UPDATE OF parent_id ON groupware.cloud_items FOR EACH ROW EXECUTE FUNCTION groupware.cloud_no_cycle();
CREATE TRIGGER cloud_quota_check BEFORE INSERT OR UPDATE OF parent_id, size ON groupware.cloud_items FOR EACH ROW EXECUTE FUNCTION groupware.cloud_quota_check();
CREATE TRIGGER cloud_set_uploader BEFORE INSERT OR UPDATE ON groupware.cloud_items FOR EACH ROW EXECUTE FUNCTION groupware.cloud_set_uploader();
CREATE TRIGGER docs_touch BEFORE INSERT OR UPDATE ON public.docs FOR EACH ROW EXECUTE FUNCTION public.docs_touch();
ALTER TABLE ONLY groupware.cloud_grants
    ADD CONSTRAINT cloud_grants_folder_id_fkey FOREIGN KEY (folder_id) REFERENCES groupware.cloud_items(id) ON DELETE CASCADE;
ALTER TABLE ONLY groupware.cloud_grants
    ADD CONSTRAINT cloud_grants_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;
ALTER TABLE ONLY groupware.cloud_items
    ADD CONSTRAINT cloud_items_parent_id_fkey FOREIGN KEY (parent_id) REFERENCES groupware.cloud_items(id) ON DELETE CASCADE;
ALTER TABLE ONLY groupware.cloud_quotas
    ADD CONSTRAINT cloud_quotas_folder_id_fkey FOREIGN KEY (folder_id) REFERENCES groupware.cloud_items(id) ON DELETE CASCADE;
ALTER TABLE groupware.cloud_grants ENABLE ROW LEVEL SECURITY;
ALTER TABLE groupware.cloud_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE groupware.cloud_quotas ENABLE ROW LEVEL SECURITY;
CREATE POLICY "공유받은 클라우드 보기" ON groupware.cloud_items FOR SELECT TO authenticated USING (((owner <> auth.uid()) AND groupware.cloud_granted(id, false)));
CREATE POLICY "공유받은 클라우드에 넣기" ON groupware.cloud_items FOR INSERT TO authenticated WITH CHECK (((owner <> auth.uid()) AND (parent_id IS NOT NULL) AND (trashed_at IS NULL) AND (owner = groupware.cloud_grant_owner(parent_id))));
CREATE POLICY "내가 받은 공유" ON groupware.cloud_grants FOR SELECT TO authenticated USING ((user_id = auth.uid()));
ALTER TABLE public.docs ENABLE ROW LEVEL SECURITY;
CREATE POLICY docs_insert ON public.docs FOR INSERT TO authenticated WITH CHECK (public.gn_doc_write(col, id));
CREATE POLICY docs_read ON public.docs FOR SELECT TO authenticated USING (public.gn_doc_read(col, id));
CREATE POLICY docs_update ON public.docs FOR UPDATE TO authenticated USING (public.gn_doc_read(col, id)) WITH CHECK (public.gn_doc_write(col, id));
ALTER TABLE public.gn_members ENABLE ROW LEVEL SECURITY;
GRANT ALL ON TABLE groupware.cloud_grants TO authenticated;
GRANT ALL ON TABLE groupware.cloud_grants TO service_role;
GRANT ALL ON TABLE groupware.cloud_items TO authenticated;
GRANT ALL ON TABLE groupware.cloud_items TO service_role;
GRANT ALL ON TABLE groupware.cloud_quotas TO authenticated;
GRANT ALL ON TABLE groupware.cloud_quotas TO service_role;
GRANT ALL ON TABLE public.docs TO anon;
GRANT ALL ON TABLE public.docs TO authenticated;
GRANT ALL ON TABLE public.docs TO service_role;
GRANT ALL ON SEQUENCE public.docs_rev_seq TO anon;
GRANT ALL ON SEQUENCE public.docs_rev_seq TO authenticated;
GRANT ALL ON SEQUENCE public.docs_rev_seq TO service_role;
GRANT ALL ON TABLE public.gn_members TO anon;
GRANT ALL ON TABLE public.gn_members TO authenticated;
GRANT ALL ON TABLE public.gn_members TO service_role;

-- 저장소 버킷과 파일 권한
insert into storage.buckets (id, name, public, file_size_limit) values
  ('photos', 'photos', false, null), ('files', 'files', false, 52428800), ('cloud', 'cloud', false, null) on conflict (id) do nothing;
create policy gn_select on storage.objects for select to authenticated using (
  (bucket_id = 'photos' and public.gn_allowed()) or (bucket_id = 'files' and public.gn_can_write()));
create policy gn_insert on storage.objects for insert to authenticated with check (
  (bucket_id = 'photos' and public.gn_allowed()) or (bucket_id = 'files' and public.gn_can_write()));
create policy gn_update on storage.objects for update to authenticated
  using ((bucket_id = 'photos' and public.gn_allowed()) or (bucket_id = 'files' and public.gn_can_write()))
  with check ((bucket_id = 'photos' and public.gn_allowed()) or (bucket_id = 'files' and public.gn_can_write()));
create policy gn_delete on storage.objects for delete to authenticated using (
  (bucket_id = 'photos' and public.gn_allowed()) or (bucket_id = 'files' and public.gn_can_write()));
create policy "공유받은 클라우드 파일 보기" on storage.objects for select to authenticated
  using (bucket_id = 'cloud' and (storage.foldername(name))[1] <> auth.uid()::text
         and (owner_id = auth.uid()::text or groupware.cloud_obj_granted(name)));
create policy "공유받은 클라우드 파일 올리기" on storage.objects for insert to authenticated
  with check (bucket_id = 'cloud' and (storage.foldername(name))[1] <> auth.uid()::text
              and groupware.cloud_can_upload_to((storage.foldername(name))[1]));

-- 실시간 알림
do $$ begin if not exists (select 1 from pg_publication where pubname = 'supabase_realtime') then create publication supabase_realtime; end if; end $$;
alter publication supabase_realtime add table public.docs;

-- [클라우드 정리] 이름 바꾸기 · 지우기 · 되돌리기: 본사 직원이면서 이 폴더에 올리기 권한이 있는 사람만
--   지우면 휴지통 표시(trashed_at)만 함 → 파일은 남고 언제든 되돌릴 수 있음. 맨 위 현장 폴더 자체는 못 건드림
create or replace function groupware.cloud_manage_ok(p_id uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select public.gn_is_admin() and exists (select 1 from groupware.cloud_items i
    where i.id = p_id and i.parent_id is not null and groupware.cloud_granted(i.parent_id, true))
$$;
create or replace function groupware.cloud_rename(p_id uuid, p_name text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not groupware.cloud_manage_ok(p_id) then raise exception '이 항목을 바꿀 권한이 없습니다' using errcode = '42501'; end if;
  update groupware.cloud_items set name = btrim(p_name) where id = p_id and trashed_at is null;
  if not found then raise exception '이미 지운 항목입니다'; end if;
end $$;
create or replace function groupware.cloud_trash(p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not groupware.cloud_manage_ok(p_id) then raise exception '이 항목을 지울 권한이 없습니다' using errcode = '42501'; end if;
  update groupware.cloud_items set trashed_at = now() where id = p_id and trashed_at is null;
end $$;
-- 되돌리기: 원래 폴더로. 그 사이 같은 이름이 생겼으면 이름 뒤에 (되돌림) 을 붙임. 돌려주는 값 = 되돌린 이름
create or replace function groupware.cloud_restore(p_id uuid) returns text
language plpgsql security definer set search_path = '' as $$
declare v groupware.cloud_items; v_base text; v_ext text; v_name text; n int := 0;
begin
  if not groupware.cloud_manage_ok(p_id) then raise exception '이 항목을 되돌릴 권한이 없습니다' using errcode = '42501'; end if;
  select * into v from groupware.cloud_items where id = p_id and trashed_at is not null for update;
  if not found then raise exception '이미 되돌린 항목입니다'; end if;
  v_ext := case when v.is_folder then '' else coalesce(substring(v.name from '\.[^.]+$'), '') end;
  v_base := left(v.name, length(v.name) - length(v_ext)); v_name := v.name;
  while exists (select 1 from groupware.cloud_items c where c.owner = v.owner and c.parent_id = v.parent_id and c.trashed_at is null and lower(c.name) = lower(v_name)) loop
    n := n + 1; v_name := left(v_base, 220) || ' (되돌림' || case when n > 1 then ' ' || n else '' end || ')' || v_ext;
  end loop;
  update groupware.cloud_items set trashed_at = null, name = v_name where id = p_id;
  return v_name;
end $$;
create or replace function groupware.cloud_trash_list()
returns table (id uuid, name text, is_folder boolean, size bigint, trashed_at timestamptz, folder text)
language sql stable security definer set search_path = '' as $$
  select i.id, i.name, i.is_folder, case when i.is_folder then groupware.cloud_subtree_size(i.id) else i.size end, i.trashed_at, p.name
  from groupware.cloud_items i join groupware.cloud_items p on p.id = i.parent_id
  where i.trashed_at is not null and groupware.cloud_manage_ok(i.id) order by i.trashed_at desc limit 300
$$;
revoke all on function groupware.cloud_manage_ok(uuid), groupware.cloud_rename(uuid, text), groupware.cloud_trash(uuid),
  groupware.cloud_restore(uuid), groupware.cloud_trash_list() from public, anon, authenticated;
grant execute on function groupware.cloud_rename(uuid, text), groupware.cloud_trash(uuid),
  groupware.cloud_restore(uuid), groupware.cloud_trash_list() to authenticated;
notify pgrst, 'reload schema';
