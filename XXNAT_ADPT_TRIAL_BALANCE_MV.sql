/* =================================================================
   Materialized View : ADAPTIVE.XXNAT_ADPT_TRIAL_BALANCE_MV
   Description       : Trial Balance materialized view combining
                        ALC/Secondary, Primary, and Ledger 2027 branches.
   Notes             : - Replaces the regular view XXNAT_ADPT_TRIAL_BALANCE_V1
                          to avoid ORA-00942 caused by role-based privileges.
                        - Refresh on demand; schedule via DBMS_SCHEDULER or
                          change to ON COMMIT if real-time is needed.
   ================================================================= */

/* =================================================================
   PREREQUISITE: Direct object grants required for materialized views
   -----------------------------------------------------------------
   ORA-00942 occurs because Oracle does NOT allow role-based privileges
   when creating materialized views. The creating user (e.g. ADAPTIVE)
   must have DIRECT SELECT grants on every referenced table and view.

   Run the following as a DBA or as the APPS schema owner:
   ================================================================= */

-- Step 0: Diagnostic — find which objects are missing direct grants
-- Run this as the MV owner (e.g. ADAPTIVE) to identify gaps:
/*
SELECT object_name, object_type, 'MISSING DIRECT GRANT' status
FROM (
    SELECT 'GL_ACCESS_SETS'          object_name, 'TABLE' object_type FROM DUAL UNION ALL
    SELECT 'GL_ACCESS_SET_LEDGERS',  'TABLE'  FROM DUAL UNION ALL
    SELECT 'FND_FLEX_VALUES_VL',     'VIEW'   FROM DUAL UNION ALL
    SELECT 'GL_PERIODS',             'TABLE'  FROM DUAL UNION ALL
    SELECT 'GL_LEDGER_RELATIONSHIPS','TABLE'  FROM DUAL UNION ALL
    SELECT 'GL_LEDGERS',             'TABLE'  FROM DUAL UNION ALL
    SELECT 'GL_CONS_ROLLUP_RANGES_V','VIEW'   FROM DUAL UNION ALL
    SELECT 'GL_CONS_SEGMENT_MAP_V',  'VIEW'   FROM DUAL UNION ALL
    SELECT 'GL_COA_MAPPINGS',        'TABLE'  FROM DUAL UNION ALL
    SELECT 'GL_CODE_COMBINATIONS',   'TABLE'  FROM DUAL UNION ALL
    SELECT 'GL_BALANCES',            'TABLE'  FROM DUAL
) needed
WHERE NOT EXISTS (
    SELECT 1
    FROM   all_tab_privs
    WHERE  table_schema = 'APPS'
    AND    table_name   = needed.object_name
    AND    privilege     = 'SELECT'
    AND    grantee       = USER
    AND    type         != 'ROLE'
);
*/

-- Step 0a: Grant direct SELECT on all referenced tables (run as APPS or DBA)
GRANT SELECT ON apps.gl_access_sets          TO ADAPTIVE;
GRANT SELECT ON apps.gl_access_set_ledgers   TO ADAPTIVE;
GRANT SELECT ON apps.gl_periods              TO ADAPTIVE;
GRANT SELECT ON apps.gl_ledger_relationships TO ADAPTIVE;
GRANT SELECT ON apps.gl_ledgers              TO ADAPTIVE;
GRANT SELECT ON apps.gl_coa_mappings         TO ADAPTIVE;
GRANT SELECT ON apps.gl_code_combinations    TO ADAPTIVE;
GRANT SELECT ON apps.gl_balances             TO ADAPTIVE;

-- Step 0b: Grant direct SELECT on referenced views
--          NOTE: For views, you may also need grants on their underlying
--          base tables. If these grants still fail, grant on the base tables
--          that back these views (check with: SELECT text FROM all_views
--          WHERE owner='APPS' AND view_name='<view_name>').
GRANT SELECT ON apps.fnd_flex_values_vl       TO ADAPTIVE;
GRANT SELECT ON apps.gl_cons_rollup_ranges_v  TO ADAPTIVE;
GRANT SELECT ON apps.gl_cons_segment_map_v    TO ADAPTIVE;

-- Step 0c: Grant CREATE MATERIALIZED VIEW privilege if not already granted
GRANT CREATE MATERIALIZED VIEW TO ADAPTIVE;

-- Step 1: (Optional) Create materialized view log tables for fast refresh.
--         If you do not need fast refresh, skip these and use COMPLETE refresh.

-- Step 2: Create the materialized view
CREATE MATERIALIZED VIEW ADAPTIVE.XXNAT_ADPT_TRIAL_BALANCE_MV
  BUILD IMMEDIATE
  REFRESH COMPLETE ON DEMAND
  AS
WITH
/* ----------------------------------------------------------------
   CTE 1: Pre-fetch allowed ledger IDs from access set once
   ---------------------------------------------------------------- */
allowed_ledgers AS (
    SELECT DISTINCT gasl.ledger_id
    FROM   apps.gl_access_sets      gas
    JOIN   apps.gl_access_set_ledgers gasl ON gas.access_set_id = gasl.access_set_id
    WHERE  gas.name = 'Sensory Primary Ledgers Set'
),
/* ----------------------------------------------------------------
   CTE 2: Account name lookup for COA 50348
   ---------------------------------------------------------------- */
acct_names_50348 AS (
    SELECT flex_value, description
    FROM   apps.fnd_flex_values_vl
    WHERE  flex_value_set_id = 1014870
),
/* ----------------------------------------------------------------
   CTE 3: Period start dates
   ---------------------------------------------------------------- */
period_dates AS (
    SELECT period_name, start_date
    FROM   apps.gl_periods
),
/* ----------------------------------------------------------------
   CTE 4: Primary ledger currency per secondary/ALC ledger
   ---------------------------------------------------------------- */
ledger_primary_ccy AS (
    SELECT glr.target_ledger_id,
           gl1.currency_code primary_currency
    FROM   apps.gl_ledger_relationships glr
    JOIN   apps.gl_ledgers              gl1 ON gl1.ledger_id = glr.primary_ledger_id
    WHERE  glr.application_id            = 101
    AND    glr.relationship_type_code    = 'SUBLEDGER'
    AND    glr.relationship_enabled_flag = 'Y'
),
/* ----------------------------------------------------------------
   CTE 5: COA 50349 account mapping (Ledger 2027)
   ---------------------------------------------------------------- */
acct_map_50349 AS (
    SELECT gcc2.segment3                child_segment3,
           MIN(gcrr.parent_flex_value)  parent_account
    FROM   apps.gl_cons_rollup_ranges_v  gcrr
    JOIN   apps.gl_cons_segment_map_v    gcsm ON gcsm.mapping_id     = gcrr.segment_map_id
                                              AND gcrr.parent_flex_value = gcsm.single_value
                                              AND gcrr.segment_map_type  = 'R'
    JOIN   apps.gl_coa_mappings          gcm  ON gcsm.mapping_id     = gcm.coa_mapping_id
    JOIN   apps.gl_code_combinations     gcc2 ON gcc2.chart_of_accounts_id = gcm.from_coa_id
                                              AND gcc2.segment3 BETWEEN gcrr.child_flex_value_low
                                                                    AND gcrr.child_flex_value_high
    GROUP BY gcc2.segment3
),
acct_names_50349 AS (
    SELECT am.child_segment3,
           am.parent_account,
           fv.description account_name
    FROM   acct_map_50349         am
    LEFT JOIN apps.fnd_flex_values_vl fv ON fv.flex_value = am.parent_account
),
/* ================================================================
   BRANCH 1: ALC / SECONDARY ledgers (USD converted balances)
   ================================================================ */
branch_alc AS (
    SELECT
        pd.start_date                                       PERIOD_YEAR,
        gcc.segment1                                        LEGALENTITY,
        gcc.segment2                                        SBU,
        gcc.segment3                                        ACCOUNT,
        gcc.segment4                                        DEPT,
        gcc.segment5                                        INTERCO,
        gcc.segment6                                        LOCAL,
        gcc.segment7                                        FUTURE,
        COALESCE(an.description, gcc.segment3)              ACCOUNT_NAME,
        gb.period_num                                       PERIOD,
        gb.period_year                                      YEAR,
        'USD'                                               CCY1,
        SUM(gb.begin_balance_dr_beq - gb.begin_balance_cr_beq)                              USD_BEGIN_BALANCE,
        SUM(gb.period_net_dr_beq    - gb.period_net_cr_beq)                                 USD_PERIOD_BAL,
        SUM(gb.begin_balance_dr_beq - gb.begin_balance_cr_beq)
            + SUM(gb.period_net_dr_beq - gb.period_net_cr_beq)                             USD_END_BALANCE,
        lpc.primary_currency                                CCY2,
        0                                                   LOCAL_BEGIN_BALANCE,
        0                                                   LOCAL_PERIOD_BAL,
        0                                                   LOCAL_END_BALANCE,
        gcc.code_combination_id
    FROM   apps.gl_balances          gb
    JOIN   apps.gl_code_combinations gcc ON gcc.code_combination_id = gb.code_combination_id
    JOIN   apps.gl_ledgers           gl  ON gl.ledger_id            = gb.ledger_id
    JOIN   allowed_ledgers           al  ON al.ledger_id            = gb.ledger_id
    LEFT JOIN acct_names_50348       an  ON an.flex_value            = gcc.segment3
    LEFT JOIN ledger_primary_ccy     lpc ON lpc.target_ledger_id    = gb.ledger_id
    LEFT JOIN period_dates           pd  ON pd.period_name           = gb.period_name
    WHERE  gl.ledger_category_code IN ('ALC', 'SECONDARY')
    AND    (gb.translated_flag = 'R' OR gb.translated_flag IS NULL)
    AND    gb.ledger_id NOT IN (2241, 2021, 2023, 2382, 2384)
    AND    gcc.chart_of_accounts_id = 50348
    GROUP BY
        gb.ledger_id, pd.start_date, gcc.segment1, gcc.segment2, gcc.segment3,
        gcc.segment4, gcc.segment5, gcc.segment6, gcc.segment7,
        an.description, gb.period_num, gb.period_year,
        lpc.primary_currency, gcc.code_combination_id
),
/* ================================================================
   BRANCH 2: PRIMARY ledgers (excl. 2027)
   ================================================================ */
branch_primary AS (
    SELECT
        pd.start_date                                       PERIOD_YEAR,
        gcc.segment1                                        LEGALENTITY,
        gcc.segment2                                        SBU,
        gcc.segment3                                        ACCOUNT,
        gcc.segment4                                        DEPT,
        gcc.segment5                                        INTERCO,
        gcc.segment6                                        LOCAL,
        gcc.segment7                                        FUTURE,
        COALESCE(an.description, gcc.segment3)              ACCOUNT_NAME,
        gb.period_num                                       PERIOD,
        gb.period_year                                      YEAR,
        'USD'                                               CCY1,
        CASE WHEN gb.ledger_id IN (2021, 2023, 2382, 2384)
             THEN SUM(gb.begin_balance_dr_beq - gb.begin_balance_cr_beq)
             ELSE 0 END                                     USD_BEGIN_BALANCE,
        CASE WHEN gb.ledger_id IN (2021, 2023, 2382, 2384)
             THEN SUM(gb.period_net_dr_beq - gb.period_net_cr_beq)
             ELSE 0 END                                     USD_PERIOD_BAL,
        CASE WHEN gb.ledger_id IN (2021, 2023, 2382, 2384)
             THEN SUM(gb.begin_balance_dr_beq - gb.begin_balance_cr_beq)
                  + SUM(gb.period_net_dr_beq  - gb.period_net_cr_beq)
             ELSE 0 END                                     USD_END_BALANCE,
        gl.currency_code                                    CCY2,
        SUM(gb.begin_balance_dr_beq - gb.begin_balance_cr_beq) LOCAL_BEGIN_BALANCE,
        SUM(gb.period_net_dr_beq    - gb.period_net_cr_beq)    LOCAL_PERIOD_BAL,
        SUM(gb.begin_balance_dr_beq - gb.begin_balance_cr_beq)
            + SUM(gb.period_net_dr_beq - gb.period_net_cr_beq) LOCAL_END_BALANCE,
        gcc.code_combination_id
    FROM   apps.gl_balances          gb
    JOIN   apps.gl_code_combinations gcc ON gcc.code_combination_id = gb.code_combination_id
    JOIN   apps.gl_ledgers           gl  ON gl.ledger_id            = gb.ledger_id
    JOIN   allowed_ledgers           al  ON al.ledger_id            = gb.ledger_id
    LEFT JOIN acct_names_50348       an  ON an.flex_value            = gcc.segment3
    LEFT JOIN period_dates           pd  ON pd.period_name           = gb.period_name
    WHERE  gl.ledger_category_code = 'PRIMARY'
    AND    gb.ledger_id NOT IN (2027)
    AND    gcc.chart_of_accounts_id = 50348
    GROUP BY
        pd.start_date, gcc.segment1, gcc.segment2, gcc.segment3,
        gcc.segment4, gcc.segment5, gcc.segment6, gcc.segment7,
        an.description, gb.period_num, gb.period_year,
        gl.currency_code, gcc.code_combination_id, gb.ledger_id
),
/* ================================================================
   BRANCH 3: Ledger 2027 (COA 50349 — mapped accounts, local only)
   ================================================================ */
branch_2027 AS (
    SELECT
        pd.start_date                                       PERIOD_YEAR,
        gcc.segment1                                        LEGALENTITY,
        gcc.segment2                                        SBU,
        am.parent_account                                   ACCOUNT,
        gcc.segment4                                        DEPT,
        gcc.segment5                                        INTERCO,
        gcc.segment6                                        LOCAL,
        gcc.segment7                                        FUTURE,
        am.account_name                                     ACCOUNT_NAME,
        gb.period_num                                       PERIOD,
        gb.period_year                                      YEAR,
        'USD'                                               CCY1,
        0                                                   USD_BEGIN_BALANCE,
        0                                                   USD_PERIOD_BAL,
        0                                                   USD_END_BALANCE,
        gl.currency_code                                    CCY2,
        SUM(gb.begin_balance_dr - gb.begin_balance_cr)      LOCAL_BEGIN_BALANCE,
        SUM(gb.period_net_dr    - gb.period_net_cr)         LOCAL_PERIOD_BAL,
        SUM(gb.begin_balance_dr - gb.begin_balance_cr)
            + SUM(gb.period_net_dr - gb.period_net_cr)     LOCAL_END_BALANCE,
        gcc.code_combination_id
    FROM   apps.gl_balances          gb
    JOIN   apps.gl_code_combinations gcc ON gcc.code_combination_id = gb.code_combination_id
    JOIN   apps.gl_ledgers           gl  ON gl.ledger_id            = gb.ledger_id
    JOIN   allowed_ledgers           al  ON al.ledger_id            = gb.ledger_id
    LEFT JOIN acct_names_50349       am  ON am.child_segment3        = gcc.segment3
    LEFT JOIN period_dates           pd  ON pd.period_name           = gb.period_name
    WHERE  gl.ledger_category_code = 'PRIMARY'
    AND    gb.translated_flag IS NULL
    AND    gb.ledger_id = 2027
    AND    gcc.chart_of_accounts_id = 50349
    GROUP BY
        pd.start_date, gcc.segment1, gcc.segment2, am.parent_account,
        gcc.segment4, gcc.segment5, gcc.segment6, gcc.segment7,
        am.account_name, gb.period_num, gb.period_year,
        gb.currency_code, gl.currency_code, gcc.code_combination_id
),
/* ================================================================
   Combine all branches
   ================================================================ */
combined AS (
    SELECT * FROM branch_alc
    UNION ALL
    SELECT * FROM branch_primary
    UNION ALL
    SELECT * FROM branch_2027
),
/* ================================================================
   Final aggregation
   ================================================================ */
aggregated AS (
    SELECT
        PERIOD_YEAR,
        LEGALENTITY,
        SBU,
        ACCOUNT,
        DEPT,
        INTERCO,
        LOCAL,
        FUTURE,
        ACCOUNT_NAME,
        PERIOD,
        YEAR,
        CCY1  GLOBAL_CURRENCY,
        SUM(USD_BEGIN_BALANCE)   USD_BEGIN_BALANCE,
        SUM(USD_PERIOD_BAL)      USD_PERIOD_BAL,
        SUM(USD_END_BALANCE)     USD_END_BALANCE,
        CCY2  LOCAL_CURRENCY,
        SUM(LOCAL_BEGIN_BALANCE) LOCAL_BEGIN_BALANCE,
        SUM(LOCAL_PERIOD_BAL)    LOCAL_PERIOD_BAL,
        SUM(LOCAL_END_BALANCE)   LOCAL_END_BALANCE
    FROM   combined
    GROUP BY
        PERIOD_YEAR, LEGALENTITY, SBU, ACCOUNT, DEPT, INTERCO,
        LOCAL, FUTURE, ACCOUNT_NAME, PERIOD, YEAR, CCY1, CCY2
)
/* ================================================================
   Outer SELECT — apply account name overrides and build ACCOUNT key
   ================================================================ */
SELECT
    PERIOD_YEAR                                         QUERY_DATE,
    LEGALENTITY,
    SBU,
    ACCOUNT                                             NATURAL_ACCOUNT,
    DEPT,
    INTERCO,
    LOCAL,
    FUTURE,
    LEGALENTITY||'.'||SBU||'.'||ACCOUNT||'.'||DEPT||'.'||INTERCO||'.'||LOCAL||'.'||FUTURE  ACCOUNT,
    DECODE(ACCOUNT,
        '101100', 'Cash - Operating(CAD)',
        '101200', 'Cash - Operating(USD)',
        '101800', 'Marketable Securities',
        '131100', 'Inventory - Reserve FG',
        ACCOUNT_NAME
    )                                                   ACCOUNT_NAME,
    PERIOD,
    YEAR,
    GLOBAL_CURRENCY,
    USD_BEGIN_BALANCE,
    USD_PERIOD_BAL,
    USD_END_BALANCE,
    LOCAL_CURRENCY,
    LOCAL_BEGIN_BALANCE,
    LOCAL_PERIOD_BAL,
    LOCAL_END_BALANCE
FROM aggregated;

-- Step 3: Create indexes on the materialized view for query performance
CREATE INDEX ADAPTIVE.XXNAT_ADPT_TB_MV_PERIOD_IDX
    ON ADAPTIVE.XXNAT_ADPT_TRIAL_BALANCE_MV (YEAR, PERIOD);

CREATE INDEX ADAPTIVE.XXNAT_ADPT_TB_MV_ACCOUNT_IDX
    ON ADAPTIVE.XXNAT_ADPT_TRIAL_BALANCE_MV (NATURAL_ACCOUNT);

CREATE INDEX ADAPTIVE.XXNAT_ADPT_TB_MV_ENTITY_IDX
    ON ADAPTIVE.XXNAT_ADPT_TRIAL_BALANCE_MV (LEGALENTITY, SBU);

-- Step 4: Gather statistics after initial build
BEGIN
    DBMS_STATS.GATHER_TABLE_STATS(
        ownname => 'ADAPTIVE',
        tabname => 'XXNAT_ADPT_TRIAL_BALANCE_MV'
    );
END;
/

-- Step 5 (Optional): Schedule automatic daily refresh at 2 AM
BEGIN
    DBMS_SCHEDULER.CREATE_JOB(
        job_name        => 'ADAPTIVE.XXNAT_ADPT_TB_MV_REFRESH',
        job_type        => 'PLSQL_BLOCK',
        job_action      => 'BEGIN DBMS_MVIEW.REFRESH(''ADAPTIVE.XXNAT_ADPT_TRIAL_BALANCE_MV'', ''C''); END;',
        start_date      => SYSTIMESTAMP,
        repeat_interval => 'FREQ=DAILY;BYHOUR=2;BYMINUTE=0;BYSECOND=0',
        enabled         => TRUE,
        comments        => 'Daily complete refresh of Trial Balance MV'
    );
END;
/

-- Manual refresh command (run anytime you need fresh data):
-- EXEC DBMS_MVIEW.REFRESH('ADAPTIVE.XXNAT_ADPT_TRIAL_BALANCE_MV', 'C');
