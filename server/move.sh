#!/usr/bin/env bash
# 공용 수파베이스의 공릉천교 자료를 전용 서버로 복사 (원본은 읽기만 함, 한 번 쓰는 도구)
#   bash server/move.sh files <원본 폴더> <전용 폴더>    파일만 미리 복사 (서비스 중에도 됨. 여러 번 실행하면 새것만)
#   bash server/move.sh all   <원본 폴더> <전용 폴더>    계정 · 기록 · 파일 목록까지 옮기고 원본과 대조
#   옮기는 것: gn_members 에 있는 계정(비밀번호 그대로) · docs · photos/files 버킷 · 클라우드 현장 폴더 하나
#   안 옮기는 것: 로그인 상태(한 번 다시 로그인) · 그룹웨어 관리자 계정 · 호비스 기록
set -euo pipefail
MODE="${1:?files 또는 all}"; FROM_DIR=$(realpath "${2:?원본 폴더}"); TO_DIR=$(realpath "${3:?전용 폴더}")
val() { grep -E "^$1=" "$TO_DIR/.env" | head -1 | cut -d= -f2-; }
die() { echo "✗ $*" >&2; exit 1; }
FROM="${FROM_DB:-supabase-db}"; TO="$(val STACK_NAME)-db"; [ "$FROM" != "$TO" ] || die "원본과 대상이 같습니다"
src() { docker exec -i "$FROM" psql -v ON_ERROR_STOP=1 -U supabase_admin -d postgres -qAt "$@"; }
dst() { docker exec -i "$TO" psql -v ON_ERROR_STOP=1 -U supabase_admin -d postgres -qAt "$@"; }
umask 077; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT      # 비밀번호 해시가 들어 있어 끝나면 지움

ROOT="select id from groupware.cloud_items where name = '01 공릉천교 내진보강공사' and parent_id is null and trashed_at is null"
[ "$(src -c "select count(*) from ($ROOT) r" </dev/null)" = 1 ] || die "클라우드 현장 폴더를 하나로 정할 수 없습니다"
TREE="with recursive t as (select * from groupware.cloud_items where id in ($ROOT) union all select c.* from groupware.cloud_items c join t on c.parent_id = t.id)"
PEOPLE="(select u.id from auth.users u join public.gn_members m on m.email = lower(u.email))"
cols() { src -c "select string_agg(quote_ident(column_name), ',' order by ordinal_position) from information_schema.columns where table_schema='$1' and table_name='$2' and is_generated='NEVER'" </dev/null; }
OBJ="bucket_id in ('photos','files') or (bucket_id = 'cloud' and split_part(name, '/', 2) in (select id::text from t))"

copy_files() {   # 저장 경로에 버전 번호가 들어 있어 한 번 만든 파일은 바뀌지 않음 → 없는 것만 복사, 크기 · 형식 정보까지 확인
  src -c "$TREE select 'stub/stub/'||bucket_id||'/'||name||'/'||version||E'\t'||(metadata->>'size') from storage.objects where $OBJ order by 1" </dev/null > "$T/list"
  docker run --rm --network none -v "$FROM_DIR/volumes/storage:/a:ro" -v "$TO_DIR/volumes/storage:/b" -v "$T/list:/list:ro" debian:stable-slim bash -euc '
    cut -f1 /list | tr "\n" "\0" > /tmp/names; cd /a
    xargs -0 -r cp -a --parents --update=none -t /b -- < /tmp/names
    bad=0; while IFS=$(printf "\t") read -r p s; do [ "$(stat -c %s "/b/$p")" = "$s" ] || { echo "크기 다름: $p"; bad=1; }; done < /list; exit $bad' </dev/null
  echo "  파일 $(wc -l < "$T/list")개"
}
if [ "$MODE" = files ]; then copy_files; exit; fi
[ "$MODE" = all ] || die "files 또는 all"
[ "$(dst -c "select (select count(*) from auth.users) + (select count(*) from public.docs) + (select count(*) from storage.objects)" </dev/null)" = 0 ] || die "대상($TO)이 비어 있지 않습니다. 덮어쓰지 않고 멈춥니다"

echo "1/4 원본에서 읽기 (한 시점 기준)"
TABLES=(auth.users auth.identities public.gn_members public.docs groupware.cloud_items groupware.cloud_grants groupware.cloud_quotas storage.objects)
declare -A C Q
for t in "${TABLES[@]}"; do C[$t]=$(cols "${t%.*}" "${t#*.}"); done
sel() { echo "select ${C[$1]} from $1"; }
Q[auth.users]="$(sel auth.users) where id in $PEOPLE"
Q[auth.identities]="$(sel auth.identities) where user_id in $PEOPLE"
Q[public.gn_members]="$(sel public.gn_members)"
Q[public.docs]="$(sel public.docs)"
Q[groupware.cloud_items]="$TREE select ${C[groupware.cloud_items]} from t"
Q[groupware.cloud_grants]="$TREE $(sel groupware.cloud_grants) where folder_id in (select id from t) and user_id in $PEOPLE"
Q[groupware.cloud_quotas]="$TREE $(sel groupware.cloud_quotas) where folder_id in (select id from t)"
Q[storage.objects]="$TREE $(sel storage.objects) where $OBJ"
{ echo "begin isolation level repeatable read read only;"; for t in "${TABLES[@]}"; do echo "\\echo ==$t"; echo "copy (${Q[$t]}) to stdout;"; done
  echo "\\echo ==seq"; echo "select last_value, is_called from public.docs_rev_seq;"; echo "commit;"; } | src | awk -v d="$T/" '/^==/{f=d substr($0,3); printf "" > f; next}{print > f}'
[ -s "$T/auth.users" ] && [ -s "$T/public.docs" ] || die "읽은 것이 비어 있습니다"

echo "2/4 넣기"
{ echo "set session_replication_role = replica;"   # 옮기는 동안 변경 순번(rev) · 올린 사람을 새로 매기지 않게
  for t in "${TABLES[@]}"; do echo "copy $t (${C[$t]}) from stdin;"; cat "$T/$t"; echo '\.'; done
  IFS='|' read -r v c < "$T/seq"; echo "select setval('public.docs_rev_seq', $v, '$c') \\g /dev/null"; } | dst -1
(cd "$TO_DIR" && env -i HOME="$HOME" PATH="$PATH" docker compose restart rest </dev/null >/dev/null 2>&1)

echo "3/4 파일"; copy_files
echo "4/4 대조"
N=0
for t in "${TABLES[@]}"; do
  dst -c "copy (select ${C[$t]} from $t) to stdout" </dev/null | LC_ALL=C sort > "$T/b"; LC_ALL=C sort "$T/$t" > "$T/a"
  cmp -s "$T/a" "$T/b" || { diff "$T/a" "$T/b" | wc -l; die "$t 이 원본과 다릅니다"; }
  n=$(wc -l < "$T/a"); N=$((N + n)); printf '  %-26s %s\n' "$t" "$n"
done
[ "$(dst -c "select last_value, is_called from public.docs_rev_seq" </dev/null)" = "$(cat "$T/seq")" ] || die "변경 순번이 다릅니다"
[ "$(dst -c "select count(*) from groupware.cloud_grants g where not exists (select 1 from auth.users u where u.id = g.user_id)" </dev/null)" = 0 ] || die "없는 계정의 공유가 있습니다"
echo "✓ 원본과 같음 ($N개 항목)"
