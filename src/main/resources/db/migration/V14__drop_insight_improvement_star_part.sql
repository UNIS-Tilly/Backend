-- 인사이트 개선 항목의 STAR 구분(star_part)을 더 이상 쓰지 않는다 (기획 확인 2026-11-29: 주간 인사이트에서는 STAR를 분석 기준으로만 쓰고 항목별로 지정하지 않는다)
ALTER TABLE insight_improvements DROP COLUMN star_part;
