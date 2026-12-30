/* ============================================================================
   11 Data Metric Function Library - reference only
   ----------------------------------------------------------------------------
   Snowflake's built-in DMFs in SNOWFLAKE.CORE cover generic quality: nulls,
   blanks, duplicates, uniqueness, freshness, row count, referential integrity.
   Use those first. Every one you write yourself is one you have to maintain.

   These example definitions are not part of the on-demand DEV pilot.

   TWO CONSTRAINTS THAT SHAPE EVERYTHING BELOW
   -------------------------------------------
   1. These examples use one TABLE(...) argument. Snowflake supports multiple
      table arguments, not scalar arguments. Keep thresholds outside the DMF.
      See templates/custom_dmf.sql for a reference pattern.

   2. A DMF body cannot call non-deterministic functions. CURRENT_TIMESTAMP and
      CURRENT_DATE fail to compile. Use
      SNOWFLAKE.CORE.DATA_METRIC_SCHEDULED_TIME(), which also makes results
      reproducible if an evaluation is replayed.

   A PRINCIPLE WORTH FOLLOWING: MEASURE, DO NOT JUDGE
   --------------------------------------------------
   Prefer a DMF that returns a measurement over one that returns a verdict.

     Weaker:  "count of rows older than 3 days"  — 3 is now baked into the
              metric, identical for every object, and invisible in config.
     Better:  "age in days of the oldest row"    — the threshold lives in
              MONITOR_CONFIG, where it can be calibrated per object, tuned by
              whoever owns the data, and seen by everyone.

   The framework compares a measured value against a per-monitor threshold, so a
   measuring DMF is strictly more useful. Prefer it unless the judgement is
   genuinely universal, as with a malformed email address.

   AUTHORING NOTES
   ---------------
   * The body must return one deterministic NUMBER scalar.
   * Regex literals use [.] rather than \. — dollar-quoted bodies do not process
     backslash escapes, and the wrong form fails silently rather than loudly.
   ============================================================================ */

USE ROLE      IDENTIFIER($DQ_OWNER_ROLE);
USE WAREHOUSE IDENTIFIER($DQ_WH);
USE DATABASE  IDENTIFIER($DQ_DB);
USE SCHEMA    IDENTIFIER($DQ_SCHEMA_NAME);

SET DQ_SCHEMA_FQN = $DQ_DB || '.' || $DQ_SCHEMA_NAME;


/* ===========================================================================
   VALIDITY
   =========================================================================== */

/* An email that will actually deliver. This is one of the few cases where
   baking in the judgement is right: the definition of a malformed address does
   not vary by organisation.

   NULLs are excluded deliberately. Absence is a completeness problem and
   SNOWFLAKE.CORE.NULL_COUNT already owns it; double-counting the same rows
   under two rules makes a health score meaningless. */
CREATE OR REPLACE DATA METRIC FUNCTION DMF_INVALID_EMAIL_COUNT(
    arg_t TABLE(arg_email VARCHAR)
)
RETURNS NUMBER
COMMENT = 'Count of non-NULL values that are not a deliverable email address'
AS
$$
    SELECT COUNT(*)
    FROM arg_t
    WHERE arg_email IS NOT NULL
      AND TRIM(arg_email) <> ''
      AND NOT REGEXP_LIKE(TRIM(arg_email), '^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9-]+([.][a-zA-Z0-9-]+)*[.][a-zA-Z]{2,}$')
$$;


/* ===========================================================================
   ACCURACY — cross-column arithmetic

   SNOWFLAKE.CORE has no multi-column metric, so this is where custom DMFs earn
   their keep. Note the signature: several columns inside ONE TABLE argument.
   Attach order must match the declared order — get it wrong and the metric is
   silently meaningless rather than an error.
   =========================================================================== */

/* Three amounts that must reconcile: c = a - b.
   Contains no business meaning — works for gross/fee/net, budget/spent/
   remaining, requested/adjustment/approved, or anything else of that shape.

   The one-cent tolerance is a rounding constant rather than a business rule,
   which is why it is acceptable to bake in. Anything larger than a cent is a
   defect in the arithmetic, not a floating-point artefact. */
CREATE OR REPLACE DATA METRIC FUNCTION DMF_AMOUNT_RECONCILIATION_COUNT(
    arg_t TABLE(arg_gross NUMBER, arg_fee NUMBER, arg_net NUMBER)
)
RETURNS NUMBER
COMMENT = 'Count of rows where the third amount <> first minus second, beyond a one-cent tolerance'
AS
$$
    SELECT COUNT(*)
    FROM arg_t
    WHERE arg_gross IS NOT NULL
      AND arg_fee   IS NOT NULL
      AND arg_net   IS NOT NULL
      AND ABS(arg_net - (arg_gross - arg_fee)) > 0.01
$$;

/* Rows whose variance is materially positive.

   Contains no business meaning — attach it wherever a variance column should
   never be positive: approved minus requested, actual minus budget, received
   minus expected.

   The 0.01 is a rounding tolerance rather than a business rule, which is why it
   is acceptable to bake in. */
CREATE OR REPLACE DATA METRIC FUNCTION DMF_POSITIVE_VARIANCE_COUNT(
    arg_t TABLE(arg_variance NUMBER)
)
RETURNS NUMBER
COMMENT = 'Count of rows with a materially positive variance'
AS
$$
    SELECT COUNT(*)
    FROM arg_t
    WHERE arg_variance IS NOT NULL
      AND arg_variance > 0.01
$$;


/* ===========================================================================
   TIMELINESS
   =========================================================================== */

/* Age in days of the OLDEST row, by whichever timestamp column you attach.

   Distinct from SNOWFLAKE.CORE.FRESHNESS, which measures the newest row and so
   answers "did anything arrive recently". This answers "is anything rotting",
   which is the question when a pipeline updates some rows and quietly stops
   updating others.

   Measures rather than judges: no staleness window is baked in. Set the
   acceptable age per object in MONITOR_CONFIG, where a daily-loaded table and
   an hourly one can legitimately differ.

   DATA_METRIC_SCHEDULED_TIME() is used because CURRENT_TIMESTAMP cannot appear
   in a DMF body. */
CREATE OR REPLACE DATA METRIC FUNCTION DMF_MAX_RECORD_AGE_DAYS(
    arg_t TABLE(arg_ts TIMESTAMP_LTZ)
)
RETURNS NUMBER
COMMENT = 'Age in days of the oldest non-NULL timestamp; threshold decides what is too old'
AS
$$
    SELECT COALESCE(
             DATEDIFF('day', MIN(arg_ts), SNOWFLAKE.CORE.DATA_METRIC_SCHEDULED_TIME()),
             0
           )
    FROM arg_t
    WHERE arg_ts IS NOT NULL
$$;


/* ===========================================================================
   Grants

   DMFs are functions, so USAGE ON ALL FUNCTIONS covers them. FUTURE is granted
   too, so DMFs you add later are usable without re-running this.
   =========================================================================== */
GRANT USAGE ON ALL    FUNCTIONS IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_OWNER_ROLE);
GRANT USAGE ON FUTURE FUNCTIONS IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_OWNER_ROLE);
GRANT USAGE ON ALL    FUNCTIONS IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_ENGINEER_ROLE);
GRANT USAGE ON FUTURE FUNCTIONS IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_ENGINEER_ROLE);

SELECT 'DMF library created in ' || $DQ_SCHEMA_FQN AS status;
