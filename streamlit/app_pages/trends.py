"""Trends — is quality getting better, and who is carrying the load.

Two audiences:
  * Leadership wants the direction of travel and time-to-resolve, not a row count.
  * The data engineering lead wants to know which causes recur, because a recurring
    root cause is a process problem rather than 40 separate data problems.
"""

from __future__ import annotations

import altair as alt
import streamlit as st

from lib import queries as q
from lib.ui import empty_state, fmt_num, page_header


def render(session) -> None:
    page_header(
        "Trends & Scorecard",
        "Direction of travel, resolution performance and recurring causes.",
        ":material/trending_up:",
    )

    tab_health, tab_issues, tab_causes, tab_stewards = st.tabs(
        ["Health over time", "Detected vs resolved", "Recurring causes", "Steward workload"]
    )

    with tab_health:
        _render_health_trend(session)
    with tab_issues:
        _render_issue_trend(session)
    with tab_causes:
        _render_causes(session)
    with tab_stewards:
        _render_stewards(session)


def _render_health_trend(session) -> None:
    st.caption(
        "Derived from raw measurements rather than the daily scorecard, so it is "
        "populated from the very first evaluation instead of waiting a day."
    )
    days = st.slider("Window (days)", 1, 30, 7)
    trend = q.measurement_trend(session, days=days)

    if trend.empty:
        empty_state(
            "No measurements in this window.",
            "Run an evaluation cycle from the Admin page.",
        )
    elif len(trend) < 2:
        st.info(
            "Only one evaluation window so far — a trend needs at least two. "
            f"Current pass rate: {fmt_num(trend.iloc[0]['HEALTH_SCORE'], 1)}%",
            icon=":material/info:",
        )
    else:
        line = (
            alt.Chart(trend)
            .mark_area(
                line={"color": "#1E88E5"},
                color=alt.Gradient(
                    gradient="linear",
                    stops=[
                        alt.GradientStop(color="#1E88E5", offset=1),
                        alt.GradientStop(color="white", offset=0),
                    ],
                    x1=1, x2=1, y1=1, y2=0,
                ),
            )
            .encode(
                x=alt.X("HOUR:T", title=None),
                y=alt.Y("HEALTH_SCORE:Q", title="Pass rate %", scale=alt.Scale(domain=[0, 100])),
                tooltip=["HOUR:T", "HEALTH_SCORE:Q", "EVALUATIONS:Q", "PASSING:Q"],
            )
            .properties(height=320)
        )
        st.altair_chart(line, use_container_width=True)

        c = st.columns(3)
        c[0].metric("Latest pass rate", f"{fmt_num(trend.iloc[-1]['HEALTH_SCORE'], 1)}%", border=True)
        c[1].metric(
            "Change over window",
            f"{fmt_num(trend.iloc[-1]['HEALTH_SCORE'] - trend.iloc[0]['HEALTH_SCORE'], 1)} pts",
            border=True,
        )
        c[2].metric("Evaluations", int(trend["EVALUATIONS"].sum()), border=True)

    st.divider()
    st.subheader("Daily scorecard snapshots")
    st.caption(
        "Written by TASK_DQ_SCORECARD each morning. Retains the long-run trend beyond "
        "the DMF result window, which is what executive reporting needs."
    )
    card = q.scorecard(session, grain="ACCOUNT")
    if card.empty:
        empty_state(
            "No scorecard snapshots yet.",
            "The daily task writes the first one at 06:00 ET, or trigger it from Admin.",
        )
    else:
        st.dataframe(card, use_container_width=True, hide_index=True)


def _render_issue_trend(session) -> None:
    trend = q.issue_trend(session)
    if trend.empty or trend[["DETECTED", "RESOLVED"]].sum().sum() == 0:
        empty_state("No issue activity recorded yet.")
        return

    melted = trend.melt(
        id_vars=["DAY"], value_vars=["DETECTED", "RESOLVED"],
        var_name="event", value_name="count",
    )
    st.altair_chart(
        alt.Chart(melted)
        .mark_bar()
        .encode(
            x=alt.X("DAY:T", title=None),
            y=alt.Y("count:Q", title="Issues"),
            color=alt.Color(
                "event:N",
                scale=alt.Scale(domain=["DETECTED", "RESOLVED"], range=["#B3261E", "#2E7D32"]),
                legend=alt.Legend(title=None, orient="bottom"),
            ),
            xOffset="event:N",
            tooltip=["DAY:T", "event:N", "count:Q"],
        )
        .properties(height=320),
        use_container_width=True,
    )
    st.caption(
        "Resolved consistently below detected means the backlog is growing — "
        "either thresholds are too tight or remediation capacity is short."
    )

    hist = q.all_issues(session, days=30)
    if hist.empty:
        return

    resolved = hist[hist["RESOLVED_AT"].notna()]
    c = st.columns(4)
    c[0].metric("Detected (30d)", len(hist), border=True)
    c[1].metric("Resolved (30d)", len(resolved), border=True)
    c[2].metric(
        "Auto-resolved", int((resolved["RESOLVED_BY"] == "SYSTEM").sum()), border=True,
        help="Closed automatically when the metric returned to threshold.",
    )
    c[3].metric(
        "False positives", int((hist["STATUS"] == "FALSE_POSITIVE").sum()), border=True,
        help="A high count suggests thresholds need tuning.",
    )


def _render_causes(session) -> None:
    st.caption(
        "Root causes recorded by stewards at resolution. A cause that recurs is a "
        "process or pipeline problem, not a series of unrelated data problems."
    )
    hist = q.all_issues(session, days=30)
    if hist.empty:
        empty_state("No issue history yet.")
        return

    causes = hist[hist["ROOT_CAUSE_CATEGORY"].notna()]
    if causes.empty:
        empty_state(
            "No root causes recorded yet.",
            "Stewards select a root cause when they resolve an issue in the Issue Queue.",
        )
    else:
        counts = causes["ROOT_CAUSE_CATEGORY"].value_counts().reset_index()
        counts.columns = ["root_cause", "issues"]
        st.altair_chart(
            alt.Chart(counts)
            .mark_bar()
            .encode(
                x=alt.X("issues:Q", title="Issues"),
                y=alt.Y("root_cause:N", sort="-x", title=None),
                tooltip=["root_cause", "issues"],
            )
            .properties(height=max(200, 38 * len(counts))),
            use_container_width=True,
        )

    st.divider()
    st.subheader("Most frequently failing checks")
    st.caption("Ranked by how many consecutive evaluations have failed.")
    repeat = hist.nlargest(15, "OCCURRENCE_COUNT")[
        ["RULE_NAME", "TARGET_FQN", "TARGET_COLUMN", "OCCURRENCE_COUNT",
         "SEVERITY", "STATUS", "DOMAIN"]
    ]
    st.dataframe(repeat, use_container_width=True, hide_index=True)


def _render_stewards(session) -> None:
    load = q.steward_workload(session)
    if load.empty:
        empty_state("No stewards configured.")
        return

    st.altair_chart(
        alt.Chart(load)
        .mark_bar()
        .encode(
            x=alt.X("OPEN_ISSUES:Q", title="Open issues"),
            y=alt.Y("STEWARD_NAME:N", sort="-x", title=None),
            color=alt.Color("DOMAIN:N", legend=alt.Legend(title="Domain", orient="bottom")),
            tooltip=["STEWARD_NAME", "DOMAIN", "OPEN_ISSUES", "CRITICAL_ISSUES",
                     "SLA_BREACHED", "AVG_AGE_HOURS"],
        )
        .properties(height=max(200, 42 * len(load))),
        use_container_width=True,
    )

    st.dataframe(
        load, use_container_width=True, hide_index=True,
        column_config={
            "OPEN_ISSUES": st.column_config.NumberColumn("Open"),
            "CRITICAL_ISSUES": st.column_config.NumberColumn("Critical"),
            "SLA_BREACHED": st.column_config.NumberColumn("Breached"),
            "SLA_AT_RISK": st.column_config.NumberColumn("At risk"),
            "AVG_AGE_HOURS": st.column_config.NumberColumn("Avg age (h)"),
        },
    )
    st.caption(
        "Concentration on one steward is a bus-factor risk as much as a capacity one."
    )
