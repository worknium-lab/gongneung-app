#!/usr/bin/env bash
# 복원: 새로 만든 빈 서버에 백업을 넣음 (자료가 있으면 덮어쓰지 않고 멈춤)
#   bash server/up.sh <새 폴더>  →  bash server/restore.sh <백업 폴더/날짜> <새 폴더>
set -euo pipefail
SRC=$(realpath "${1:?백업 날짜 폴더}"); DIR=$(realpath "${2:?빈 서버 폴더}")
DB="$(grep ^STACK_NAME= "$DIR/.env" | cut -d= -f2-)-db"
q() { docker exec -i "$DB" psql -v ON_ERROR_STOP=1 -U supabase_admin -d postgres -qAt "$@"; }
[ "$(q -c "select (select count(*) from auth.users) + (select count(*) from public.docs) + (select count(*) from storage.objects)" </dev/null)" = 0 ] || { echo "✗ 빈 서버가 아닙니다"; exit 1; }
docker exec -i "$DB" pg_restore -U supabase_admin -d postgres --data-only --disable-triggers --exit-on-error --single-transaction < "$SRC/data.dump"
docker run --rm --network none -v "$(dirname "$SRC")/files:/a:ro" -v "$DIR/volumes/storage:/b" debian:stable-slim cp -a --update=none /a/. /b/ </dev/null
(cd "$DIR" && env -i HOME="$HOME" PATH="$PATH" docker compose restart rest </dev/null >/dev/null 2>&1)
echo "복원 완료: 기록 $(q -c 'select count(*) from public.docs' </dev/null)건, 파일 $(q -c 'select count(*) from storage.objects' </dev/null)개"
