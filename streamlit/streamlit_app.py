"""Data Quality Command Center design reference. Do not deploy this sample.

Example pages over a metadata-driven control plane.

The app holds no rules, thresholds, stewards or monitored objects of its own —
all of that lives in Snowflake, so monitoring posture changes without a redeploy.
Each page is a self-contained module under app_pages/ exposing render(session).
"""

from __future__ import annotations

import streamlit as st

st.set_page_config(
    page_title="Data Quality Command Center",
    page_icon=":material/verified:",
    layout="wide",
    initial_sidebar_state="expanded",
)

from lib import queries as q  # noqa: E402  (after set_page_config, which must run first)
from lib.session import current_user, get_session  # noqa: E402


def _sidebar_status(session) -> None:
    """Live posture in the sidebar, so context survives page navigation."""
    with st.sidebar:
        st.markdown("### Live status")
        try:
            kpis = q.summary_kpis(session)
        except Exception as exc:
            st.error("Cannot read the control plane.", icon=":material/error:")
            st.caption(str(exc)[:300])
            return

        if not kpis:
            st.caption("No data yet.")
            return

        evaluated = (kpis.get("MONITORS_PASSING") or 0) + (kpis.get("MONITORS_FAILING") or 0)
        health = round(100.0 * (kpis.get("MONITORS_PASSING") or 0) / evaluated, 1) if evaluated else None

        st.metric(
            "Health score",
            f"{health}%" if health is not None else "—",
            delta=f"{int(kpis.get('MONITORS_FAILING') or 0)} failing",
            delta_color="inverse" if (kpis.get("MONITORS_FAILING") or 0) else "off",
            border=True,
        )
        c1, c2 = st.columns(2)
        c1.metric("Open", int(kpis.get("OPEN_ISSUES") or 0), border=True)
        c2.metric("Critical", int(kpis.get("CRITICAL_ISSUES") or 0), border=True)

        if (kpis.get("SLA_BREACHED") or 0) > 0:
            st.error(f"{int(kpis['SLA_BREACHED'])} SLA breach(es)", icon=":material/timer_off:")
        if (kpis.get("OPS_FAILED") or 0) > 0:
            st.warning(f"{int(kpis['OPS_FAILED'])} pipeline failure(s)", icon=":material/warning:")

        st.divider()
        st.caption(f"Signed in as `{current_user(session)}`")
        from lib.config import _resolve_schema
        st.caption(f"Source: `{_resolve_schema(session)}`")


def main() -> None:
    session = get_session()

    from app_pages import (
        admin,
        alerts,
        coverage,
        issues,
        monitors,
        overview,
        pipeline_ops,
        rules,
        trends,
    )

    pages = [
        st.Page(lambda: overview.render(session), title="Command Center",
                icon=":material/monitoring:", default=True, url_path="overview"),
        st.Page(lambda: issues.render(session), title="Issue Queue",
                icon=":material/assignment_late:", url_path="issues"),
        st.Page(lambda: monitors.render(session), title="Monitors",
                icon=":material/rule:", url_path="monitors"),
        st.Page(lambda: rules.render(session), title="Rule Library",
                icon=":material/library_books:", url_path="rules"),
        st.Page(lambda: alerts.render(session), title="Alerts",
                icon=":material/notifications_active:", url_path="alerts"),
        st.Page(lambda: pipeline_ops.render(session), title="Pipeline Ops",
                icon=":material/account_tree:", url_path="pipeline-ops"),
        st.Page(lambda: coverage.render(session), title="Coverage",
                icon=":material/radar:", url_path="coverage"),
        st.Page(lambda: trends.render(session), title="Trends & Scorecard",
                icon=":material/trending_up:", url_path="trends"),
        st.Page(lambda: admin.render(session), title="Admin",
                icon=":material/settings:", url_path="admin"),
    ]

    navigation = st.navigation(
        {
            "Monitor": pages[0:2],
            "Configure": pages[2:5],
            "Operate": pages[5:8],
            "Manage": pages[8:],
        }
    )

    _sidebar_status(session)
    navigation.run()


if __name__ == "__main__":
    main()
