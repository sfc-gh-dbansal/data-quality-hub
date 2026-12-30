/* ============================================================================
   TEMPLATE - custom Data Metric Function reference only
   ----------------------------------------------------------------------------
   Custom DMFs and native attachment are outside the DEV pilot. For future
   approved work, review placeholders, privileges, and cost. Check whether a
   built-in already covers the need:

       SHOW DATA METRIC FUNCTIONS IN SCHEMA SNOWFLAKE.CORE;

   Write a custom DMF when the rule is conditional, spans columns, or encodes
   business meaning. Not when a built-in nearly does the job.
   ============================================================================ */

USE ROLE      IDENTIFIER($DQ_OWNER_ROLE);
USE WAREHOUSE IDENTIFIER($DQ_WH);
USE DATABASE  IDENTIFIER($DQ_DB);
USE SCHEMA    IDENTIFIER($DQ_SCHEMA_NAME);


/* ===========================================================================
   THE FIVE RULES THAT WILL BITE YOU

   1. USE TABLE ARGUMENTS.
      This example uses one TABLE(col1 TYPE, col2 TYPE, ...) argument.
      Multiple table arguments are supported; scalar ones are not. Keep
      thresholds in MONITOR_CONFIG instead of passing them at attach time.

   2. NO NON-DETERMINISTIC FUNCTIONS.
      CURRENT_TIMESTAMP, CURRENT_DATE, RANDOM and friends fail at CREATE time
      with "Data metric function body cannot refer to the non-deterministic
      function". Use SNOWFLAKE.CORE.DATA_METRIC_SCHEDULED_TIME(), which returns
      the scheduled evaluation time and makes replayed evaluations reproducible.

   3. RETURN NUMBER.
      The function returns one deterministic NUMBER scalar.

   4. BACKSLASHES ARE LITERAL INSIDE $$ ... $$.
      Write [.] not \. in a regex. The escaped form does not error — it just
      matches something different, so the metric is silently wrong. This is the
      single easiest way to ship a broken check that looks fine.

   5. MULTI-COLUMN ATTACH ORDER IS POSITIONAL.
      ON (a, b) against TABLE(arg_x, arg_y) binds a→arg_x, b→arg_y. Get the
      order wrong and it compiles, runs, and returns a meaningless number. There
      is no error. Always verify by invoking directly against real data before
      attaching — step 2 below.
   =========================================================================== */


/* ===========================================================================
   STEP 1 — MEASURE FIRST, THRESHOLD SECOND

   Before writing anything, find out what the current value actually is. A check
   whose threshold was guessed is a check that fails constantly, and a monitor
   that always fails gets ignored inside a fortnight.

   Run the equivalent logic as a plain query first:

       SELECT COUNT(*) FROM <your table> WHERE <your condition>;

   If that number is large and the data is correct, your rule is wrong, not the
   data. Find that out now rather than after you have attached it and alerted
   somebody.
   =========================================================================== */


/* ===========================================================================
   STEP 2 — WRITE AND VERIFY IT

   Prefer a metric that MEASURES over one that JUDGES. "Age of the oldest row"
   beats "count of rows older than three days", because the threshold then lives
   in MONITOR_CONFIG where it can be calibrated per object and seen by everyone.
   =========================================================================== */

CREATE DATA METRIC FUNCTION <DMF_YOUR_METRIC_NAME>(
    /* Name the columns arg_* to keep them distinct from real column names. */
    arg_t TABLE(arg_<first> <TYPE>  /* , arg_<second> <TYPE> */)
)
RETURNS NUMBER
COMMENT = '<One line a steward can understand without reading the SQL>'
AS
$$
    SELECT COUNT(*)
    FROM arg_t
    /* Exclude NULLs unless absence IS the defect you are measuring.
       SNOWFLAKE.CORE.NULL_COUNT already reports those rows, and two rules
       firing on the same row makes every health score overstate the problem. */
    WHERE arg_<first> IS NOT NULL
      AND <your condition>
$$;


/* --- Verify it before attaching anything ---------------------------------
   Where direct invocation is supported, it does not create an association.
   Use an approved warehouse and target to verify argument order and logic.

   Single column:
       SELECT <DMF_YOUR_METRIC_NAME>(SELECT <col> FROM <db>.<schema>.<table>);

   Multi-column — order must match the declared signature:
       SELECT <DMF_YOUR_METRIC_NAME>(SELECT <col_a>, <col_b> FROM <db>.<schema>.<table>);

   Then sanity-check against the plain query from step 1. If the two disagree,
   the DMF is wrong. Also invoke it against a table you KNOW is clean and
   confirm you get zero — a metric that never returns zero is not measuring
   what you think.
   ------------------------------------------------------------------------ */


/* ===========================================================================
   STEP 3 — REGISTER IT AS A RULE

   Registering is separate from attaching on purpose: a rule can be reviewed
   before it starts incurring evaluation cost.

   Do not enable row drill-down in the pilot. A stored predicate or projection
   is not an access boundary. The reference app can read full rows.
   =========================================================================== */

INSERT INTO RULE_LIBRARY (
    rule_id, rule_name, metric_database, metric_schema, metric_name,
    rule_scope, rule_category, is_custom,
    default_operator, default_threshold, default_severity,
    description, remediation_hint,
    supports_metric_scan, drill_down_predicate, drill_down_projection
)
SELECT
    '<RULE_ID>',
    '<Human readable rule name>',
    $DQ_DB,                        -- custom DMFs live in the control plane
    $DQ_SCHEMA_NAME,
    '<DMF_YOUR_METRIC_NAME>',
    '<COLUMN | TABLE | MULTI_COLUMN>',
    '<COMPLETENESS | VALIDITY | UNIQUENESS | FRESHNESS | VOLUME | CONSISTENCY | INTEGRITY | ACCURACY>',
    TRUE,
    '<=',                          -- operator applied to the measured value
    <threshold from step 1>,       -- calibrated, not guessed
    '<CRITICAL | HIGH | MEDIUM | LOW>',
    '<What this measures>',
    '<What the steward should DO when it fires — the most valuable field here>',
    FALSE,
    NULL,
    NULL;


/* ===========================================================================
   STEP 4 - REVIEW ANY FUTURE NATIVE ATTACHMENT SEPARATELY

   Registration and attachment are different operations. See docs/EXTENDING.md
   for the exact contracts and reference limits. Confirm actual association and
   result identity before claiming a native check ran.

   DEFINITION OF DONE for a monitor:
     * threshold measured, not guessed
     * a named steward who knows they own it
     * business context explaining why anyone should care
     * a remediation hint saying what to do
     * one full cycle worked end to end in a non-production environment
   =========================================================================== */
