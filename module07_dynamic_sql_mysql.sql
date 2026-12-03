-- =====================================================================
-- MODULE 07 (MySQL 8 / MySQL Workbench version):
-- PARAMETERIZED DYNAMIC SQL & REF CURSORS
--
-- Oracle feature                    -> MySQL equivalent
--   SYS_REFCURSOR returned to caller -> procedure that runs a SELECT; the result
--                                      set goes straight to the client
--   OPEN cur FOR sql USING binds     -> PREPARE stmt FROM sql; EXECUTE stmt USING @v
--   DBMS_ASSERT.SIMPLE_SQL_NAME      -> fn_is_simple_sql_name (REGEXP check) plus a
--                                      whitelist of allowed column names
--
-- Rules used by every dynamic query below:
--   1. VALUES (status, amount, customer, limit) are ALWAYS bound with USING (?),
--      never concatenated into the SQL text.
--   2. IDENTIFIERS (sort / group column) cannot be bound, so they are checked
--      twice: (a) simple-name syntax, (b) whitelist. Only then are they
--      concatenated, inside backticks.
--   3. The SQL text has a fixed shape: optional filters use (? IS NULL OR col = ?)
--      so the same statement text is used whatever filters the caller passes.
--
-- Run all: Ctrl+Shift+Enter. Safe to re-run.
-- If it fails because orders_hdr / customers_tier came from another module
-- with different columns, un-comment the 2 DROP TABLE lines below, run once,
-- then comment them again.
-- =====================================================================
SET SQL_SAFE_UPDATES = 0;
CREATE DATABASE IF NOT EXISTS plsql_capstone;
USE plsql_capstone;

-- DROP TABLE IF EXISTS orders_hdr;
-- DROP TABLE IF EXISTS customers_tier;

-- ---------- 0. CLEAN UP ----------------------------------------------
DROP PROCEDURE IF EXISTS sp_test_dyn_guards;
DROP PROCEDURE IF EXISTS sp_dyn_group_report;
DROP PROCEDURE IF EXISTS sp_dyn_orders_report;
DROP FUNCTION  IF EXISTS fn_is_simple_sql_name;
DROP PROCEDURE IF EXISTS sp_add_col_if_missing;

-- ---------- 1. HELPER: add a column only when it is missing ----------
DELIMITER $$
CREATE PROCEDURE sp_add_col_if_missing (IN p_tab VARCHAR(64), IN p_col VARCHAR(64), IN p_def VARCHAR(200))
BEGIN
  DECLARE CONTINUE HANDLER FOR 1060 SET @col_existed = 1;   -- 1060 = duplicate column
  SET @ddl = CONCAT('ALTER TABLE `', p_tab, '` ADD COLUMN `', p_col, '` ', p_def);
  PREPARE s FROM @ddl;
  EXECUTE s;
  DEALLOCATE PREPARE s;
END$$
DELIMITER ;

-- ---------- 2. SHARED TABLES -----------------------------------------
CREATE TABLE IF NOT EXISTS customers_tier (
  customer_id      INT           NOT NULL PRIMARY KEY,
  credit_limit     DECIMAL(14,2) NOT NULL DEFAULT 0,
  current_exposure DECIMAL(14,2) NOT NULL DEFAULT 0
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS orders_hdr (
  order_id     INT           NOT NULL PRIMARY KEY,
  customer_id  INT           NOT NULL,
  total_amount DECIMAL(14,2) NOT NULL DEFAULT 0,
  CONSTRAINT fk_hdr_cust FOREIGN KEY (customer_id) REFERENCES customers_tier(customer_id)
) ENGINE=InnoDB;

CALL sp_add_col_if_missing('customers_tier', 'tier_code',    'VARCHAR(10) NOT NULL DEFAULT ''STANDARD''');
CALL sp_add_col_if_missing('orders_hdr',     'order_status', 'VARCHAR(12) NOT NULL DEFAULT ''NEW''');

-- ---------- 3. IDENTIFIER CHECK (DBMS_ASSERT.SIMPLE_SQL_NAME) --------
-- Returns 1 for a plain name (letter or underscore first, then letters, digits,
-- underscore, max 64 chars). Returns 0 for NULL, spaces, quotes, semicolons,
-- dots, dashes, comments - anything that could carry injected SQL.
DELIMITER $$
CREATE FUNCTION fn_is_simple_sql_name (p_name VARCHAR(200)) RETURNS TINYINT
  DETERMINISTIC NO SQL
  RETURN IF(p_name IS NOT NULL AND p_name REGEXP '^[A-Za-z_][A-Za-z0-9_]{0,63}$', 1, 0)$$
DELIMITER ;

-- ---------- 4. FLEXIBLE ORDERS REPORT --------------------------------
-- Any filter may be NULL (= no filter). Sort column and direction are validated.
-- Allowed sort columns: order_id, customer_id, total_amount, order_status.
-- The rows come back as the procedure's result set (the "ref cursor").
DELIMITER $$
CREATE PROCEDURE sp_dyn_orders_report (IN p_status     VARCHAR(100),
                                       IN p_min_amount DECIMAL(14,2),
                                       IN p_customer   INT,
                                       IN p_sort_col   VARCHAR(64),
                                       IN p_sort_dir   VARCHAR(20),
                                       IN p_limit      INT)
BEGIN
  DECLARE v_col VARCHAR(64) DEFAULT NULL;
  DECLARE v_dir VARCHAR(4)  DEFAULT NULL;
  DECLARE v_lim INT;

  -- Layer 1: syntax check of the identifier
  IF fn_is_simple_sql_name(p_sort_col) = 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Invalid column name';
  END IF;

  -- Layer 2: whitelist (the value that is concatenated comes from THIS list,
  -- never from the caller's text)
  SET v_col = CASE LOWER(p_sort_col)
                WHEN 'order_id'     THEN 'order_id'
                WHEN 'customer_id'  THEN 'customer_id'
                WHEN 'total_amount' THEN 'total_amount'
                WHEN 'order_status' THEN 'order_status'
                ELSE NULL
              END;
  IF v_col IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Column not allowed for sorting';
  END IF;

  -- Direction: only ASC or DESC
  SET v_dir = CASE UPPER(TRIM(p_sort_dir)) WHEN 'ASC' THEN 'ASC' WHEN 'DESC' THEN 'DESC' ELSE NULL END;
  IF v_dir IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Sort direction must be ASC or DESC';
  END IF;

  -- Limit: default 100, cap 1000
  SET v_lim = IF(p_limit IS NULL OR p_limit < 1, 100, LEAST(p_limit, 1000));

  -- Values go into user variables so they can be bound with USING
  SET @b_status = p_status;
  SET @b_min    = p_min_amount;
  SET @b_cust   = p_customer;
  SET @b_lim    = v_lim;

  SET @sql = CONCAT(
    'SELECT order_id, customer_id, order_status, total_amount ',
    'FROM orders_hdr ',
    'WHERE (? IS NULL OR order_status = ?) ',
    'AND (? IS NULL OR total_amount >= ?) ',
    'AND (? IS NULL OR customer_id = ?) ',
    'ORDER BY `', v_col, '` ', v_dir, ', order_id ',
    'LIMIT ?');

  PREPARE s_orders FROM @sql;
  EXECUTE s_orders USING @b_status, @b_status, @b_min, @b_min, @b_cust, @b_cust, @b_lim;
  DEALLOCATE PREPARE s_orders;
END$$
DELIMITER ;

-- ---------- 5. FLEXIBLE GROUP-BY REPORT ------------------------------
-- Group orders by a chosen column. Allowed: order_status, customer_id.
DELIMITER $$
CREATE PROCEDURE sp_dyn_group_report (IN p_group_col VARCHAR(64),
                                      IN p_status    VARCHAR(100),
                                      IN p_customer  INT)
BEGIN
  DECLARE v_col VARCHAR(64) DEFAULT NULL;

  IF fn_is_simple_sql_name(p_group_col) = 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Invalid column name';
  END IF;

  SET v_col = CASE LOWER(p_group_col)
                WHEN 'order_status' THEN 'order_status'
                WHEN 'customer_id'  THEN 'customer_id'
                ELSE NULL
              END;
  IF v_col IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Column not allowed for grouping';
  END IF;

  SET @g_status = p_status;
  SET @g_cust   = p_customer;

  SET @sql = CONCAT(
    'SELECT `', v_col, '` AS group_key, COUNT(*) AS order_cnt, SUM(total_amount) AS total_amt ',
    'FROM orders_hdr ',
    'WHERE (? IS NULL OR order_status = ?) ',
    'AND (? IS NULL OR customer_id = ?) ',
    'GROUP BY `', v_col, '` ',
    'ORDER BY `', v_col, '`');

  PREPARE s_group FROM @sql;
  EXECUTE s_group USING @g_status, @g_status, @g_cust, @g_cust;
  DEALLOCATE PREPARE s_group;
END$$
DELIMITER ;

-- ---------- 6. TEST DATA (child rows first, then parent rows) --------
DELETE FROM orders_hdr     WHERE order_id BETWEEN 701 AND 706 OR customer_id BETWEEN 701 AND 703;
DELETE FROM customers_tier WHERE customer_id BETWEEN 701 AND 703;

INSERT INTO customers_tier (customer_id, credit_limit, current_exposure, tier_code) VALUES
  (701, 0, 0, 'GOLD'), (702, 0, 0, 'STANDARD'), (703, 0, 0, 'PLATINUM');

INSERT INTO orders_hdr (order_id, customer_id, total_amount, order_status) VALUES
  (701, 701,  100.00, 'READY'),
  (702, 701,  250.50, 'READY'),
  (703, 702,   75.00, 'HOLD'),
  (704, 702,  500.00, 'READY'),
  (705, 703,    0.00, 'NEW'),
  (706, 703, 1200.00, 'READY');

-- ---------- 7. GUARD TEST HELPER -------------------------------------
-- Calls the procedures with hostile input and shows the error each one raised.
-- (A plain CALL that raises an error would stop the whole script, so the
-- errors are caught here and listed in one result.)
DELIMITER $$
CREATE PROCEDURE sp_test_dyn_guards ()
BEGIN
  DECLARE v_msg TEXT DEFAULT NULL;
  DECLARE CONTINUE HANDLER FOR SQLSTATE '45000'
    GET DIAGNOSTICS CONDITION 1 v_msg = MESSAGE_TEXT;

  DROP TEMPORARY TABLE IF EXISTS t_guard;
  CREATE TEMPORARY TABLE t_guard (test_name VARCHAR(40), outcome VARCHAR(200));

  SET v_msg = NULL;
  CALL sp_dyn_orders_report(NULL, NULL, NULL, 'order_id; DROP TABLE orders_hdr', 'ASC', 10);
  INSERT INTO t_guard VALUES ('G1 injection in sort column', IFNULL(v_msg, 'NOT BLOCKED'));

  SET v_msg = NULL;
  CALL sp_dyn_orders_report(NULL, NULL, NULL, 'credit_limit', 'ASC', 10);
  INSERT INTO t_guard VALUES ('G2 valid name, not whitelisted', IFNULL(v_msg, 'NOT BLOCKED'));

  SET v_msg = NULL;
  CALL sp_dyn_orders_report(NULL, NULL, NULL, 'order_id', 'DESC; --', 10);
  INSERT INTO t_guard VALUES ('G3 injection in sort direction', IFNULL(v_msg, 'NOT BLOCKED'));

  SET v_msg = NULL;
  CALL sp_dyn_orders_report(NULL, NULL, NULL, NULL, 'ASC', 10);
  INSERT INTO t_guard VALUES ('G4 NULL column name', IFNULL(v_msg, 'NOT BLOCKED'));

  SET v_msg = NULL;
  CALL sp_dyn_group_report('order_status` --', NULL, NULL);
  INSERT INTO t_guard VALUES ('G5 injection in group column', IFNULL(v_msg, 'NOT BLOCKED'));

  SELECT test_name, outcome FROM t_guard;
  DROP TEMPORARY TABLE t_guard;
END$$
DELIMITER ;

-- ---------- 8. TESTS --------------------------------------------------
-- T1: READY orders of customer 701, biggest first
--     (expect 2 rows: 702 = 250.50, then 701 = 100.00)
CALL sp_dyn_orders_report('READY', NULL, 701, 'total_amount', 'DESC', 10);

-- T2: all orders of customer 702, smallest first
--     (expect 2 rows: 703 = 75.00 HOLD, then 704 = 500.00 READY)
CALL sp_dyn_orders_report(NULL, NULL, 702, 'total_amount', 'ASC', 10);

-- T3: minimum amount filter for customer 703
--     (expect 1 row: 706 = 1200.00; order 705 is 0.00 so it is filtered out)
CALL sp_dyn_orders_report(NULL, 1.00, 703, 'order_id', 'ASC', 10);

-- T4: row limit (expect exactly 1 row: 704 = 500.00)
CALL sp_dyn_orders_report(NULL, NULL, 702, 'total_amount', 'DESC', 1);

-- T5: sort by status, case-insensitive column name
--     (expect 2 rows: 705 NEW, then 706 READY)
CALL sp_dyn_orders_report(NULL, NULL, 703, 'ORDER_STATUS', 'asc', 10);

-- T6: value injection is harmless because the status is BOUND, not concatenated
--     (expect 0 rows: no order has that literal status text)
CALL sp_dyn_orders_report('READY'' OR ''1''=''1', NULL, 701, 'order_id', 'ASC', 10);

-- T7: group by status for customer 702
--     (expect HOLD = 1 / 75.00 and READY = 1 / 500.00)
CALL sp_dyn_group_report('order_status', NULL, 702);

-- T8: group by customer for the READY orders of customers 701 to 703 would mix in
--     other modules' data, so filter one customer (expect 701 = 2 / 350.50)
CALL sp_dyn_group_report('customer_id', 'READY', 701);

-- G1-G5: hostile identifiers must be rejected (expect 5 rows, none "NOT BLOCKED")
--   G1 Invalid column name | G2 Column not allowed for sorting
--   G3 Sort direction must be ASC or DESC | G4 Invalid column name
--   G5 Invalid column name
CALL sp_test_dyn_guards();

-- G6: the table must still exist after the injection attempts (expect 6 rows)
SELECT COUNT(*) AS my_orders FROM orders_hdr WHERE order_id BETWEEN 701 AND 706;

-- N1: name checker (expect 1 / 1 / 0 / 0 / 0 / 0)
SELECT fn_is_simple_sql_name('order_id')          AS plain,
       fn_is_simple_sql_name('_tmp1')             AS underscore_start,
       fn_is_simple_sql_name('1abc')              AS digit_first,
       fn_is_simple_sql_name('a b')               AS has_space,
       fn_is_simple_sql_name('a;DROP TABLE x')    AS has_semicolon,
       fn_is_simple_sql_name(NULL)                AS is_null;
