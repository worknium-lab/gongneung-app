-- 공릉천교 앱 · 공지사항: 작업팀이 공지에 댓글을 달 수 있게 함
-- 홈 서버 Supabase 스튜디오 SQL Editor 에 전체를 붙여넣고 Run. 한 번만 실행하면 되고, 여러 번 실행해도 안전합니다.
-- admin.sql 이 먼저 실행돼 있어야 합니다. (새 admin.sql 에는 이 내용이 이미 들어 있습니다)
--
-- 바뀌는 것: 기록 쓰기 규칙 함수 하나. 작업팀이 자기 댓글(ncmt/<내 ID>_…)을 쓰고 지울 수 있게 됩니다.
--            공지 글(notice)은 지금처럼 본사 직원 · 현장관리자만 씁니다. 테이블 · 기록은 건드리지 않습니다.
-- 실행 전에는 작업팀 화면에 댓글 칸 대신 안내가 나오고, 실행하면 앱이 알아서(늦어도 몇 분 안에) 댓글 칸을 엽니다.

create or replace function public.gn_doc_write(p_col text, p_id text) returns boolean
language sql stable security definer set search_path = public as $$
  select case public.gn_my_role()
    when 'hq' then true when 'site' then true
    when 'crew' then p_col in ('reports', 'photos', 'photoimg') or (p_col = 'config' and p_id = 'site')
                     or (p_col = 'users' and p_id = auth.uid()::text)
                     or (p_col = 'ncmt' and starts_with(p_id, auth.uid()::text || '_'))
    else false end
$$;
revoke all on function public.gn_doc_write(text, text) from public, anon;
grant execute on function public.gn_doc_write(text, text) to authenticated;

-- 확인: t 가 나오면 됩니다
select pg_get_functiondef('public.gn_doc_write(text, text)'::regprocedure) like '%ncmt%' as ok;
