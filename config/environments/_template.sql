/* ============================================================================
   Environment configuration — TEMPLATE
   ----------------------------------------------------------------------------
   Wider-framework reference, not a runnable pilot config. P1-P3 in
   docs/COCO_PLAYBOOK.html use only applicable settings and a fail-closed
   session guard. Keep resolved settings untracked. An environment label and
   a printed bootstrap result do not enforce the expected DEV context.
   ============================================================================ */


/* ---------------------------------------------------------------------------
   1. IDENTITY OF THIS ENVIRONMENT
   Used in alert subject lines and the app header so nobody mistakes DEV for
   PROD. Free text.
   --------------------------------------------------------------------------- */
SET DQ_ENV_LABEL = '<<approved DEV label>>';


/* ---------------------------------------------------------------------------
   2. WHERE THE CONTROL PLANE LIVES
   The database and schema that hold the framework's own tables, views,
   procedures and custom DMFs. This does NOT have to be the database your data
   lives in — in most real deployments it is a separate governance database.
   --------------------------------------------------------------------------- */
SET DQ_DB           = '<<control plane database>>';
SET DQ_SCHEMA_NAME  = '<<control plane schema, e.g. DQ>>';


/* ---------------------------------------------------------------------------
   3. COMPUTE
   DQ_WH runs the framework's own procedures, tasks and app queries.
   Serverless DMF evaluation does NOT use this warehouse — Snowflake bills that
   separately — so this can be small.
   --------------------------------------------------------------------------- */
SET DQ_WH = '<<warehouse name>>';


/* ---------------------------------------------------------------------------
   3b. ORCHESTRATION CADENCE (not used in the pilot)
   How often the framework's own evaluation cycle runs. This is not the same as
   DMF evaluation cadence (that is per-object, set from MONITOR_CONFIG.schedule);
   this is how often results are snapshotted, thresholds applied, and issues
   opened or closed.

   There is no point running this faster than your DMFs are evaluated, or faster
   than your data actually loads. A frequent cycle on daily-loaded data just
   re-reads the same measurements. Review any future cadence separately.

   Include an explicit timezone in the CRON form; the default is UTC, which is
   rarely what someone reading a 6am report expects.
   --------------------------------------------------------------------------- */
SET DQ_CYCLE_SCHEDULE     = '<<e.g. 60 MINUTE>>';
SET DQ_SCORECARD_SCHEDULE = '<<e.g. USING CRON 0 6 * * * America/New_York>>';


/* ---------------------------------------------------------------------------
   4. ROLES
   Use existing dedicated DEV roles. See docs/PRIVILEGE_MODEL.md for the
   separation between builder, steward, and leadership access.
   --------------------------------------------------------------------------- */
SET DQ_OWNER_ROLE    = '<<owns the framework; attaches and detaches DMFs>>';
SET DQ_ENGINEER_ROLE = '<<authors rules and registers monitors>>';
SET DQ_STEWARD_ROLE  = '<<reviews issues and records remediation>>';


/* ---------------------------------------------------------------------------
   5. NOTIFICATION
   The pilot installs no alert or outbound path. A blank integration here
   does not disable delivery configured in an existing alert row.
   --------------------------------------------------------------------------- */
SET DQ_NOTIFICATION_INTEGRATION = '';
SET DQ_ALERT_RECIPIENT          = '';


/* ---------------------------------------------------------------------------
   6. STREAMLIT
   Reference settings only. Leaving them blank does not select a runtime.
   Build a separate app and choose its runtime in P9.
   --------------------------------------------------------------------------- */
SET DQ_COMPUTE_POOL                = '';
SET DQ_EXTERNAL_ACCESS_INTEGRATION = '';


/* ---------------------------------------------------------------------------
   7. CHANGE CONTROL POSTURE
   FIELD_POLICY describes intended GIT, APP, or EITHER changes. It is not
   consistently enforced in the reference app. The pilot exposes no monitor
   editing surface or direct write grants to viewers.
   --------------------------------------------------------------------------- */
SET DQ_FIELD_POLICY_DEFAULT = 'GIT';


SELECT 'Configuration variables set for ' || $DQ_ENV_LABEL AS status;
