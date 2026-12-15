/* 서버 연결 정보 — 공개용(anon) 키만 넣습니다. 비밀(service_role) 키는 절대 넣지 마세요. */
window.APP_CONFIG = {
  supabaseUrl: 'https://www.worknium.co.kr/gongneung-api', // 이 앱 전용 서버 (홈 서버 gongneung-supabase, 2026-12-15 공용 서버에서 분리)
  supabaseKey: 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJyb2xlIjoiYW5vbiIsImlzcyI6ImdvbmduZXVuZyIsImlhdCI6MTc5NzMxODkxOCwiZXhwIjoyMTEyNjc4OTE4fQ.X5dGTQv9X2eNhFo8GsbH_DeRzvQapjkTg_ezhgGd7uA', // 전용 서버 anon(공개용) 키
  previewUrl: 'https://www.worknium.co.kr/gongneung-api', // 미리보기 변환기: dwg → 도면, hwp · doc · ppt → PDF. 클라우드 탭이 씀
};
