# Module 07 – Parameterized Dynamic SQL and Ref Cursors

## How to run

1. Open `module07_dynamic_sql_mysql.sql` in MySQL Workbench (database: `plsql_capstone`, MySQL 8.0+).
2. Press **Ctrl+Shift+Enter** to run the whole script (not a single selected line).
3. Check the Output panel: every line should show a green tick.
4. Compare each result tab with the "expect" comment above its query.

The file is standalone and safe to re-run.

---

**Goal:** flexible reporting queries (optional filters, chosen sort or group column) that are safe from SQL injection.

**Oracle to MySQL**

| Oracle | MySQL |
|--------|-------|
| `SYS_REFCURSOR` returned to the caller | Procedure that runs a `SELECT`; the result set goes straight to the client |
| `OPEN cur FOR sql USING ...` (bind variables) | `PREPARE ... ; EXECUTE ... USING @var, ...` |
| `DBMS_ASSERT.SIMPLE_SQL_NAME` | `fn_is_simple_sql_name` (REGEXP check) plus a whitelist of allowed columns |

MySQL has no ref cursor type. A procedure that ends with a `SELECT` (or an `EXECUTE` of one) already hands its rows to the caller, so no cursor object is needed.

## The safety rules

1. **Values are always bound.** Status, minimum amount, customer and row limit are passed with `USING` (`?` placeholders). They are never concatenated into the SQL text, so text such as `READY' OR '1'='1` is only ever compared as a literal value.
2. **Identifiers cannot be bound,** so the sort or group column is checked twice before it is concatenated:
   - Layer 1: `fn_is_simple_sql_name` accepts only a plain name (letter or underscore first, then letters, digits, underscore, up to 64 characters).
   - Layer 2: a whitelist. The text that goes into the SQL comes from the whitelist, not from the caller.
3. **Sort direction** must be exactly `ASC` or `DESC`.
4. **Fixed statement shape.** Optional filters use `(? IS NULL OR column = ?)`, so the SQL text is the same whatever filters the caller sends. Only the validated column name changes the text.

Note: MySQL parses a statement at each `PREPARE` and has no shared cursor cache like Oracle, so here the main benefit of bind variables is safety, not parse savings.

## What it creates

- Function `fn_is_simple_sql_name(name)`: returns 1 for a plain name, 0 otherwise (also 0 for NULL).
- Procedure `sp_dyn_orders_report(status, min_amount, customer, sort_col, sort_dir, limit)`:
  - Any of the first three may be NULL (no filter).
  - Allowed sort columns: `order_id`, `customer_id`, `total_amount`, `order_status`.
  - Limit defaults to 100 and is capped at 1000.
- Procedure `sp_dyn_group_report(group_col, status, customer)`: count and total per group. Allowed columns: `order_status`, `customer_id`.
- Procedure `sp_test_dyn_guards()`: calls the report procedures with hostile input and lists the error each one raised.
- Test data: customers 701 to 703 and orders 701 to 706.

## Tests and expected results

| Test | What it checks | Expected |
|------|----------------|----------|
| T1 | READY orders of customer 701, biggest first | 702 = 250.50, then 701 = 100.00 |
| T2 | All orders of customer 702, smallest first | 703 = 75.00 (HOLD), then 704 = 500.00 (READY) |
| T3 | Minimum amount 1.00 for customer 703 | 1 row: 706 = 1200.00 (order 705 is 0.00) |
| T4 | Row limit 1 | 1 row: 704 = 500.00 |
| T5 | Sort by `ORDER_STATUS` (upper case name, `asc`) | 705 NEW, then 706 READY |
| T6 | Value injection `READY' OR '1'='1` | 0 rows (the text is bound, not executed) |
| T7 | Group by status for customer 702 | HOLD = 1 / 75.00, READY = 1 / 500.00 |
| T8 | Group by customer, READY, customer 701 | 701 = 2 / 350.50 |
| G1 to G5 | Hostile identifiers via `sp_test_dyn_guards()` | 5 rows, none "NOT BLOCKED": `Invalid column name`, `Column not allowed for sorting`, `Sort direction must be ASC or DESC`, `Invalid column name`, `Invalid column name` |
| G6 | Table still exists after the attacks | 6 rows |
| N1 | Name checker | 1 / 1 / 0 / 0 / 0 / 0 |

## Using it yourself

```sql
-- READY orders over 200, biggest first, top 5
CALL sp_dyn_orders_report('READY', 200, NULL, 'total_amount', 'DESC', 5);

-- Orders per status for one customer
CALL sp_dyn_group_report('order_status', NULL, 702);
```

To allow another sort column, add one more `WHEN 'column_name' THEN 'column_name'` line to the whitelist `CASE` in the procedure. Never remove the whitelist and concatenate the caller's text directly.

## Troubleshooting

| Error | Cause | Fix |
|-------|-------|-----|
| 1364 `Field 'credit_limit' doesn't have a default value` | An older `customers_tier` table already exists with no default on that column | Already handled: the inserts fill `credit_limit` and `current_exposure` |
| 1364 or 1054 on another column | Old `orders_hdr` or `customers_tier` has extra or different columns | Un-comment the two `DROP TABLE` lines near the top of the file, run once, then comment them again |
| 1451 / 1452 foreign key error | Child rows (orders) left for a customer being deleted or inserted | Already handled: orders are deleted before customers |
| 1175 safe update mode | A single line was run instead of the whole script | Run the full script with Ctrl+Shift+Enter |
| Error 1644 `Invalid column name` / `Column not allowed for sorting` / `Sort direction must be ASC or DESC` | A hostile or unsupported identifier was passed on purpose or by mistake | This is the guard working. Use an allowed column, or add it to the whitelist |
| Script stops at a guard test | A plain `CALL` with a bad column raises an error and stops a Workbench run | Use `CALL sp_test_dyn_guards();` (already in the file), which catches the errors and lists them |
