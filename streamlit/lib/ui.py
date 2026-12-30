"""Shared presentation helpers.

Kept small on purpose: these are the handful of patterns repeated across pages
(severity badges, metric strips, empty states). Page-specific layout stays in
the page module so each one reads top to bottom.
"""

from __future__ import annotations

import pandas as pd
import streamlit as st

from lib.config import (
    OPS_STATUS_BADGE,
    SEVERITY_BADGE,
    SEVERITY_RANK,
    SLA_BADGE,
    STATUS_BADGE,
)


def page_header(title: str, subtitle: str, icon: str = "") -> None:
    st.title(f"{icon} {title}".strip())
    st.caption(subtitle)


def severity_badge(severity: str) -> str:
    return f":{SEVERITY_BADGE.get(severity, 'gray')}-badge[{severity}]"


def status_badge(status: str) -> str:
    return f":{STATUS_BADGE.get(status, 'gray')}-badge[{status}]"


def sla_badge(state: str) -> str:
    return f":{SLA_BADGE.get(state, 'gray')}-badge[{state.replace('_', ' ')}]"


def ops_badge(status: str) -> str:
    return f":{OPS_STATUS_BADGE.get(status, 'gray')}-badge[{status}]"


def health_delta_color(score: float | None) -> str:
    """Traffic light thresholds used consistently wherever a score is shown."""
    if score is None or pd.isna(score):
        return "off"
    if score >= 95:
        return "normal"
    return "inverse"


def sort_by_severity(df: pd.DataFrame, column: str = "SEVERITY") -> pd.DataFrame:
    if df.empty or column not in df.columns:
        return df
    out = df.copy()
    out["_rank"] = out[column].map(SEVERITY_RANK).fillna(99)
    return out.sort_values("_rank").drop(columns="_rank")


def empty_state(message: str, hint: str | None = None) -> None:
    st.info(message, icon=":material/info:")
    if hint:
        st.caption(hint)


def metric_row(items: list[dict]) -> None:
    """Render a row of metrics.

    Each item: {label, value, help, delta, delta_color}
    """
    cols = st.columns(len(items))
    for col, item in zip(cols, items):
        with col:
            st.metric(
                label=item["label"],
                value=item["value"],
                delta=item.get("delta"),
                delta_color=item.get("delta_color", "normal"),
                help=item.get("help"),
                border=True,
            )


def fmt_num(value, decimals: int = 0) -> str:
    """Format a measured value for display, tolerating NULL and non-numerics."""
    if value is None or (isinstance(value, float) and pd.isna(value)):
        return "—"
    try:
        num = float(value)
    except (TypeError, ValueError):
        return str(value)
    if num.is_integer() and decimals == 0:
        return f"{int(num):,}"
    return f"{num:,.{decimals}f}"


def threshold_text(operator: str, value) -> str:
    return f"{operator} {fmt_num(value, 2)}"


def issue_headline(row: pd.Series) -> str:
    """One-line description of an issue, used in selectors and expanders."""
    col = f" · {row['TARGET_COLUMN']}" if row.get("TARGET_COLUMN") else ""
    return (
        f"[{row['SEVERITY']}] {row['RULE_NAME']} — "
        f"{row['TARGET_FQN'].split('.', 1)[-1]}{col} "
        f"(measured {fmt_num(row['MEASURED_VALUE'], 2)})"
    )


def caption_source(domain: str | None) -> None:
    """Show which upstream system a domain corresponds to, so a steward knows
    which pipeline owner to contact."""
    from lib.config import DOMAIN_SOURCE

    if domain and domain in DOMAIN_SOURCE:
        st.caption(f"Source: {DOMAIN_SOURCE[domain]}")


def result_message(message: str) -> None:
    """Uniform feedback for procedure results, which return a status string."""
    lowered = message.lower()
    if lowered.startswith("error") or "failed" in lowered:
        st.error(message, icon=":material/error:")
    elif "skipped" in lowered or "suppressed" in lowered:
        st.warning(message, icon=":material/warning:")
    else:
        st.success(message, icon=":material/check_circle:")
