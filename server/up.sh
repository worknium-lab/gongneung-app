#!/usr/bin/env bash
# 공릉천교 현장 앱 전용 서버 만들기 · 띄우기 (여러 번 실행해도 자료와 비밀값은 그대로)
#   bash server/up.sh [폴더]      기본: 이 저장소 옆의 gongneung-supabase
set -euo pipefail
cd "$(dirname "$0")"
DIR="${1:-$(dirname "$(dirname "$PWD")")/gongneung-supabase}"
mkdir -p "$DIR"; chmod 700 "$DIR"
cp -R docker-compose.yml gateway.conf db "$DIR/"
mkdir -p "$DIR/volumes/db/data" "$DIR/volumes/storage"
if [ ! -f "$DIR/.env" ]; then
  umask 077
  b64() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
  SECRET=$(openssl rand -hex 32); NOW=$(date +%s)
  jwt() { local h p; h=$(printf '{"alg":"HS256","typ":"JWT"}' | b64); p=$(printf '{"role":"%s","iss":"gongneung","iat":%s,"exp":%s}' "$1" "$NOW" "$((NOW + 315360000))" | b64)
    printf '%s.%s.%s' "$h" "$p" "$(printf '%s.%s' "$h" "$p" | openssl dgst -sha256 -hmac "$SECRET" -binary | b64)"; }
  cat > "$DIR/.env" <<ENV
# 공릉천교 현장 앱 전용 서버 비밀값 (자동 생성 · 저장소에 올리지 말 것. 앱에는 ANON_KEY 만 넣음)
POSTGRES_PASSWORD=$(openssl rand -hex 24)
JWT_SECRET=$SECRET
ANON_KEY=$(jwt anon)
SERVICE_ROLE_KEY=$(jwt service_role)
SECRET_KEY_BASE=$(openssl rand -hex 32)
REALTIME_DB_ENC_KEY=$(openssl rand -hex 8)
PREVIEW_SECRET=$(openssl rand -hex 32)
SITE_URL=${SITE_URL:-https://www.worknium.co.kr}
STACK_NAME=${STACK_NAME:-gongneung-supabase}
GATEWAY_PORT=${GATEWAY_PORT:-8103}
FRONT_ALIAS=${FRONT_ALIAS:-gongneung-api}
ENV
  echo "비밀값 생성: $DIR/.env"
fi
val() { grep -E "^$1=" "$DIR/.env" | head -1 | cut -d= -f2-; }
DB="$(val STACK_NAME)-db"; SCHEMA="$PWD/schema.sql"
cd "$DIR"
dc() { env -i HOME="$HOME" PATH="$PATH" docker compose "$@" </dev/null; }
dc up -d --wait --wait-timeout 180
if [ -z "$(docker exec "$DB" psql -U supabase_admin -d postgres -qAt -c "select to_regclass('public.docs')" </dev/null)" ]; then
  docker exec -i "$DB" psql -v ON_ERROR_STOP=1 -U supabase_admin -d postgres -q -1 < "$SCHEMA"
  dc restart rest
  echo "표 · 함수 · 권한 만듦"
fi
echo "실행 중: $DIR"
