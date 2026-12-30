"""Framework-wide constants.

Only presentation and vocabulary constants belong here. Rules, thresholds,
stewards, monitored objects, domains and layer names all live in the DQ control
plane in Snowflake, so this app can be deployed against any environment without
editing this file.

DB and DQ_SCHEMA are resolved at runtime from the session, not hard-coded, so
the same code works in every deployment: the app is always deployed into its own
control-plane database.
"""

from __future__ import annotations


def _resolve_db(session) -> str:
    """Return the database the app is running in, stripping Snowflake's quotes."""
    try:
        db = session.sql("SELECT CURRENT_DATABASE()").collect()[0][0]
        return db.strip('"') if db else "UNKNOWN"
    except Exception:
        return "UNKNOWN"


def _resolve_schema(session) -> str:
    """Return fully qualified control-plane schema (db.schema)."""
    try:
        db  = session.sql("SELECT CURRENT_DATABASE()").collect()[0][0].strip('"')
        sch = session.sql("SELECT CURRENT_SCHEMA()").collect()[0][0].strip('"')
        return f"{db}.{sch}"
    except Exception:
        return "UNKNOWN"


def get_domains(session) -> dict[str, str]:
    """Domain code -> ingestion path description, read from DOMAIN_REGISTRY.

    Returns an empty dict if the table exists but has no rows — the app renders
    gracefully in that state rather than failing. Falls back to an empty dict on
    any error so a missing table doesn't crash pages that just want a label.
    """
    try:
        rows = session.sql(
            "SELECT domain_code, COALESCE(ingestion_path, source_system, domain_name) AS label "
            "FROM DOMAIN_REGISTRY WHERE is_active ORDER BY display_order, domain_code"
        ).collect()
        return {r[0]: r[1] for r in rows}
    except Exception:
        return {}


def get_layers(session) -> list[str]:
    """Ordered list of layer codes, read from LAYER_REGISTRY.

    Falls back to an empty list; callers must handle that gracefully.
    """
    try:
        rows = session.sql(
            "SELECT layer_code FROM LAYER_REGISTRY WHERE is_active ORDER BY display_order"
        ).collect()
        return [r[0] for r in rows]
    except Exception:
        return []


# ---------------------------------------------------------------------------
# Static presentation constants — no business data, safe to hard-code
# ---------------------------------------------------------------------------

SEVERITIES = ["CRITICAL", "HIGH", "MEDIUM", "LOW"]
SEVERITY_RANK = {s: i for i, s in enumerate(SEVERITIES)}

SEVERITY_COLOR = {
    "CRITICAL": "#B3261E",
    "HIGH":     "#E8710A",
    "MEDIUM":   "#B58A00",
    "LOW":      "#5B6B7C",
}

SEVERITY_BADGE = {
    "CRITICAL": "red",
    "HIGH":     "orange",
    "MEDIUM":   "violet",
    "LOW":      "gray",
}

STATUS_BADGE = {
    "OPEN":           "red",
    "ACKNOWLEDGED":   "orange",
    "IN_PROGRESS":    "blue",
    "RESOLVED":       "green",
    "FALSE_POSITIVE": "gray",
    "SUPPRESSED":     "gray",
}

SLA_BADGE = {
    "BREACHED": "red",
    "AT_RISK":  "orange",
    "ON_TRACK": "green",
    "NO_SLA":   "gray",
}

OPS_STATUS_BADGE = {
    "FAILED":  "red",
    "WARNING": "orange",
    "HEALTHY": "green",
    "UNKNOWN": "gray",
}

STEWARD_STATUSES = ["ACKNOWLEDGED", "IN_PROGRESS", "RESOLVED", "FALSE_POSITIVE", "SUPPRESSED"]

ROOT_CAUSES = [
    "SOURCE_SYSTEM",
    "PIPELINE_DEFECT",
    "TRANSFORM_LOGIC",
    "UPSTREAM_SCHEMA_CHANGE",
    "EXPECTED_BUSINESS_CASE",
    "THRESHOLD_TOO_TIGHT",
]

RULE_CATEGORIES = [
    "COMPLETENESS",
    "VALIDITY",
    "UNIQUENESS",
    "FRESHNESS",
    "VOLUME",
    "CONSISTENCY",
    "INTEGRITY",
    "ACCURACY",
]

SCHEDULE_PRESETS = [
    "5 MINUTE",
    "15 MINUTE",
    "30 MINUTE",
    "60 MINUTE",
    "1440 MINUTE",
    "USING CRON 0 6 * * * UTC",
    "TRIGGER_ON_CHANGES",
]

OPS_OBJECT_TYPES = ["DYNAMIC_TABLE", "TASK", "PROCEDURE", "PIPE"]

OPS_CHECK_TYPES = {
    "DYNAMIC_TABLE": ["FAILURE", "LAG_BREACH", "REFRESH_MODE_DEGRADED"],
    "TASK":          ["FAILURE", "NOT_RUN"],
    "PROCEDURE":     ["FAILURE"],
    "PIPE":          ["FAILURE"],
}

ALERT_TYPES    = ["DQ_ISSUE", "SLA_BREACH", "OPS_FAILURE", "DIGEST"]
ALERT_CHANNELS = ["TABLE_ONLY", "EMAIL"]
