"""Write operations against the DQ control plane.

Every mutation goes through a stored procedure rather than direct DML. That is
deliberate:

  * Procedures run with owner's rights, so a steward needs no privilege on the
    monitored objects, on the SNOWFLAKE database, or to run DDL.
  * The audit trail cannot be bypassed — status changes and remediation notes
    are written by the same procedure that updates the issue.
  * The same API is callable from a task, a notebook, or Cortex Code, so the app
    is one client of the framework rather than the framework itself.

The only exceptions are inserts into RULE_LIBRARY / OPS_MONITOR_CONFIG /
ALERT_CONFIG, which are plain configuration rows with no side effects.
"""

from __future__ import annotations

import streamlit as st

from lib.config import DQ_SCHEMA
from lib.queries import sql_str


def _call(session, statement: str) -> str:
    """Execute a statement and return the first scalar as text."""
    rows = session.sql(statement).collect()
    if not rows:
        return "OK"
    return str(rows[0][0])


def clear_caches() -> None:
    """Drop cached reads after a write so the UI reflects the new state."""
    st.cache_data.clear()


# ---------------------------------------------------------------------------
# Issue remediation
# ---------------------------------------------------------------------------

def record_remediation(session, issue_id: str, new_status: str, actor: str,
                       note: str, root_cause: str | None) -> str:
    stmt = (
        f"CALL {DQ_SCHEMA}.SP_RECORD_REMEDIATION("
        f"{sql_str(issue_id)}, {sql_str(new_status)}, {sql_str(actor)}, "
        f"{sql_str(note)}, {sql_str(root_cause)})"
    )
    return _call(session, stmt)


def revalidate_issue(session, issue_id: str) -> str:
    return _call(session, f"CALL {DQ_SCHEMA}.SP_REVALIDATE_ISSUE({sql_str(issue_id)})")


# ---------------------------------------------------------------------------
# Monitors
# ---------------------------------------------------------------------------

def register_monitor(session, *, rule_id: str, database: str, schema: str,
                     object_name: str, object_type: str, column: str | None,
                     arguments: str | None, schedule: str, operator: str,
                     threshold: float, severity: str, domain: str | None,
                     layer: str | None, steward_id: str | None, sla_hours: int,
                     business_context: str | None, auto_attach: bool) -> str:
    stmt = (
        f"CALL {DQ_SCHEMA}.SP_REGISTER_MONITOR("
        f"{sql_str(rule_id)}, {sql_str(database)}, {sql_str(schema)}, "
        f"{sql_str(object_name)}, {sql_str(object_type)}, {sql_str(column)}, "
        f"{sql_str(arguments)}, {sql_str(schedule)}, {sql_str(operator)}, "
        f"{float(threshold)}, {sql_str(severity)}, {sql_str(domain)}, "
        f"{sql_str(layer)}, {sql_str(steward_id)}, {int(sla_hours)}, "
        f"{sql_str(business_context)}, {'TRUE' if auto_attach else 'FALSE'})"
    )
    return _call(session, stmt)


def attach_monitor(session, monitor_id: str) -> str:
    return _call(session, f"CALL {DQ_SCHEMA}.SP_ATTACH_MONITOR({sql_str(monitor_id)})")


def detach_monitor(session, monitor_id: str) -> str:
    return _call(session, f"CALL {DQ_SCHEMA}.SP_DETACH_MONITOR({sql_str(monitor_id)})")


def set_monitor_enabled(session, monitor_id: str, enabled: bool) -> str:
    return _call(
        session,
        f"CALL {DQ_SCHEMA}.SP_SET_MONITOR_ENABLED({sql_str(monitor_id)}, "
        f"{'TRUE' if enabled else 'FALSE'})",
    )


def update_monitor_threshold(session, monitor_id: str, operator: str,
                             threshold: float, severity: str, sla_hours: int,
                             steward_id: str | None) -> str:
    """Threshold tuning is the most common change a steward requests, so it is a
    first-class edit rather than a delete-and-recreate."""
    stmt = f"""
    UPDATE {DQ_SCHEMA}.MONITOR_CONFIG
       SET threshold_operator = {sql_str(operator)},
           threshold_value    = {float(threshold)},
           severity           = {sql_str(severity)},
           sla_hours          = {int(sla_hours)},
           steward_id         = {sql_str(steward_id)},
           updated_at         = CURRENT_TIMESTAMP()
     WHERE monitor_id = {sql_str(monitor_id)}
    """
    session.sql(stmt).collect()
    return f"Updated monitor {monitor_id}"


def set_schedule_bulk(session, schedule: str, layer: str | None,
                      domain: str | None) -> str:
    stmt = (
        f"CALL {DQ_SCHEMA}.SP_SET_SCHEDULE_BULK("
        f"{sql_str(schedule)}, {sql_str(layer)}, {sql_str(domain)})"
    )
    return _call(session, stmt)


def sync_attachments(session) -> str:
    return _call(session, f"CALL {DQ_SCHEMA}.SP_SYNC_ATTACHMENTS()")


# ---------------------------------------------------------------------------
# Rules
# ---------------------------------------------------------------------------

def create_custom_dmf(session, *, name: str, arg_defs: str, returns: str,
                      body: str, comment: str) -> str:
    """Create a custom Data Metric Function.

    ``arg_defs`` is the inside of the TABLE(...) argument, e.g.
    ``arg_email VARCHAR`` or ``arg_gross NUMBER, arg_fee NUMBER``.

    Two constraints are enforced by Snowflake and worth surfacing in the UI:
    the body must be a single SELECT returning one scalar, and it may not call
    non-deterministic functions such as CURRENT_TIMESTAMP — use
    SNOWFLAKE.CORE.DATA_METRIC_SCHEDULED_TIME() instead.
    """
    ddl = f"""
    CREATE OR REPLACE DATA METRIC FUNCTION {DQ_SCHEMA}.{name}(
        arg_t TABLE({arg_defs})
    )
    RETURNS {returns}
    COMMENT = {sql_str(comment)}
    AS
    $$
    {body}
    $$
    """
    session.sql(ddl).collect()
    return f"Created data metric function {name}"


def register_rule(session, *, rule_id: str, rule_name: str, metric_database: str,
                  metric_schema: str, metric_name: str, rule_scope: str,
                  rule_category: str, is_custom: bool, operator: str,
                  threshold: float, severity: str, description: str,
                  remediation_hint: str, supports_scan: bool,
                  drill_predicate: str | None) -> str:
    stmt = f"""
    MERGE INTO {DQ_SCHEMA}.RULE_LIBRARY t
    USING (SELECT {sql_str(rule_id)} AS rule_id) s
       ON t.rule_id = s.rule_id
    WHEN MATCHED THEN UPDATE SET
        rule_name = {sql_str(rule_name)},
        rule_category = {sql_str(rule_category)},
        default_operator = {sql_str(operator)},
        default_threshold = {float(threshold)},
        default_severity = {sql_str(severity)},
        description = {sql_str(description)},
        remediation_hint = {sql_str(remediation_hint)},
        drill_down_predicate = {sql_str(drill_predicate)}
    WHEN NOT MATCHED THEN INSERT
        (rule_id, rule_name, metric_database, metric_schema, metric_name,
         rule_scope, rule_category, is_custom, default_operator, default_threshold,
         default_severity, description, remediation_hint, supports_metric_scan,
         drill_down_predicate, is_active)
    VALUES
        ({sql_str(rule_id)}, {sql_str(rule_name)}, {sql_str(metric_database)},
         {sql_str(metric_schema)}, {sql_str(metric_name)}, {sql_str(rule_scope)},
         {sql_str(rule_category)}, {'TRUE' if is_custom else 'FALSE'},
         {sql_str(operator)}, {float(threshold)}, {sql_str(severity)},
         {sql_str(description)}, {sql_str(remediation_hint)},
         {'TRUE' if supports_scan else 'FALSE'}, {sql_str(drill_predicate)}, TRUE)
    """
    session.sql(stmt).collect()
    return f"Registered rule {rule_id}"


# ---------------------------------------------------------------------------
# Ops monitors
# ---------------------------------------------------------------------------

def register_ops_monitor(session, *, object_type: str, database: str, schema: str,
                         object_name: str, check_type: str,
                         threshold: float | None, severity: str,
                         domain: str | None, steward_id: str | None,
                         business_context: str | None) -> str:
    """Ops monitor ids use the same deterministic hash as the seed script, so
    re-registering the same check updates rather than duplicating."""
    stmt = f"""
    MERGE INTO {DQ_SCHEMA}.OPS_MONITOR_CONFIG t
    USING (
        SELECT 'OPS_' || SUBSTR(SHA2(UPPER(
                 {sql_str(object_type)} || '|' || {sql_str(database)} || '|' ||
                 {sql_str(schema)} || '|' || {sql_str(object_name)} || '|' ||
                 {sql_str(check_type)})), 1, 16) AS ops_monitor_id
    ) s
       ON t.ops_monitor_id = s.ops_monitor_id
    WHEN MATCHED THEN UPDATE SET
        threshold_value = {threshold if threshold is not None else 'NULL'},
        severity = {sql_str(severity)},
        steward_id = {sql_str(steward_id)},
        business_context = {sql_str(business_context)},
        is_enabled = TRUE
    WHEN NOT MATCHED THEN INSERT
        (ops_monitor_id, object_type, object_database, object_schema, object_name,
         check_type, threshold_value, severity, domain, steward_id,
         business_context, is_enabled)
    VALUES
        (s.ops_monitor_id, {sql_str(object_type)}, {sql_str(database)},
         {sql_str(schema)}, {sql_str(object_name)}, {sql_str(check_type)},
         {threshold if threshold is not None else 'NULL'}, {sql_str(severity)},
         {sql_str(domain)}, {sql_str(steward_id)}, {sql_str(business_context)}, TRUE)
    """
    session.sql(stmt).collect()
    return f"Registered {check_type} monitor on {object_name}"


def set_ops_monitor_enabled(session, ops_monitor_id: str, enabled: bool) -> str:
    session.sql(
        f"""UPDATE {DQ_SCHEMA}.OPS_MONITOR_CONFIG
               SET is_enabled = {'TRUE' if enabled else 'FALSE'}
             WHERE ops_monitor_id = {sql_str(ops_monitor_id)}"""
    ).collect()
    return f"Ops monitor {ops_monitor_id} enabled={enabled}"


def collect_ops_health(session) -> str:
    return _call(session, f"CALL {DQ_SCHEMA}.SP_COLLECT_OPS_HEALTH()")


# ---------------------------------------------------------------------------
# Alerts
# ---------------------------------------------------------------------------

def upsert_alert(session, *, alert_id: str, alert_name: str, alert_type: str,
                 description: str, severity_filter: str | None,
                 domain_filter: str | None, min_issue_count: int, schedule: str,
                 channel: str, recipients: str | None,
                 notification_integration: str | None) -> str:
    stmt = f"""
    MERGE INTO {DQ_SCHEMA}.ALERT_CONFIG t
    USING (SELECT {sql_str(alert_id)} AS alert_id) s
       ON t.alert_id = s.alert_id
    WHEN MATCHED THEN UPDATE SET
        alert_name = {sql_str(alert_name)},
        alert_type = {sql_str(alert_type)},
        description = {sql_str(description)},
        severity_filter = {sql_str(severity_filter)},
        domain_filter = {sql_str(domain_filter)},
        min_issue_count = {int(min_issue_count)},
        schedule = {sql_str(schedule)},
        channel = {sql_str(channel)},
        recipients = {sql_str(recipients)},
        notification_integration = {sql_str(notification_integration)}
    WHEN NOT MATCHED THEN INSERT
        (alert_id, alert_name, alert_type, description, severity_filter,
         domain_filter, min_issue_count, schedule, channel, recipients,
         notification_integration, is_enabled, is_deployed)
    VALUES
        ({sql_str(alert_id)}, {sql_str(alert_name)}, {sql_str(alert_type)},
         {sql_str(description)}, {sql_str(severity_filter)}, {sql_str(domain_filter)},
         {int(min_issue_count)}, {sql_str(schedule)}, {sql_str(channel)},
         {sql_str(recipients)}, {sql_str(notification_integration)}, TRUE, FALSE)
    """
    session.sql(stmt).collect()
    return f"Saved alert {alert_id}"


def deploy_alert(session, alert_id: str) -> str:
    return _call(session, f"CALL {DQ_SCHEMA}.SP_DEPLOY_ALERT({sql_str(alert_id)})")


def set_alert_enabled(session, alert_id: str, enabled: bool) -> str:
    return _call(
        session,
        f"CALL {DQ_SCHEMA}.SP_SET_ALERT_ENABLED({sql_str(alert_id)}, "
        f"{'TRUE' if enabled else 'FALSE'})",
    )


def test_fire_alert(session, alert_id: str) -> str:
    """Run the digest immediately, bypassing the schedule. Confirms the whole
    notification path works before anyone waits on a real incident."""
    return _call(session, f"CALL {DQ_SCHEMA}.SP_SEND_DQ_DIGEST({sql_str(alert_id)})")


# ---------------------------------------------------------------------------
# Stewards and orchestration
# ---------------------------------------------------------------------------

def upsert_steward(session, *, steward_id: str, name: str, email: str,
                   slack: str | None, role_title: str | None, domain: str | None,
                   snowflake_user: str | None) -> str:
    stmt = f"""
    MERGE INTO {DQ_SCHEMA}.STEWARD t
    USING (SELECT {sql_str(steward_id)} AS steward_id) s
       ON t.steward_id = s.steward_id
    WHEN MATCHED THEN UPDATE SET
        steward_name = {sql_str(name)}, email = {sql_str(email)},
        slack_handle = {sql_str(slack)}, role_title = {sql_str(role_title)},
        domain = {sql_str(domain)}, snowflake_user = {sql_str(snowflake_user)},
        is_active = TRUE
    WHEN NOT MATCHED THEN INSERT
        (steward_id, steward_name, email, slack_handle, role_title, domain,
         snowflake_user, is_active)
    VALUES
        ({sql_str(steward_id)}, {sql_str(name)}, {sql_str(email)}, {sql_str(slack)},
         {sql_str(role_title)}, {sql_str(domain)}, {sql_str(snowflake_user)}, TRUE)
    """
    session.sql(stmt).collect()
    return f"Saved steward {steward_id}"


def run_dq_cycle(session) -> str:
    return _call(session, f"CALL {DQ_SCHEMA}.SP_RUN_DQ_CYCLE()")


def snapshot_results(session, lookback_hours: int = 48) -> str:
    return _call(
        session,
        f"CALL {DQ_SCHEMA}.SP_SNAPSHOT_DMF_RESULTS({int(lookback_hours)})",
    )


def evaluate_monitors(session) -> str:
    return _call(session, f"CALL {DQ_SCHEMA}.SP_EVALUATE_MONITORS()")
