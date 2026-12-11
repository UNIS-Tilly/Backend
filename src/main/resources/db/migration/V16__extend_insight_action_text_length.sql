-- 추천 행동(insight_actions.text) 최대 길이를 20자에서 50자로 늘린다 (사용자 결정 2026-12-12, D-57 개정)
-- AI가 20자를 계속 초과해 인사이트 생성이 AI_GENERATION_FAILED로 실패하던 문제 해결
ALTER TABLE insight_actions
    MODIFY COLUMN text VARCHAR(50) NOT NULL;
