#!/usr/bin/env bash
# 매일 백업: DB 전체 자료(계정 · 기록 · 파일 목록)는 날짜별 14개, 파일은 한 벌에 새것만 더함
#   bash server/backup.sh [전용 서버 폴더]   →  <폴더>/backups/
set -euo pipefail
DIR=$(realpath "${1:-$(dirname "$0")/../../gongneung-supabase}"); B="$DIR/backups"; umask 077; mkdir -p "$B/files"
DB="$(grep ^STACK_NAME= "$DIR/.env" | cut -d= -f2-)-db"; OUT="$B/$(TZ=Asia/Seoul date +%Y%m%d-%H%M)"; mkdir -p "$OUT"
docker exec "$DB" pg_dump -U supabase_admin -d postgres -Fc --data-only -t auth.users -t auth.identities -t 'public.*' -t 'groupware.*' -t storage.objects </dev/null > "$OUT/data.dump"
docker exec "$DB" pg_dump -U supabase_admin -d postgres --schema-only -n public -n groupware </dev/null > "$OUT/schema-now.sql"   # 참고용 (복원은 schema.sql 로 함)
cp "$(dirname "$0")/schema.sql" "$OUT/schema.sql"
# 저장 경로에 버전 번호가 있어 파일은 바뀌지 않음 → 없는 것만. 지운 파일도 남겨 두어 14일 전 상태로도 되돌릴 수 있음
docker run --rm --network none -v "$DIR/volumes/storage:/a:ro" -v "$B/files:/b" debian:stable-slim cp -a --update=none /a/. /b/ </dev/null
docker exec -i "$DB" pg_restore -l < "$OUT/data.dump" | grep -q "TABLE DATA public docs" || { echo "✗ 백업 파일 확인 실패"; exit 1; }
ls -d "$B"/2*/ | sort | head -n -14 | xargs -r rm -rf
echo "$(TZ=Asia/Seoul date '+%F %T') 백업 완료: $OUT (DB $(du -sh "$OUT" | cut -f1), 파일 $(du -sh "$B/files" 2>/dev/null | cut -f1))"
