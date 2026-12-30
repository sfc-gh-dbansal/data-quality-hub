/* ============================================================================
   10 DQ Control Plane - reference only
   ----------------------------------------------------------------------------
   Adapt only the definitions needed for the DEV pilot; see P3 in
   docs/COCO_PLAYBOOK.html. Omit broad coverage, alerts, and grants. Metadata
   does not replace a target allowlist or authorization check.

   DESIGN PRINCIPLES
   -----------------
   * RULE_LIBRARY is the catalogue of *what can be checked* (reusable).
   * MONITOR_CONFIG is the binding of a rule to an object (+ column, threshold,
     schedule, severity, steward, SLA). This is the single source of truth.
   * ISSUE_LOG is mutable current state, with a defined status lifecycle.
   * REMEDIATION_LOG is append-only. ISSUE_LOG can be rebuilt from it.
   * DMF_RESULT_HISTORY decouples the app from SNOWFLAKE.LOCAL, giving us
     retention and avoiding per-steward grants on the SNOWFLAKE database.
   * Vocabulary is data. Domains, layers, naming conventions and monitored
     scopes are rows, not enums in code, because every organisation's are
     different and the framework must not assume ours.
   ============================================================================ */

USE ROLE      IDENTIFIER($DQ_OWNER_ROLE);
USE WAREHOUSE IDENTIFIER($DQ_WH);
USE DATABASE  IDENTIFIER($DQ_DB);
USE SCHEMA    IDENTIFIER($DQ_SCHEMA_NAME);


/* ===========================================================================
   0. ENVIRONMENT VOCABULARY
   The framework ships these tables empty and deliberately seeds nothing. An
   empty DOMAIN_REGISTRY means "this deployment has not told us its domains
   yet", which is honest. A pre-seeded one would mean "we assumed yours look
   like our demo", which is how a blueprint becomes a straitjacket.
   =========================================================================== */

/* --- Key/value settings -------------------------------------------------
   Anything the app needs to know about this deployment that is not a name
   resolvable from the session. Seeded from the environment config below.
   ------------------------------------------------------------------------ */
CREATE TABLE IF NOT EXISTS DQ_SETTINGS (
    setting_key    VARCHAR       NOT NULL,
    setting_value  VARCHAR,
    description    VARCHAR,
    updated_at     TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
    updated_by     VARCHAR       DEFAULT CURRENT_USER(),
    CONSTRAINT pk_dq_settings PRIMARY KEY (setting_key)
)
COMMENT = 'Deployment-level settings the app reads at runtime';

/* --- Domain registry ----------------------------------------------------
   A domain is whatever unit of ownership makes sense here: a source system, a
   business area, a subject area, a subsidiary. The framework does not care
   which, only that issues can be grouped and assigned by it.
   ------------------------------------------------------------------------ */
CREATE TABLE IF NOT EXISTS DOMAIN_REGISTRY (
    domain_code       VARCHAR       NOT NULL,
    domain_name       VARCHAR       NOT NULL,
    source_system     VARCHAR       COMMENT 'Originating system, shown to the steward',
    ingestion_path    VARCHAR       COMMENT 'How data arrives — the pipeline a steward would chase',
    owning_team       VARCHAR,
    display_order     NUMBER        DEFAULT 100,
    is_active         BOOLEAN       DEFAULT TRUE,
    created_at        TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
    CONSTRAINT pk_domain_registry PRIMARY KEY (domain_code)
)
COMMENT = 'The domains this deployment groups quality by — replaces any hard-coded domain list';

/* --- Naming conventions -------------------------------------------------
   Replaces prefix-matching logic that was previously compiled into the app.
   When a monitor is registered without an explicit domain, these patterns
   infer one. Highest priority wins; ties break on longest pattern.
   ------------------------------------------------------------------------ */
CREATE TABLE IF NOT EXISTS NAMING_CONVENTION (
    convention_id   VARCHAR       NOT NULL,
    match_type      VARCHAR       NOT NULL COMMENT 'PREFIX | SUFFIX | CONTAINS | REGEX | SCHEMA',
    match_value     VARCHAR       NOT NULL,
    implies_domain  VARCHAR       COMMENT 'FK to DOMAIN_REGISTRY.domain_code',
    implies_layer   VARCHAR       COMMENT 'FK to LAYER_REGISTRY.layer_code',
    priority        NUMBER        DEFAULT 100 COMMENT 'Lower number evaluated first',
    is_active       BOOLEAN       DEFAULT TRUE,
    notes           VARCHAR,
    CONSTRAINT pk_naming_convention PRIMARY KEY (convention_id)
)
COMMENT = 'Object naming patterns and what they imply — makes domain inference configuration, not code';

/* --- Layer registry ----------------------------------------------------
   Most deployments use a medallion pattern, but not all, and not always with
   those names. The framework treats a layer as an ordered label with no
   built-in meaning.
   ------------------------------------------------------------------------ */
CREATE TABLE IF NOT EXISTS LAYER_REGISTRY (
    layer_code     VARCHAR       NOT NULL,
    layer_name     VARCHAR       NOT NULL,
    display_order  NUMBER        DEFAULT 100 COMMENT 'Ascending from rawest to most refined',
    description    VARCHAR,
    is_active      BOOLEAN       DEFAULT TRUE,
    CONSTRAINT pk_layer_registry PRIMARY KEY (layer_code)
)
COMMENT = 'The processing layers of this deployment — replaces any hard-coded BRONZE/SILVER/GOLD list';

/* --- Monitored scope ---------------------------------------------------
   Which databases and schemas this framework considers in scope. Drives
   coverage-gap analysis: an object inside a declared scope with no monitors is
   a gap, an object outside it is simply not our concern.

   Deliberately multi-database. In most real deployments the control plane
   lives in a governance database while the data it watches does not.
   ------------------------------------------------------------------------ */
CREATE TABLE IF NOT EXISTS MONITORED_SCOPE (
    scope_id         VARCHAR       NOT NULL,
    scope_database   VARCHAR       NOT NULL,
    scope_schema     VARCHAR       COMMENT 'NULL means every schema in the database',
    layer_code       VARCHAR       COMMENT 'Layer these objects belong to, if any',
    domain_code      VARCHAR       COMMENT 'Default domain for objects here, if any',
    include_tables         BOOLEAN DEFAULT TRUE,
    include_views          BOOLEAN DEFAULT FALSE,
    include_dynamic_tables BOOLEAN DEFAULT TRUE,
    is_active        BOOLEAN       DEFAULT TRUE,
    notes            VARCHAR,
    CONSTRAINT pk_monitored_scope PRIMARY KEY (scope_id)
)
COMMENT = 'Databases and schemas in scope for coverage analysis — may span many databases';

/* --- Field policy ------------------------------------------------------
   Governs which configuration fields a steward may change in the app versus
   which must go through git and a promotion.

   The framework holds no opinion on where the line falls. Rows here are
   explicit overrides; anything without a row falls back to the deployment
   default recorded in DQ_SETTINGS, which the environment config must state.
   ------------------------------------------------------------------------ */
CREATE TABLE IF NOT EXISTS FIELD_POLICY (
    policy_id         VARCHAR       NOT NULL,
    target_table      VARCHAR       NOT NULL COMMENT 'e.g. MONITOR_CONFIG',
    field_name        VARCHAR       NOT NULL,
    change_control    VARCHAR       NOT NULL COMMENT 'GIT | APP | EITHER',
    requires_reason   BOOLEAN       DEFAULT FALSE COMMENT 'Force a note into REMEDIATION_LOG on change',
    rationale         VARCHAR,
    is_active         BOOLEAN       DEFAULT TRUE,
    CONSTRAINT pk_field_policy PRIMARY KEY (policy_id)
)
COMMENT = 'Per-field change control — explicit rows override the deployment default';


/* ===========================================================================
   1. REFERENCE / CONFIGURATION
   =========================================================================== */

/* --- Stewards ------------------------------------------------------------ */
CREATE TABLE IF NOT EXISTS STEWARD (
    steward_id      VARCHAR       NOT NULL,
    steward_name    VARCHAR       NOT NULL,
    email           VARCHAR,
    slack_handle    VARCHAR,
    role_title      VARCHAR,
    domain          VARCHAR       COMMENT 'Primary domain of ownership — FK to DOMAIN_REGISTRY.domain_code',
    snowflake_user  VARCHAR       COMMENT 'Maps CURRENT_USER() to a steward for auto-filtering in the app',
    is_active       BOOLEAN       DEFAULT TRUE,
    created_at      TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
    CONSTRAINT pk_steward PRIMARY KEY (steward_id)
)
COMMENT = 'Data steward directory — who owns which domain';

/* --- Rule library --------------------------------------------------------
   A rule is a reusable definition: which DMF to run, what it means, how to
   judge the result, and how to fix it. Both Snowflake system DMFs
   (SNOWFLAKE.CORE.*) and custom DMFs in this control plane live here, as do
   any DMFs that already existed in the account before this framework was
   installed.
   ------------------------------------------------------------------------ */
CREATE TABLE IF NOT EXISTS RULE_LIBRARY (
    rule_id             VARCHAR       NOT NULL,
    rule_name           VARCHAR       NOT NULL,
    metric_database     VARCHAR       NOT NULL COMMENT 'SNOWFLAKE for system DMFs; the control plane database for custom ones',
    metric_schema       VARCHAR       NOT NULL COMMENT 'CORE for system DMFs; the control plane schema for custom ones',
    metric_name         VARCHAR       NOT NULL,
    rule_scope          VARCHAR       NOT NULL COMMENT 'TABLE | COLUMN | MULTI_COLUMN',
    rule_category       VARCHAR       NOT NULL COMMENT 'Quality dimension — align to your own taxonomy if you have one',
    is_custom           BOOLEAN       DEFAULT FALSE,
    is_imported         BOOLEAN       DEFAULT FALSE COMMENT 'Discovered in the account rather than created by this framework',
    default_operator    VARCHAR       DEFAULT '<=' COMMENT 'Comparison applied to the measured value: <= < = >= > !=',
    default_threshold   FLOAT         DEFAULT 0,
    default_severity    VARCHAR       DEFAULT 'MEDIUM' COMMENT 'CRITICAL | HIGH | MEDIUM | LOW',
    description         VARCHAR,
    remediation_hint    VARCHAR       COMMENT 'Shown to the steward in the app when this rule fires',
    /* Drill-down support: how the app shows the steward the actual bad rows.
       System DMFs support SYSTEM$DATA_METRIC_SCAN, which returns offending rows
       directly. Custom DMFs do not, so they carry an equivalent predicate that
       the app substitutes into a SELECT against the monitored object. */
    supports_metric_scan BOOLEAN      DEFAULT FALSE,
    drill_down_predicate VARCHAR      COMMENT 'WHERE clause for custom rules; {col} is replaced with the monitored column',
    drill_down_projection VARCHAR     COMMENT 'Columns the drill-down may return. NULL means all — set this where the object holds sensitive data',
    is_active           BOOLEAN       DEFAULT TRUE,
    created_at          TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
    created_by          VARCHAR       DEFAULT CURRENT_USER(),
    CONSTRAINT pk_rule_library PRIMARY KEY (rule_id)
)
COMMENT = 'Catalogue of reusable data quality rules (system, custom and imported DMFs)';

/* --- Monitor config -----------------------------------------------------
   The binding table. One row = one rule applied to one object (optionally one
   column) with its own threshold, schedule, severity, steward and SLA.
   ------------------------------------------------------------------------ */
CREATE TABLE IF NOT EXISTS MONITOR_CONFIG (
    monitor_id          VARCHAR       NOT NULL,
    rule_id             VARCHAR       NOT NULL,
    target_database     VARCHAR       NOT NULL,
    target_schema       VARCHAR       NOT NULL,
    target_object       VARCHAR       NOT NULL,
    target_object_type  VARCHAR       DEFAULT 'TABLE' COMMENT 'TABLE | VIEW | DYNAMIC TABLE',
    target_column       VARCHAR       COMMENT 'NULL for table-scoped rules',
    target_arguments    VARCHAR       COMMENT 'Extra DMF args, e.g. reference table for referential integrity',
    /* Snowflake supports associating a DMF at SCHEMA level as well as at TABLE
       level. At any real scale, schema-level association is the difference
       between a handful of config rows and one per table. Attachment procedures
       must treat the two as mutually exclusive for a given object, or the same
       check is evaluated — and billed — twice. */
    monitor_scope       VARCHAR       DEFAULT 'TABLE' COMMENT 'TABLE | SCHEMA — level at which the DMF is associated',
    is_imported         BOOLEAN       DEFAULT FALSE COMMENT 'Adopted from an attachment that already existed in the account',
    schedule            VARCHAR       DEFAULT '60 MINUTE'
                                      COMMENT 'Snowflake DATA_METRIC_SCHEDULE: "n MINUTE" | "USING CRON ..." | "TRIGGER_ON_CHANGES"',
    threshold_operator  VARCHAR       DEFAULT '<=',
    threshold_value     FLOAT         DEFAULT 0,
    severity            VARCHAR       DEFAULT 'MEDIUM',
    domain              VARCHAR       COMMENT 'FK to DOMAIN_REGISTRY.domain_code',
    layer               VARCHAR       COMMENT 'FK to LAYER_REGISTRY.layer_code',
    steward_id          VARCHAR,
    sla_hours           NUMBER        DEFAULT 24 COMMENT 'Hours to remediate before SLA breach',
    business_context    VARCHAR       COMMENT 'Why this check matters — shown to the steward',
    is_enabled          BOOLEAN       DEFAULT TRUE  COMMENT 'Logical on/off for evaluation',
    is_attached         BOOLEAN       DEFAULT FALSE COMMENT 'Whether the DMF is physically attached in Snowflake',
    attached_at         TIMESTAMP_LTZ,
    reference_id        VARCHAR       COMMENT 'Snowflake REF_ID once attached, links back to DMF results',
    created_at          TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
    created_by          VARCHAR       DEFAULT CURRENT_USER(),
    updated_at          TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
    CONSTRAINT pk_monitor_config PRIMARY KEY (monitor_id)
)
COMMENT = 'Single source of truth: which rule runs on which object/column, with what threshold and owner';

/* Upgrade path for deployments created before a column was introduced.

   Deliberately does NOT use ALTER TABLE ... ADD COLUMN IF NOT EXISTS. That
   construct is documented to be a no-op when the column exists, and usually is,
   but was observed to fail once with "ambiguous column name" on a re-run
   immediately after the column had been added by a prior session. It was not
   reproducible, and an upgrade step that fails intermittently is worse than one
   that is slightly more verbose. This checks the catalog and only alters when
   the column is genuinely absent, which cannot fail that way.

   Add an entry to the VALUES list whenever a column is added above. */
EXECUTE IMMEDIATE $$
DECLARE
    v_added VARCHAR DEFAULT '';
BEGIN
    LET c CURSOR FOR
        SELECT col_name, col_ddl
        FROM (
            SELECT * FROM VALUES
                ('MONITOR_SCOPE', 'monitor_scope VARCHAR DEFAULT ''TABLE'''),
                ('IS_IMPORTED',   'is_imported BOOLEAN DEFAULT FALSE')
            AS t(col_name, col_ddl)
        ) want
        WHERE NOT EXISTS (
            SELECT 1 FROM INFORMATION_SCHEMA.COLUMNS c
            WHERE c.table_schema = CURRENT_SCHEMA()
              AND c.table_name   = 'MONITOR_CONFIG'
              AND c.column_name  = want.col_name
        );
    FOR rec IN c DO
        /* Cursor fields must be copied to a local before use in dynamic SQL. */
        LET ddl VARCHAR := rec.col_ddl;
        LET nm  VARCHAR := rec.col_name;
        EXECUTE IMMEDIATE 'ALTER TABLE MONITOR_CONFIG ADD COLUMN ' || ddl;
        v_added := v_added || nm || ' ';
    END FOR;
    RETURN IFF(v_added = '',
               'MONITOR_CONFIG already up to date',
               'MONITOR_CONFIG columns added: ' || TRIM(v_added));
END;
$$;


/* ===========================================================================
   2. RESULTS & ISSUES
   =========================================================================== */

/* --- DMF result history -------------------------------------------------
   Snapshot of SNOWFLAKE.LOCAL.DATA_QUALITY_MONITORING_RESULTS, normalised.
   Populated by SP_SNAPSHOT_DMF_RESULTS (owner's rights).
   ------------------------------------------------------------------------ */
CREATE TABLE IF NOT EXISTS DMF_RESULT_HISTORY (
    result_key        VARCHAR       NOT NULL COMMENT 'Deterministic hash: reference_id + measurement_time',
    reference_id      VARCHAR,
    measurement_time  TIMESTAMP_LTZ,
    scheduled_time    TIMESTAMP_LTZ,
    target_database   VARCHAR,
    target_schema     VARCHAR,
    target_object     VARCHAR,
    target_column     VARCHAR       COMMENT 'Parsed out of ARGUMENT_NAMES, quotes stripped',
    metric_database   VARCHAR,
    metric_schema     VARCHAR,
    metric_name       VARCHAR,
    measured_value    FLOAT,
    snapshotted_at    TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
    CONSTRAINT pk_dmf_result_history PRIMARY KEY (result_key)
)
COMMENT = 'Local, retained copy of DMF measurements — decouples the app from SNOWFLAKE.LOCAL';

/* --- Issue log ----------------------------------------------------------
   Current state of every detected violation.
   Lifecycle: OPEN -> ACKNOWLEDGED -> IN_PROGRESS -> RESOLVED
                                                  -> FALSE_POSITIVE
                                                  -> SUPPRESSED
   ------------------------------------------------------------------------ */
CREATE TABLE IF NOT EXISTS ISSUE_LOG (
    issue_id             VARCHAR       NOT NULL,
    monitor_id           VARCHAR       NOT NULL,
    fingerprint          VARCHAR       NOT NULL COMMENT 'monitor_id + target identity; dedupes repeat detections into one issue',
    target_fqn           VARCHAR       NOT NULL,
    target_column        VARCHAR,
    rule_id              VARCHAR,
    rule_name            VARCHAR,
    rule_category        VARCHAR,
    metric_name          VARCHAR,
    measured_value       FLOAT,
    threshold_operator   VARCHAR,
    threshold_value      FLOAT,
    severity             VARCHAR,
    domain               VARCHAR,
    layer                VARCHAR,
    steward_id           VARCHAR,
    measurement_time     TIMESTAMP_LTZ,
    detected_at          TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
    last_seen_at         TIMESTAMP_LTZ,
    occurrence_count     NUMBER        DEFAULT 1 COMMENT 'How many consecutive evaluations have failed',
    status               VARCHAR       DEFAULT 'OPEN',
    sla_due_at           TIMESTAMP_LTZ,
    assigned_to          VARCHAR,
    acknowledged_at      TIMESTAMP_LTZ,
    acknowledged_by      VARCHAR,
    resolved_at          TIMESTAMP_LTZ,
    resolved_by          VARCHAR,
    resolution_note      VARCHAR,
    root_cause_category  VARCHAR       COMMENT 'SOURCE_SYSTEM | PIPELINE_DEFECT | TRANSFORM_LOGIC | UPSTREAM_SCHEMA_CHANGE | EXPECTED_BUSINESS_CASE | THRESHOLD_TOO_TIGHT',
    revalidation_status  VARCHAR       COMMENT 'PENDING | CONFIRMED_FIXED | STILL_FAILING',
    revalidated_at       TIMESTAMP_LTZ,
    revalidation_value   FLOAT,
    external_ticket_ref  VARCHAR       COMMENT 'Key in an external tracker, if issues are worked there rather than here',
    CONSTRAINT pk_issue_log PRIMARY KEY (issue_id)
)
COMMENT = 'Current state of every detected data quality violation';

/* --- Remediation log (append-only audit trail) -------------------------- */
CREATE TABLE IF NOT EXISTS REMEDIATION_LOG (
    log_id       VARCHAR       DEFAULT UUID_STRING(),
    issue_id     VARCHAR       NOT NULL,
    event_type   VARCHAR       NOT NULL COMMENT 'DETECTED | REOPENED | STATUS_CHANGE | NOTE_ADDED | ASSIGNED | REVALIDATED | NOTIFIED | CONFIG_CHANGED',
    from_status  VARCHAR,
    to_status    VARCHAR,
    actor        VARCHAR       DEFAULT CURRENT_USER(),
    note         VARCHAR,
    metadata     VARIANT,
    event_at     TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
)
COMMENT = 'Append-only audit trail of every action taken on an issue — never updated or deleted';


/* ===========================================================================
   3. OPERATIONAL MONITORING (tasks, dynamic tables, procedures, pipes)
   Data-content quality is only half the picture. If the task that loads the
   table never ran, every DMF still passes on stale data.
   =========================================================================== */

CREATE TABLE IF NOT EXISTS OPS_MONITOR_CONFIG (
    ops_monitor_id    VARCHAR       NOT NULL,
    object_type       VARCHAR       NOT NULL COMMENT 'TASK | DYNAMIC_TABLE | PROCEDURE | PIPE',
    object_database   VARCHAR       NOT NULL,
    object_schema     VARCHAR       NOT NULL,
    object_name       VARCHAR       NOT NULL,
    check_type        VARCHAR       NOT NULL
        COMMENT 'FAILURE | LAG_BREACH | NOT_RUN | DURATION_ANOMALY | REFRESH_MODE_DEGRADED | SUSPENDED',
    threshold_value   FLOAT         COMMENT 'Minutes for lag/not-run, multiplier for duration anomaly',
    severity          VARCHAR       DEFAULT 'HIGH',
    domain            VARCHAR,
    steward_id        VARCHAR,
    business_context  VARCHAR,
    is_enabled        BOOLEAN       DEFAULT TRUE,
    created_at        TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
    created_by        VARCHAR       DEFAULT CURRENT_USER(),
    CONSTRAINT pk_ops_monitor_config PRIMARY KEY (ops_monitor_id)
)
COMMENT = 'Monitoring config for pipeline objects: tasks, dynamic tables, stored procedures, pipes';

CREATE TABLE IF NOT EXISTS OPS_HEALTH_LOG (
    snapshot_id      VARCHAR       DEFAULT UUID_STRING(),
    ops_monitor_id   VARCHAR,
    object_fqn       VARCHAR,
    object_type      VARCHAR,
    check_type       VARCHAR,
    status           VARCHAR       COMMENT 'HEALTHY | WARNING | FAILED | UNKNOWN',
    observed_value   FLOAT,
    threshold_value  FLOAT,
    detail           VARIANT,
    collected_at     TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
)
COMMENT = 'Time series of pipeline object health checks';


/* ===========================================================================
   4. ALERTING
   =========================================================================== */

CREATE TABLE IF NOT EXISTS ALERT_CONFIG (
    alert_id                 VARCHAR       NOT NULL,
    alert_name               VARCHAR       NOT NULL,
    alert_type               VARCHAR       NOT NULL COMMENT 'DQ_ISSUE | OPS_FAILURE | SLA_BREACH | DIGEST',
    description              VARCHAR,
    severity_filter          VARCHAR       COMMENT 'Comma-separated severities, e.g. CRITICAL,HIGH. NULL = all',
    domain_filter            VARCHAR       COMMENT 'Comma-separated domains. NULL = all',
    layer_filter             VARCHAR       COMMENT 'Comma-separated layers. NULL = all',
    min_issue_count          NUMBER        DEFAULT 1 COMMENT 'Suppress firing below this many matching issues',
    schedule                 VARCHAR       DEFAULT '30 MINUTE',
    channel                  VARCHAR       DEFAULT 'TABLE_ONLY' COMMENT 'EMAIL | SLACK | WEBHOOK | TABLE_ONLY',
    recipients               VARCHAR       COMMENT 'Comma-separated emails, or Slack channel',
    notification_integration VARCHAR       COMMENT 'Name of the Snowflake NOTIFICATION INTEGRATION to use',
    snowflake_alert_name     VARCHAR       COMMENT 'Name of the materialised Snowflake ALERT object',
    is_enabled               BOOLEAN       DEFAULT TRUE,
    is_deployed              BOOLEAN       DEFAULT FALSE COMMENT 'Whether the Snowflake ALERT object exists',
    last_fired_at            TIMESTAMP_LTZ,
    fire_count               NUMBER        DEFAULT 0,
    created_at               TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
    created_by               VARCHAR       DEFAULT CURRENT_USER(),
    CONSTRAINT pk_alert_config PRIMARY KEY (alert_id)
)
COMMENT = 'Declarative alert definitions — materialised into Snowflake ALERT objects by SP_DEPLOY_ALERT';

CREATE TABLE IF NOT EXISTS NOTIFICATION_LOG (
    notification_id  VARCHAR       DEFAULT UUID_STRING(),
    alert_id         VARCHAR,
    channel          VARCHAR,
    recipients       VARCHAR,
    subject          VARCHAR,
    body             VARCHAR,
    issue_count      NUMBER,
    status           VARCHAR       DEFAULT 'SENT' COMMENT 'SENT | FAILED | SUPPRESSED',
    error_message    VARCHAR,
    sent_at          TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
)
COMMENT = 'Every notification the framework attempted to send';


/* ===========================================================================
   5. TREND / SCORECARD SNAPSHOTS
   DMF results have a retention window; this table keeps the long-run trend
   that leadership cares about.
   =========================================================================== */

CREATE TABLE IF NOT EXISTS SCORECARD_SNAPSHOT (
    snapshot_id        VARCHAR       DEFAULT UUID_STRING(),
    snapshot_date      DATE,
    snapshot_at        TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
    grain              VARCHAR       COMMENT 'ACCOUNT | DOMAIN | LAYER | OBJECT',
    grain_value        VARCHAR,
    monitors_evaluated NUMBER,
    monitors_passing   NUMBER,
    monitors_failing   NUMBER,
    health_score       FLOAT         COMMENT 'Weighted pass rate, 0-100',
    open_issues        NUMBER,
    critical_issues    NUMBER,
    sla_breaches       NUMBER,
    mttr_hours         FLOAT         COMMENT 'Mean time to resolve, trailing window'
)
COMMENT = 'Daily health rollups for trend analysis and executive reporting';


/* ===========================================================================
   6. SEED THIS DEPLOYMENT'S OWN SETTINGS
   The only rows this file inserts. They describe the deployment itself and are
   taken from the environment config, so there is nothing to assume.
   =========================================================================== */

MERGE INTO DQ_SETTINGS t
USING (
    SELECT 'ENV_LABEL' AS k, $DQ_ENV_LABEL AS v,
           'Environment name shown in the app header and alert subjects' AS d
    UNION ALL SELECT 'CONTROL_PLANE_DATABASE', $DQ_DB,
           'Database holding this control plane'
    UNION ALL SELECT 'CONTROL_PLANE_SCHEMA', $DQ_SCHEMA_NAME,
           'Schema holding this control plane'
    UNION ALL SELECT 'DEFAULT_WAREHOUSE', $DQ_WH,
           'Warehouse used by framework procedures, tasks and the app'
    UNION ALL SELECT 'OWNER_ROLE', $DQ_OWNER_ROLE,
           'Role that owns the framework and attaches DMFs'
    UNION ALL SELECT 'STEWARD_ROLE', $DQ_STEWARD_ROLE,
           'Role granted read access and remediation rights'
    UNION ALL SELECT 'NOTIFICATION_INTEGRATION', $DQ_NOTIFICATION_INTEGRATION,
           'Notification integration for outbound alerts; empty means table-only'
    UNION ALL SELECT 'ALERT_RECIPIENT_DEFAULT', $DQ_ALERT_RECIPIENT,
           'Default recipient for alerts that do not specify their own'
    UNION ALL SELECT 'FIELD_POLICY_DEFAULT', UPPER($DQ_FIELD_POLICY_DEFAULT),
           'Change control applied to fields with no explicit FIELD_POLICY row'
) s
ON t.setting_key = s.k
WHEN MATCHED THEN UPDATE SET
    t.setting_value = s.v, t.description = s.d,
    t.updated_at = CURRENT_TIMESTAMP(), t.updated_by = CURRENT_USER()
WHEN NOT MATCHED THEN INSERT (setting_key, setting_value, description)
    VALUES (s.k, s.v, s.d);


/* ===========================================================================
   7. VIEWS — the read API for the Streamlit app
   =========================================================================== */

/* --- Effective change control -------------------------------------------
   Resolves an explicit FIELD_POLICY row over the deployment default. The app
   asks this view whether a field may be edited, rather than having the answer
   compiled into it.
   ------------------------------------------------------------------------ */
CREATE OR REPLACE VIEW V_FIELD_POLICY_EFFECTIVE
COMMENT = 'Per-field change control, with the deployment default applied where no explicit row exists'
AS
WITH dflt AS (
    SELECT COALESCE(MAX(setting_value), 'EITHER') AS default_control
    FROM DQ_SETTINGS WHERE setting_key = 'FIELD_POLICY_DEFAULT'
)
SELECT
    p.target_table,
    p.field_name,
    UPPER(p.change_control)          AS change_control,
    p.requires_reason,
    p.rationale,
    FALSE                            AS is_default
FROM FIELD_POLICY p
WHERE p.is_active
UNION ALL
SELECT
    'MONITOR_CONFIG'                 AS target_table,
    c.column_name                    AS field_name,
    d.default_control                AS change_control,
    FALSE                            AS requires_reason,
    'Deployment default — no explicit FIELD_POLICY row' AS rationale,
    TRUE                             AS is_default
FROM INFORMATION_SCHEMA.COLUMNS c
CROSS JOIN dflt d
WHERE c.table_name = 'MONITOR_CONFIG'
  AND NOT EXISTS (
      SELECT 1 FROM FIELD_POLICY p
      WHERE p.is_active
        AND p.target_table = 'MONITOR_CONFIG'
        AND p.field_name   = c.column_name
  );

/* --- Latest measurement per monitor ------------------------------------- */
CREATE OR REPLACE VIEW V_MONITOR_LATEST_RESULT
COMMENT = 'Most recent DMF measurement for each configured monitor'
AS
WITH ranked AS (
    SELECT r.*,
           ROW_NUMBER() OVER (
             PARTITION BY r.target_database, r.target_schema, r.target_object,
                          r.metric_name, COALESCE(r.target_column, '~')
             ORDER BY r.measurement_time DESC
           ) AS rn
    FROM DMF_RESULT_HISTORY r
)
SELECT
    m.monitor_id,
    m.rule_id,
    rl.rule_name,
    rl.rule_category,
    rl.metric_name,
    rl.remediation_hint,
    m.target_database || '.' || m.target_schema || '.' || m.target_object AS target_fqn,
    m.target_database,
    m.target_schema,
    m.target_object,
    m.target_object_type,
    m.target_column,
    m.threshold_operator,
    m.threshold_value,
    m.severity,
    m.domain,
    m.layer,
    m.steward_id,
    s.steward_name,
    s.email        AS steward_email,
    m.sla_hours,
    m.business_context,
    m.is_enabled,
    m.is_attached,
    m.schedule,
    x.measured_value,
    x.measurement_time,
    /* single place where pass/fail is decided, so app and procedures agree */
    CASE
      WHEN x.measured_value IS NULL THEN 'NO_DATA'
      WHEN m.threshold_operator = '<='  AND x.measured_value <= m.threshold_value THEN 'PASS'
      WHEN m.threshold_operator = '<'   AND x.measured_value <  m.threshold_value THEN 'PASS'
      WHEN m.threshold_operator = '='   AND x.measured_value =  m.threshold_value THEN 'PASS'
      WHEN m.threshold_operator = '>='  AND x.measured_value >= m.threshold_value THEN 'PASS'
      WHEN m.threshold_operator = '>'   AND x.measured_value >  m.threshold_value THEN 'PASS'
      WHEN m.threshold_operator = '!='  AND x.measured_value != m.threshold_value THEN 'PASS'
      ELSE 'FAIL'
    END AS evaluation_status
FROM MONITOR_CONFIG m
JOIN RULE_LIBRARY rl ON rl.rule_id = m.rule_id
LEFT JOIN STEWARD s  ON s.steward_id = m.steward_id
LEFT JOIN ranked x
       ON x.rn = 1
      AND x.target_database = m.target_database
      AND x.target_schema   = m.target_schema
      AND x.target_object   = m.target_object
      AND x.metric_name     = rl.metric_name
      AND COALESCE(x.target_column, '~') = COALESCE(m.target_column, '~');

/* --- Open issues, enriched ---------------------------------------------- */
CREATE OR REPLACE VIEW V_ISSUES_OPEN
COMMENT = 'Actionable issue queue for stewards, with SLA state'
AS
SELECT
    i.*,
    s.steward_name,
    s.email        AS steward_email,
    s.slack_handle,
    rl.remediation_hint,
    DATEDIFF('hour', i.detected_at, CURRENT_TIMESTAMP()) AS age_hours,
    CASE
      WHEN i.sla_due_at IS NULL                    THEN 'NO_SLA'
      WHEN CURRENT_TIMESTAMP() > i.sla_due_at      THEN 'BREACHED'
      WHEN DATEDIFF('hour', CURRENT_TIMESTAMP(), i.sla_due_at) <= 4 THEN 'AT_RISK'
      ELSE 'ON_TRACK'
    END AS sla_state
FROM ISSUE_LOG i
LEFT JOIN STEWARD s      ON s.steward_id = i.steward_id
LEFT JOIN RULE_LIBRARY rl ON rl.rule_id  = i.rule_id
WHERE i.status IN ('OPEN', 'ACKNOWLEDGED', 'IN_PROGRESS');

/* --- Health rollups ----------------------------------------------------- */
CREATE OR REPLACE VIEW V_HEALTH_BY_DOMAIN
COMMENT = 'Pass rate and open issue counts per domain'
AS
SELECT
    COALESCE(v.domain, 'UNASSIGNED')                                      AS domain,
    ANY_VALUE(d.domain_name)                                              AS domain_name,
    ANY_VALUE(d.ingestion_path)                                           AS ingestion_path,
    COUNT(*)                                                              AS monitors_total,
    COUNT_IF(v.evaluation_status = 'PASS')                                AS monitors_passing,
    COUNT_IF(v.evaluation_status = 'FAIL')                                AS monitors_failing,
    COUNT_IF(v.evaluation_status = 'NO_DATA')                             AS monitors_no_data,
    ROUND(100.0 * COUNT_IF(v.evaluation_status = 'PASS')
          / NULLIF(COUNT_IF(v.evaluation_status IN ('PASS','FAIL')), 0), 1) AS health_score
FROM V_MONITOR_LATEST_RESULT v
LEFT JOIN DOMAIN_REGISTRY d ON d.domain_code = v.domain
WHERE v.is_enabled
GROUP BY 1;

CREATE OR REPLACE VIEW V_HEALTH_BY_OBJECT
COMMENT = 'Pass rate per monitored object, worst first'
AS
SELECT
    target_fqn,
    target_object_type,
    ANY_VALUE(domain)                                                     AS domain,
    ANY_VALUE(layer)                                                      AS layer,
    COUNT(*)                                                              AS monitors_total,
    COUNT_IF(evaluation_status = 'PASS')                                  AS monitors_passing,
    COUNT_IF(evaluation_status = 'FAIL')                                  AS monitors_failing,
    ROUND(100.0 * COUNT_IF(evaluation_status = 'PASS')
          / NULLIF(COUNT_IF(evaluation_status IN ('PASS','FAIL')), 0), 1) AS health_score,
    MAX(measurement_time)                                                 AS last_measured_at
FROM V_MONITOR_LATEST_RESULT
WHERE is_enabled
GROUP BY target_fqn, target_object_type;

/* --- Current ops health ------------------------------------------------- */
CREATE OR REPLACE VIEW V_OPS_HEALTH_CURRENT
COMMENT = 'Latest health check result per pipeline object'
AS
SELECT *
FROM (
    SELECT h.*,
           c.object_type   AS cfg_object_type,
           c.severity,
           c.domain,
           c.steward_id,
           c.business_context,
           ROW_NUMBER() OVER (PARTITION BY h.ops_monitor_id ORDER BY h.collected_at DESC) AS rn
    FROM OPS_HEALTH_LOG h
    LEFT JOIN OPS_MONITOR_CONFIG c ON c.ops_monitor_id = h.ops_monitor_id
)
WHERE rn = 1;

/* --- Coverage gap analysis ---------------------------------------------
   Which objects inside a declared scope have NO monitoring at all. This is the
   view that turns "we have DMFs" into "we know what we are not watching".

   Driven by MONITORED_SCOPE rather than a hard-coded schema list, and sourced
   from ACCOUNT_USAGE rather than one database's INFORMATION_SCHEMA, because in
   most deployments the control plane and the monitored data are in different
   databases.

   Two consequences worth knowing:
     * ACCOUNT_USAGE latency means a table created in the last couple of hours
       may not appear yet. Absence here is not proof of absence.
     * An empty MONITORED_SCOPE yields an empty result. That is intentional —
       the framework will not guess which of your schemas matter.
   ------------------------------------------------------------------------ */
CREATE OR REPLACE VIEW V_MONITORING_COVERAGE
COMMENT = 'Objects within declared MONITORED_SCOPE and whether each is monitored'
AS
WITH scoped AS (
    SELECT
        t.table_catalog AS db,
        t.table_schema  AS sch,
        t.table_name    AS obj,
        CASE t.table_type
          WHEN 'BASE TABLE' THEN 'TABLE'
          ELSE t.table_type
        END             AS obj_type,
        t.row_count,
        t.bytes,
        sc.layer_code,
        sc.domain_code
    FROM SNOWFLAKE.ACCOUNT_USAGE.TABLES t
    JOIN MONITORED_SCOPE sc
      ON sc.is_active
     AND UPPER(sc.scope_database) = UPPER(t.table_catalog)
     AND (sc.scope_schema IS NULL OR UPPER(sc.scope_schema) = UPPER(t.table_schema))
    WHERE t.deleted IS NULL
      AND (
            (sc.include_tables         AND t.table_type = 'BASE TABLE')
         OR (sc.include_views          AND t.table_type = 'VIEW')
         OR (sc.include_dynamic_tables AND t.table_type ILIKE '%DYNAMIC%')
          )
), monitored AS (
    SELECT m.target_database, m.target_schema, m.target_object,
           COUNT(*)                                 AS monitor_count,
           COUNT_IF(m.is_attached)                  AS attached_count,
           LISTAGG(DISTINCT rl.rule_category, ', ') AS categories_covered
    FROM MONITOR_CONFIG m
    JOIN RULE_LIBRARY rl ON rl.rule_id = m.rule_id
    WHERE m.is_enabled
    GROUP BY 1, 2, 3
)
SELECT
    o.db || '.' || o.sch || '.' || o.obj  AS target_fqn,
    o.obj_type,
    COALESCE(o.layer_code, o.sch)         AS layer,
    o.domain_code                         AS domain,
    o.row_count,
    o.bytes,
    COALESCE(m.monitor_count, 0)          AS monitor_count,
    COALESCE(m.attached_count, 0)         AS attached_count,
    m.categories_covered,
    IFF(COALESCE(m.monitor_count, 0) = 0, TRUE, FALSE) AS is_unmonitored
FROM scoped o
LEFT JOIN monitored m
       ON UPPER(m.target_database) = UPPER(o.db)
      AND UPPER(m.target_schema)   = UPPER(o.sch)
      AND UPPER(m.target_object)   = UPPER(o.obj);

/* --- Issue trend -------------------------------------------------------- */
CREATE OR REPLACE VIEW V_ISSUE_TREND
COMMENT = 'Daily detected vs resolved issue counts for the trends page'
AS
SELECT
    d.day,
    COUNT_IF(DATE_TRUNC('day', i.detected_at) = d.day)                       AS detected,
    COUNT_IF(DATE_TRUNC('day', i.resolved_at) = d.day)                       AS resolved,
    COUNT_IF(DATE_TRUNC('day', i.detected_at) = d.day
             AND i.severity = 'CRITICAL')                                    AS detected_critical
FROM (
    SELECT DATEADD('day', -1 * SEQ4(), DATE_TRUNC('day', CURRENT_DATE())) AS day
    FROM TABLE(GENERATOR(ROWCOUNT => 30))
) d
LEFT JOIN ISSUE_LOG i
       ON DATE_TRUNC('day', i.detected_at) = d.day
       OR DATE_TRUNC('day', i.resolved_at) = d.day
GROUP BY d.day;

/* --- Steward workload --------------------------------------------------- */
CREATE OR REPLACE VIEW V_STEWARD_WORKLOAD
COMMENT = 'Open issue counts and SLA posture per steward'
AS
SELECT
    s.steward_id,
    s.steward_name,
    s.email,
    s.domain,
    COUNT(i.issue_id)                             AS open_issues,
    COUNT_IF(i.severity = 'CRITICAL')             AS critical_issues,
    COUNT_IF(i.sla_state = 'BREACHED')            AS sla_breached,
    COUNT_IF(i.sla_state = 'AT_RISK')             AS sla_at_risk,
    ROUND(AVG(i.age_hours), 1)                    AS avg_age_hours
FROM STEWARD s
LEFT JOIN V_ISSUES_OPEN i ON i.steward_id = s.steward_id
WHERE s.is_active
GROUP BY s.steward_id, s.steward_name, s.email, s.domain;


SELECT 'DQ control plane created in '
    || CURRENT_DATABASE() || '.' || CURRENT_SCHEMA() AS status;
