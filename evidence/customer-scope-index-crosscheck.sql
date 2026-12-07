-- 고객 문의 목록 인덱스(D-071) 교차 확인 — 독립 컨테이너용 (evidence/customer-scope-index.md 의 ②)
--
-- 재현 테스트(CustomerScopeExplainIT, ①)와 같은 데이터 분포를 SQL 만으로 만들고 같은 쿼리를 잰다.
-- ①과 다른 자리(Testcontainers 가 아닌 로컬 compose 컨테이너)에서 같은 방향이 나오는지 보는 용도다.
--
-- 실행 (저장소 루트에서):
--   docker exec -i dingco-1-team-01-mysql-1 \
--     sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -t' < evidence/customer-scope-index-crosscheck.sql
--
-- ⚠️ 측정 전용 DB triage_perf 를 지우고 새로 만든다. 팀 DB(triage_db)는 건드리지 않는다.
--    정리: DROP DATABASE triage_perf;

DROP DATABASE IF EXISTS triage_perf;
CREATE DATABASE triage_perf;
USE triage_perf;

-- V2 의 inquiries DDL 그대로. 고객 인덱스(V4)는 「개선 전」을 재고 나서 붙인다.
CREATE TABLE inquiries
(
    id                 BIGINT        NOT NULL AUTO_INCREMENT,
    customer_id        BIGINT        NOT NULL,
    content            VARCHAR(2000) NOT NULL,
    channel            VARCHAR(20)   NOT NULL,
    normalized_key     VARCHAR(64)   NOT NULL,
    status             VARCHAR(20)   NOT NULL,
    current_category   VARCHAR(20)   NULL,
    current_confidence DECIMAL(4, 3) NULL,
    received_at        DATETIME(6)   NOT NULL,
    created_at         DATETIME(6)   NOT NULL,
    updated_at         DATETIME(6)   NOT NULL,
    PRIMARY KEY (id),
    KEY idx_inquiries_key_created (normalized_key, created_at DESC),
    KEY idx_inquiries_status_received (status, received_at),
    KEY idx_inquiries_status_category_received (status, current_category, received_at)
) ENGINE = InnoDB;

-- 시드 10만 건 — CustomerScopeExplainIT.seedOnce 와 같은 규칙
--   앞 2,000건은 customer_id=1 에 몰고, 나머지는 2000 + (i % 5000) 으로 5,000명에 흩는다
--   status 는 RECEIVED / CLASSIFIED / UNCLASSIFIED 를 차례로 (각 1/3)
--   received_at 은 2026-06-01 부터 1분 간격
SET SESSION cte_max_recursion_depth = 200000;
INSERT INTO inquiries
    (customer_id, content, channel, normalized_key, status,
     current_category, current_confidence, received_at, created_at, updated_at)
WITH RECURSIVE seq(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM seq WHERE i < 99999)
SELECT IF(i < 2000, 1, 2000 + (i % 5000)),
       CONCAT('문의 본문 ', i),
       'WEB',
       CONCAT('k-', i % 20000),
       ELT(i % 3 + 1, 'RECEIVED', 'CLASSIFIED', 'UNCLASSIFIED'),
       IF(i % 3 = 0, NULL, ELT(i % 10 + 1, 'DELIVERY', 'RETURN_REFUND', 'PAYMENT', 'PRODUCT', 'ACCOUNT',
                               'ORDER_CHANGE', 'PROMOTION', 'SERVICE_USAGE', 'COMPLAINT', 'ETC')),
       IF(i % 3 = 0, NULL, 0.900),
       TIMESTAMPADD(MINUTE, i, '2026-06-01 00:00:00'),
       TIMESTAMPADD(MINUTE, i, '2026-06-01 00:00:00'),
       TIMESTAMPADD(MINUTE, i, '2026-06-01 00:00:00')
  FROM seq;
ANALYZE TABLE inquiries;

-- 쓰기 비용 1회 — 10,000건을 서버 안에서 한 문장으로 넣고(네트워크 제외) 걸린 ms 를 출력한 뒤 지운다.
-- ①의 measureInsertMillis 와 같은 방식. 3회 반복은 아래에서 CALL 로 한다.
DROP PROCEDURE IF EXISTS write_cost;
DELIMITER //
CREATE PROCEDURE write_cost(IN label VARCHAR(40))
BEGIN
    DECLARE t0 DATETIME(6);
    SET t0 = NOW(6);
    INSERT INTO inquiries
        (customer_id, content, channel, normalized_key, status,
         current_category, current_confidence, received_at, created_at, updated_at)
    WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM seq WHERE n < 10000)
    SELECT 900000 + n, CONCAT('쓰기비용 측정 ', n), 'WEB', CONCAT('wkey-', n), 'RECEIVED',
           NULL, NULL,
           TIMESTAMPADD(SECOND, n, '2026-07-01 00:00:00'),
           TIMESTAMPADD(SECOND, n, '2026-07-01 00:00:00'),
           TIMESTAMPADD(SECOND, n, '2026-07-01 00:00:00')
      FROM seq;
    SELECT label AS write_cost, TIMESTAMPDIFF(MICROSECOND, t0, NOW(6)) / 1000 AS insert_10000_ms;
    DELETE FROM inquiries WHERE customer_id >= 900000;
END //
DELIMITER ;

-- ───────── 개선 전 — 인덱스 3개 ─────────
SELECT '개선 전 · A 일반 고객 1페이지' AS step;
EXPLAIN SELECT * FROM inquiries WHERE customer_id = 2003 ORDER BY received_at DESC LIMIT 20;
EXPLAIN ANALYZE SELECT * FROM inquiries WHERE customer_id = 2003 ORDER BY received_at DESC LIMIT 20;
EXPLAIN ANALYZE SELECT * FROM inquiries WHERE customer_id = 2003 ORDER BY received_at DESC LIMIT 20;
EXPLAIN ANALYZE SELECT * FROM inquiries WHERE customer_id = 2003 ORDER BY received_at DESC LIMIT 20;

SELECT '개선 전 · C 페이징 COUNT' AS step;
EXPLAIN ANALYZE SELECT COUNT(*) FROM inquiries WHERE customer_id = 2003;
EXPLAIN ANALYZE SELECT COUNT(*) FROM inquiries WHERE customer_id = 2003;
EXPLAIN ANALYZE SELECT COUNT(*) FROM inquiries WHERE customer_id = 2003;

CALL write_cost('인덱스 3개 · 1회');
CALL write_cost('인덱스 3개 · 2회');
CALL write_cost('인덱스 3개 · 3회');

-- ───────── 인덱스 추가 (V4) ─────────
ALTER TABLE inquiries ADD INDEX idx_inquiries_customer_received (customer_id, received_at);
ANALYZE TABLE inquiries;

-- ───────── 개선 후 — 인덱스 4개 ─────────
SELECT '개선 후 · A 일반 고객 1페이지' AS step;
EXPLAIN SELECT * FROM inquiries WHERE customer_id = 2003 ORDER BY received_at DESC LIMIT 20;
EXPLAIN ANALYZE SELECT * FROM inquiries WHERE customer_id = 2003 ORDER BY received_at DESC LIMIT 20;
EXPLAIN ANALYZE SELECT * FROM inquiries WHERE customer_id = 2003 ORDER BY received_at DESC LIMIT 20;
EXPLAIN ANALYZE SELECT * FROM inquiries WHERE customer_id = 2003 ORDER BY received_at DESC LIMIT 20;

SELECT '개선 후 · C 페이징 COUNT' AS step;
EXPLAIN ANALYZE SELECT COUNT(*) FROM inquiries WHERE customer_id = 2003;
EXPLAIN ANALYZE SELECT COUNT(*) FROM inquiries WHERE customer_id = 2003;
EXPLAIN ANALYZE SELECT COUNT(*) FROM inquiries WHERE customer_id = 2003;

-- status 를 함께 주면 기존 status 인덱스 2개도 후보에 오른다. 옵티마이저가 무엇을 고르는가.
SELECT '개선 후 · F status 만 지정 (실제 JPQL 모양)' AS step;
EXPLAIN SELECT * FROM inquiries
         WHERE customer_id = 2003
           AND ('RECEIVED' IS NULL OR status = 'RECEIVED')
           AND (NULL IS NULL OR current_category = NULL)
           AND (NULL IS NULL OR received_at >= NULL)
           AND (NULL IS NULL OR received_at <= NULL)
         ORDER BY received_at DESC LIMIT 20;
EXPLAIN ANALYZE SELECT * FROM inquiries
         WHERE customer_id = 2003 AND ('RECEIVED' IS NULL OR status = 'RECEIVED')
         ORDER BY received_at DESC LIMIT 20;
EXPLAIN ANALYZE SELECT * FROM inquiries
         WHERE customer_id = 2003 AND ('RECEIVED' IS NULL OR status = 'RECEIVED')
         ORDER BY received_at DESC LIMIT 20;
EXPLAIN ANALYZE SELECT * FROM inquiries
         WHERE customer_id = 2003 AND ('RECEIVED' IS NULL OR status = 'RECEIVED')
         ORDER BY received_at DESC LIMIT 20;

-- 비교용 — status 인덱스를 강제했다면 몇 행을 읽는가
SELECT '개선 후 · G 비교용: status 인덱스 강제' AS step;
EXPLAIN ANALYZE SELECT * FROM inquiries FORCE INDEX (idx_inquiries_status_received)
         WHERE customer_id = 2003 AND status = 'RECEIVED' ORDER BY received_at DESC LIMIT 20;
EXPLAIN ANALYZE SELECT * FROM inquiries FORCE INDEX (idx_inquiries_status_received)
         WHERE customer_id = 2003 AND status = 'RECEIVED' ORDER BY received_at DESC LIMIT 20;
EXPLAIN ANALYZE SELECT * FROM inquiries FORCE INDEX (idx_inquiries_status_received)
         WHERE customer_id = 2003 AND status = 'RECEIVED' ORDER BY received_at DESC LIMIT 20;

CALL write_cost('인덱스 4개 · 1회');
CALL write_cost('인덱스 4개 · 2회');
CALL write_cost('인덱스 4개 · 3회');

DROP PROCEDURE write_cost;
