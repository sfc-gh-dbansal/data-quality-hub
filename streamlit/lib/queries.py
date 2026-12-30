"""Read access to the DQ control plane.

Every query in the app lives here so the SQL surface is reviewable in one place
and cache policy is consistent. Nothing in this module writes — see actions.py.

Cache TTLs are deliberately short (30-60s) because this is an operational
console: a steward who fixes something expects the queue to reflect it quickly.
"""

from __future__ import annotations

import pandas as pd
import streamlit as st

from lib.config import _resolve_schema

# DQ_SCHEMA is resolved lazily from the session so this file contains no
# hard-coded database or schema name. Every function that needs it calls
# _dq_schema(session) on first use.
def _dq_schema(session: object) -> str:
    """Return 'DB.SCHEMA' for the control plane, cached on the session object."""
    if not hasattr(session, '_dq_schema_cache'):
        session._dq_schema_cache = _resolve_schema(session)
    return session._dq_schema_cache


def sql_str(value) -> str:
    """Render a Python value as a SQL literal, escaping quotes.

    Used for the small number of places where a value is interpolated into DDL
    or into a procedure call. Anything user-entered passes through here.
    """
    if value is None or value == "":
        return "NULL"
    return "'" + str(value).replace("'", "''") + "'"


def _df(session, query: str) -> pd.DataFrame:
    return session.sql(query).to_pandas()


# ---------------------------------------------------------------------------
# Headline metrics
# ---------------------------------------------------------------------------

@st.cache_data(ttl=45, show_spinner=False)
def summary_kpis(_session) -> dict:
    """Single-row snapshot powering the Command Center metric strip."""
    q = f"""
    WITH mon AS (
        SELECT evaluation_status FROM {_dq_schema(_session)}.V_MONITOR_LATEST_RESULT WHERE is_enabled
    ), iss AS (
        SELECT severity, sla_state FROM {_dq_schema(_session)}.V_ISSUES_OPEN
    ), ops AS (
        SELECT status FROM {_dq_schema(_session)}.V_OPS_HEALTH_CURRENT
    ), res AS (
        SELECT AVG(DATEDIFF('hour', detected_at, resolved_at))::FLOAT AS mttr,
               COUNT(*) AS resolved_30d
        FROM {_dq_schema(_session)}.ISSUE_LOG
        WHERE resolved_at >= DATEADD('day', -30, CURRENT_TIMESTAMP())
    )
    SELECT
        (SELECT COUNT(*) FROM mon)                                    AS monitors_total,
        (SELECT COUNT_IF(evaluation_status='PASS')  FROM mon)         AS monitors_passing,
        (SELECT COUNT_IF(evaluation_status='FAIL')  FROM mon)         AS monitors_failing,
        (SELECT COUNT_IF(evaluation_status='NO_DATA') FROM mon)       AS monitors_no_data,
        (SELECT COUNT(*) FROM iss)                                    AS open_issues,
        (SELECT COUNT_IF(severity='CRITICAL') FROM iss)               AS critical_issues,
        (SELECT COUNT_IF(sla_state='BREACHED') FROM iss)              AS sla_breached,
        (SELECT COUNT_IF(sla_state='AT_RISK')  FROM iss)              AS sla_at_risk,
        (SELECT COUNT_IF(status='FAILED')  FROM ops)                  AS ops_failed,
        (SELECT COUNT_IF(status='WARNING') FROM ops)                  AS ops_warning,
        (SELECT COUNT(*) FROM ops)                                    AS ops_total,
        (SELECT mttr FROM res)                                        AS mttr_hours,
        (SELECT resolved_30d FROM res)                                AS resolved_30d
    """
    row = _df(_session, q)
    return {} if row.empty else row.iloc[0].to_dict()


@st.cache_data(ttl=45, show_spinner=False)
def health_by_domain(_session) -> pd.DataFrame:
    return _df(_session, f"SELECT * FROM {_dq_schema(_session)}.V_HEALTH_BY_DOMAIN ORDER BY health_score NULLS FIRST")


@st.cache_data(ttl=45, show_spinner=False)
def health_by_object(_session) -> pd.DataFrame:
    return _df(
        _session,
        f"""SELECT * FROM {_dq_schema(_session)}.V_HEALTH_BY_OBJECT
            ORDER BY monitors_failing DESC, health_score NULLS FIRST""",
    )


@st.cache_data(ttl=45, show_spinner=False)
def health_by_layer(_session) -> pd.DataFrame:
    q = f"""
    SELECT COALESCE(layer,'UNASSIGNED') AS layer,
           COUNT(*) AS monitors_total,
           COUNT_IF(evaluation_status='PASS') AS monitors_passing,
           COUNT_IF(evaluation_status='FAIL') AS monitors_failing,
           ROUND(100.0*COUNT_IF(evaluation_status='PASS')
                 /NULLIF(COUNT_IF(evaluation_status IN ('PASS','FAIL')),0),1) AS health_score
    FROM {_dq_schema(_session)}.V_MONITOR_LATEST_RESULT
    WHERE is_enabled
    GROUP BY 1 ORDER BY 1
    """
    return _df(_session, q)


@st.cache_data(ttl=45, show_spinner=False)
def category_breakdown(_session) -> pd.DataFrame:
    """Failing monitors grouped by quality dimension — answers "what kind of
    problems do we have", which is the framing leadership responds to."""
    q = f"""
    SELECT rule_category,
           COUNT(*) AS monitors_total,
           COUNT_IF(evaluation_status='FAIL') AS monitors_failing,
           ROUND(100.0*COUNT_IF(evaluation_status='PASS')
                 /NULLIF(COUNT_IF(evaluation_status IN ('PASS','FAIL')),0),1) AS health_score
    FROM {_dq_schema(_session)}.V_MONITOR_LATEST_RESULT
    WHERE is_enabled
    GROUP BY 1
    ORDER BY monitors_failing DESC
    """
    return _df(_session, q)


# ---------------------------------------------------------------------------
# Issues
# ---------------------------------------------------------------------------

@st.cache_data(ttl=30, show_spinner=False)
def open_issues(_session) -> pd.DataFrame:
    q = f"""
    SELECT issue_id, severity, status, sla_state, rule_name, rule_category,
           target_fqn, target_column, measured_value, threshold_operator,
           threshold_value, domain, layer, steward_name, steward_email,
           age_hours, occurrence_count, detected_at, sla_due_at, monitor_id,
           rule_id, metric_name, remediation_hint, assigned_to
    FROM {_dq_schema(_session)}.V_ISSUES_OPEN
    ORDER BY CASE severity WHEN 'CRITICAL' THEN 1 WHEN 'HIGH' THEN 2
                           WHEN 'MEDIUM' THEN 3 ELSE 4 END,
             CASE sla_state WHEN 'BREACHED' THEN 1 WHEN 'AT_RISK' THEN 2 ELSE 3 END,
             age_hours DESC
    """
    return _df(_session, q)


@st.cache_data(ttl=30, show_spinner=False)
def all_issues(_session, days: int = 30) -> pd.DataFrame:
    q = f"""
    SELECT issue_id, severity, status, rule_name, rule_category, target_fqn,
           target_column, measured_value, threshold_operator, threshold_value,
           domain, layer, steward_id, detected_at, resolved_at, resolved_by,
           resolution_note, root_cause_category, revalidation_status,
           occurrence_count
    FROM {_dq_schema(_session)}.ISSUE_LOG
    WHERE detected_at >= DATEADD('day', -{int(days)}, CURRENT_TIMESTAMP())
    ORDER BY detected_at DESC
    """
    return _df(_session, q)


@st.cache_data(ttl=20, show_spinner=False)
def issue_audit_trail(_session, issue_id: str) -> pd.DataFrame:
    q = f"""
    SELECT event_at, event_type, from_status, to_status, actor, note
    FROM {_dq_schema(_session)}.REMEDIATION_LOG
    WHERE issue_id = {sql_str(issue_id)}
    ORDER BY event_at DESC
    """
    return _df(_session, q)


@st.cache_data(ttl=60, show_spinner=False)
def issue_measurement_history(_session, monitor_id: str) -> pd.DataFrame:
    """Measurement series for one monitor, so a steward can see whether a value
    is drifting or spiked once."""
    q = f"""
    SELECT h.measurement_time, h.measured_value
    FROM {_dq_schema(_session)}.DMF_RESULT_HISTORY h
    JOIN {_dq_schema(_session)}.MONITOR_CONFIG m
      ON m.target_database = h.target_database
     AND m.target_schema   = h.target_schema
     AND m.target_object   = h.target_object
     AND COALESCE(m.target_column,'~') = COALESCE(h.target_column,'~')
    JOIN {_dq_schema(_session)}.RULE_LIBRARY rl
      ON rl.rule_id = m.rule_id AND rl.metric_name = h.metric_name
    WHERE m.monitor_id = {sql_str(monitor_id)}
    ORDER BY h.measurement_time
    """
    return _df(_session, q)


def offending_rows(_session, issue_id: str, limit: int = 100) -> pd.DataFrame:
    """Return the actual rows behind an issue.

    Three mechanisms, in order of preference:
      1. Referential integrity — reconstruct the anti-join from the monitor's
         reference-table argument. DATA_METRIC_SCAN does not cover this metric,
         but orphaned rows are the single most actionable drill-down we have.
      2. System DMFs — SYSTEM$DATA_METRIC_SCAN returns the offending rows and is
         guaranteed consistent with how the metric is computed.
      3. Custom DMFs — DATA_METRIC_SCAN does not support them, so the rule
         carries an equivalent predicate applied directly to the object.

    Table-scoped metrics (ROW_COUNT, FRESHNESS) describe the object as a whole
    and legitimately have no offending rows; those return empty.

    Reference only: reads source rows. Omit from the DEV pilot.
    """
    meta = _df(
        _session,
        f"""
        SELECT m.target_database || '.' || m.target_schema || '.' || m.target_object AS fqn,
               m.target_column, m.target_arguments,
               rl.metric_database || '.' || rl.metric_schema || '.'
                 || rl.metric_name AS metric_fqn,
               rl.metric_name, rl.supports_metric_scan, rl.drill_down_predicate,
               rl.rule_scope
        FROM {_dq_schema(_session)}.ISSUE_LOG i
        JOIN {_dq_schema(_session)}.MONITOR_CONFIG m ON m.monitor_id = i.monitor_id
        JOIN {_dq_schema(_session)}.RULE_LIBRARY  rl ON rl.rule_id   = m.rule_id
        WHERE i.issue_id = {sql_str(issue_id)}
        """,
    )
    if meta.empty:
        return pd.DataFrame()

    r = meta.iloc[0]
    fqn = r["FQN"]
    col = r["TARGET_COLUMN"]
    args = r["TARGET_ARGUMENTS"]
    predicate = r["DRILL_DOWN_PREDICATE"]

    # 1. Referential integrity: rebuild the anti-join from TABLE(db.sch.tbl(col)).
    if r["METRIC_NAME"] == "REFERENTIAL_INTEGRITY_COUNT" and args and col:
        try:
            inner = str(args).strip()[len("TABLE("):-1]      # db.sch.tbl(col)
            ref_table, ref_col = inner.split("(", 1)
            ref_col = ref_col.rstrip(")")
            q = f"""
            SELECT s.*
            FROM {fqn} s
            LEFT JOIN {ref_table} r ON r.{ref_col} = s.{col}
            WHERE s.{col} IS NOT NULL AND r.{ref_col} IS NULL
            LIMIT {int(limit)}
            """
            return _df(_session, q)
        except Exception:
            return pd.DataFrame()

    # 2. System DMFs with a single column argument.
    if bool(r["SUPPORTS_METRIC_SCAN"]) and col and "," not in str(col):
        q = f"""
        SELECT * FROM TABLE(SYSTEM$DATA_METRIC_SCAN(
            REF_ENTITY_NAME => {sql_str(fqn)},
            METRIC_NAME     => {sql_str(r['METRIC_FQN'])},
            ARGUMENT_NAME   => {sql_str(col)}
        )) LIMIT {int(limit)}
        """
        try:
            return _df(_session, q)
        except Exception:
            pass  # fall through to the predicate path

    # 3. Custom DMFs via their stored predicate.
    if predicate:
        where = predicate.replace("{col}", str(col).split(",")[0].strip() if col else "1")
        try:
            return _df(_session, f"SELECT * FROM {fqn} WHERE {where} LIMIT {int(limit)}")
        except Exception:
            return pd.DataFrame()

    return pd.DataFrame()


# ---------------------------------------------------------------------------
# Monitors and rules
# ---------------------------------------------------------------------------

@st.cache_data(ttl=30, show_spinner=False)
def monitors(_session) -> pd.DataFrame:
    q = f"""
    SELECT monitor_id, rule_name, rule_category, metric_name, target_fqn,
           target_object_type, target_column, threshold_operator, threshold_value,
           severity, domain, layer, steward_name, sla_hours, schedule,
           is_enabled, is_attached, evaluation_status, measured_value,
           measurement_time, business_context, rule_id
    FROM {_dq_schema(_session)}.V_MONITOR_LATEST_RESULT
    ORDER BY CASE evaluation_status WHEN 'FAIL' THEN 1 WHEN 'NO_DATA' THEN 2 ELSE 3 END,
             target_fqn, rule_name
    """
    return _df(_session, q)


@st.cache_data(ttl=60, show_spinner=False)
def rules(_session) -> pd.DataFrame:
    q = f"""
    SELECT rule_id, rule_name, rule_category, metric_database, metric_schema,
           metric_name, rule_scope, is_custom, default_operator, default_threshold,
           default_severity, description, remediation_hint, supports_metric_scan,
           is_active
    FROM {_dq_schema(_session)}.RULE_LIBRARY
    ORDER BY is_custom, rule_category, rule_name
    """
    return _df(_session, q)


@st.cache_data(ttl=60, show_spinner=False)
def stewards(_session) -> pd.DataFrame:
    q = f"""
    SELECT steward_id, steward_name, email, slack_handle, role_title, domain,
           snowflake_user, is_active
    FROM {_dq_schema(_session)}.STEWARD ORDER BY steward_name
    """
    return _df(_session, q)


@st.cache_data(ttl=45, show_spinner=False)
def steward_workload(_session) -> pd.DataFrame:
    return _df(_session, f"SELECT * FROM {_dq_schema(_session)}.V_STEWARD_WORKLOAD ORDER BY open_issues DESC")


@st.cache_data(ttl=120, show_spinner=False)
def selectable_objects(_session) -> pd.DataFrame:
    """Tables and dynamic tables available to monitor, with their type so the
    attach procedure emits the right ALTER statement."""
    q = f"""
    SELECT table_catalog AS target_database,
           table_schema  AS target_schema,
           table_name    AS target_object,
           CASE table_type WHEN 'BASE TABLE' THEN 'TABLE' ELSE table_type END AS target_object_type,
           row_count
    FROM INFORMATION_SCHEMA.TABLES
    WHERE table_schema NOT IN ('INFORMATION_SCHEMA', 'PUBLIC')
    ORDER BY table_schema, table_name
    """
    return _df(_session, q)


@st.cache_data(ttl=120, show_spinner=False)
def columns_for_object(_session, database: str, schema: str, object_name: str) -> pd.DataFrame:
    q = f"""
    SELECT column_name, data_type, is_nullable
    FROM {database}.INFORMATION_SCHEMA.COLUMNS
    WHERE table_schema = {sql_str(schema)} AND table_name = {sql_str(object_name)}
    ORDER BY ordinal_position
    """
    return _df(_session, q)


@st.cache_data(ttl=60, show_spinner=False)
def coverage(_session) -> pd.DataFrame:
    return _df(
        _session,
        f"""SELECT * FROM {_dq_schema(_session)}.V_MONITORING_COVERAGE
            ORDER BY is_unmonitored DESC, row_count DESC NULLS LAST""",
    )


@st.cache_data(ttl=60, show_spinner=False)
def cost_profile(_session) -> pd.DataFrame:
    return _df(
        _session,
        f"""SELECT * FROM {_dq_schema(_session)}.V_DMF_COST_PROFILE
            ORDER BY metric_evaluations_per_month DESC NULLS LAST""",
    )


# ---------------------------------------------------------------------------
# Ops and alerts
# ---------------------------------------------------------------------------

@st.cache_data(ttl=30, show_spinner=False)
def ops_health(_session) -> pd.DataFrame:
    q = f"""
    SELECT ops_monitor_id, object_fqn, object_type, check_type, status,
           observed_value, threshold_value, detail, collected_at,
           severity, domain, steward_id, business_context
    FROM {_dq_schema(_session)}.V_OPS_HEALTH_CURRENT
    ORDER BY CASE status WHEN 'FAILED' THEN 1 WHEN 'WARNING' THEN 2
                         WHEN 'UNKNOWN' THEN 3 ELSE 4 END, object_fqn
    """
    return _df(_session, q)


@st.cache_data(ttl=60, show_spinner=False)
def ops_monitors(_session) -> pd.DataFrame:
    q = f"""
    SELECT ops_monitor_id, object_type, object_database, object_schema, object_name,
           check_type, threshold_value, severity, domain, steward_id,
           business_context, is_enabled
    FROM {_dq_schema(_session)}.OPS_MONITOR_CONFIG
    ORDER BY object_type, object_schema, object_name, check_type
    """
    return _df(_session, q)


@st.cache_data(ttl=60, show_spinner=False)
def dynamic_table_refreshes(_session, limit: int = 200) -> pd.DataFrame:
    q = f"""
    SELECT name, schema_name, state, refresh_action, refresh_start_time,
           refresh_end_time, data_timestamp,
           DATEDIFF('second', refresh_start_time, refresh_end_time) AS duration_sec,
           DATEDIFF('minute', data_timestamp, CURRENT_TIMESTAMP())  AS lag_minutes
    FROM TABLE(INFORMATION_SCHEMA.DYNAMIC_TABLE_REFRESH_HISTORY())
    WHERE database_name = CURRENT_DATABASE()
    ORDER BY refresh_start_time DESC
    LIMIT {int(limit)}
    """
    return _df(_session, q)


@st.cache_data(ttl=60, show_spinner=False)
def task_runs(_session, limit: int = 100) -> pd.DataFrame:
    q = f"""
    SELECT name, schema_name, state, scheduled_time, completed_time,
           DATEDIFF('second', query_start_time, completed_time) AS duration_sec,
           error_message
    FROM TABLE(INFORMATION_SCHEMA.TASK_HISTORY())
    WHERE database_name = CURRENT_DATABASE()
    ORDER BY scheduled_time DESC
    LIMIT {int(limit)}
    """
    return _df(_session, q)


@st.cache_data(ttl=45, show_spinner=False)
def alerts(_session) -> pd.DataFrame:
    q = f"""
    SELECT alert_id, alert_name, alert_type, description, severity_filter,
           domain_filter, min_issue_count, schedule, channel, recipients,
           notification_integration, snowflake_alert_name, is_enabled,
           is_deployed, last_fired_at, fire_count
    FROM {_dq_schema(_session)}.ALERT_CONFIG ORDER BY alert_id
    """
    return _df(_session, q)


@st.cache_data(ttl=30, show_spinner=False)
def notification_log(_session, limit: int = 100) -> pd.DataFrame:
    q = f"""
    SELECT sent_at, alert_id, channel, recipients, subject, issue_count, status,
           error_message, body
    FROM {_dq_schema(_session)}.NOTIFICATION_LOG
    ORDER BY sent_at DESC LIMIT {int(limit)}
    """
    return _df(_session, q)


# ---------------------------------------------------------------------------
# Trends
# ---------------------------------------------------------------------------

@st.cache_data(ttl=120, show_spinner=False)
def issue_trend(_session) -> pd.DataFrame:
    return _df(_session, f"SELECT * FROM {_dq_schema(_session)}.V_ISSUE_TREND ORDER BY day")


@st.cache_data(ttl=120, show_spinner=False)
def scorecard(_session, grain: str = "ACCOUNT") -> pd.DataFrame:
    q = f"""
    SELECT snapshot_date, grain_value, monitors_evaluated, monitors_passing,
           monitors_failing, health_score, open_issues, critical_issues,
           sla_breaches, mttr_hours
    FROM {_dq_schema(_session)}.SCORECARD_SNAPSHOT
    WHERE grain = {sql_str(grain)}
    ORDER BY snapshot_date
    """
    return _df(_session, q)


@st.cache_data(ttl=120, show_spinner=False)
def measurement_trend(_session, days: int = 7) -> pd.DataFrame:
    """Account-level pass rate over time, derived from raw measurements rather
    than the daily scorecard, so the chart is populated from the first run."""
    q = f"""
    WITH j AS (
        SELECT h.measurement_time, h.measured_value, m.threshold_operator,
               m.threshold_value, m.domain
        FROM {_dq_schema(_session)}.DMF_RESULT_HISTORY h
        JOIN {_dq_schema(_session)}.RULE_LIBRARY rl
          ON rl.metric_name = h.metric_name AND rl.metric_schema = h.metric_schema
        JOIN {_dq_schema(_session)}.MONITOR_CONFIG m
          ON m.rule_id = rl.rule_id
         AND m.target_database = h.target_database
         AND m.target_schema   = h.target_schema
         AND m.target_object   = h.target_object
         AND COALESCE(m.target_column,'~') = COALESCE(h.target_column,'~')
        WHERE h.measurement_time >= DATEADD('day', -{int(days)}, CURRENT_TIMESTAMP())
    )
    SELECT DATE_TRUNC('hour', measurement_time) AS hour,
           COUNT(*) AS evaluations,
           COUNT_IF(
             CASE threshold_operator
               WHEN '<=' THEN measured_value <= threshold_value
               WHEN '<'  THEN measured_value <  threshold_value
               WHEN '='  THEN measured_value =  threshold_value
               WHEN '>=' THEN measured_value >= threshold_value
               WHEN '>'  THEN measured_value >  threshold_value
               WHEN '!=' THEN measured_value != threshold_value
             END) AS passing,
           ROUND(100.0 * COUNT_IF(
             CASE threshold_operator
               WHEN '<=' THEN measured_value <= threshold_value
               WHEN '<'  THEN measured_value <  threshold_value
               WHEN '='  THEN measured_value =  threshold_value
               WHEN '>=' THEN measured_value >= threshold_value
               WHEN '>'  THEN measured_value >  threshold_value
               WHEN '!=' THEN measured_value != threshold_value
             END) / NULLIF(COUNT(*), 0), 1) AS health_score
    FROM j
    GROUP BY 1 ORDER BY 1
    """
    return _df(_session, q)


@st.cache_data(ttl=60, show_spinner=False)
def framework_status(_session) -> pd.DataFrame:
    """Diagnostics for the Admin page: is the framework itself healthy."""
    q = f"""
    SELECT 'DMF measurements captured'  AS check_name,
           COUNT(*)::VARCHAR            AS value,
           MAX(measurement_time)::VARCHAR AS detail
    FROM {_dq_schema(_session)}.DMF_RESULT_HISTORY
    UNION ALL
    SELECT 'Monitors attached', COUNT_IF(is_attached)::VARCHAR, COUNT(*)::VARCHAR || ' configured'
    FROM {_dq_schema(_session)}.MONITOR_CONFIG
    UNION ALL
    SELECT 'Alerts deployed', COUNT_IF(is_deployed)::VARCHAR, COUNT(*)::VARCHAR || ' defined'
    FROM {_dq_schema(_session)}.ALERT_CONFIG
    UNION ALL
    SELECT 'Issues in log', COUNT(*)::VARCHAR, COUNT_IF(status='OPEN')::VARCHAR || ' open'
    FROM {_dq_schema(_session)}.ISSUE_LOG
    UNION ALL
    SELECT 'Audit trail entries', COUNT(*)::VARCHAR, MAX(event_at)::VARCHAR
    FROM {_dq_schema(_session)}.REMEDIATION_LOG
    UNION ALL
    SELECT 'Ops checks collected', COUNT(*)::VARCHAR, MAX(collected_at)::VARCHAR
    FROM {_dq_schema(_session)}.OPS_HEALTH_LOG
    """
    return _df(_session, q)
