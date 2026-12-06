-- 할 일 제목 최대 길이를 20자에서 50자로 늘린다 (사용자 결정 2026-12-06)
ALTER TABLE tasks
    MODIFY COLUMN title VARCHAR(50) NOT NULL;
