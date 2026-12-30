"""Command Center — the single pane of glass.

The reference overview answers four questions:
  1. Can I trust the data right now?           (health score + failing monitors)
  2. What needs a human today?                 (critical + SLA-breached issues)
  3. Are the pipelines that produce it healthy? (ops status)
  4. Where is the problem concentrated?         (domain / layer / category)
"""

from __future__ import annotations

import altair as alt
import streamlit as st

from lib import queries as q
from lib.config import SEVERITY_COLOR
from lib.ui import (
    empty_state,
    fmt_num,
    metric_row,
    page_header,
    severity_badge,
    sla_badge,
    threshold_text,
)


def render(session) -> None:
    page_header(
        "Data Quality Command Center",
        "Live quality posture across your data — monitor, investigate, resolve.",
        ":material/monitoring:",
    )

    kpis = q.summary_kpis(session)
    if not kpis:
        empty_state("Control plane returned no data.", "Check the DQ schema is deployed.")
        return

    evaluated = (kpis.get("MONITORS_PASSING") or 0) + (kpis.get("MONITORS_FAILING") or 0)
    health = round(100.0 * (kpis.get("MONITORS_PASSING") or 0) / evaluated, 1) if evaluated else None

    # --- Headline strip ----------------------------------------------------
    metric_row([
        {
            "label": "Health score",
            "value": f"{health}%" if health is not None else "awaiting data",
            "delta": f"{int(kpis.get('MONITORS_FAILING') or 0)} failing",
            "delta_color": "inverse" if (kpis.get("MONITORS_FAILING") or 0) else "off",
            "help": "Share of evaluated monitors currently within threshold.",
        },
        {
            "label": "Open issues",
            "value": int(kpis.get("OPEN_ISSUES") or 0),
            "delta": f"{int(kpis.get('CRITICAL_ISSUES') or 0)} critical",
            "delta_color": "inverse" if (kpis.get("CRITICAL_ISSUES") or 0) else "off",
            "help": "Issues awaiting steward action.",
        },
        {
            "label": "SLA breached",
            "value": int(kpis.get("SLA_BREACHED") or 0),
            "delta": f"{int(kpis.get('SLA_AT_RISK') or 0)} at risk",
            "delta_color": "inverse" if (kpis.get("SLA_BREACHED") or 0) else "off",
            "help": "Past the remediation window agreed with the steward.",
        },
        {
            "label": "Pipeline health",
            "value": f"{int(kpis.get('OPS_FAILED') or 0)} failed",
            "delta": f"{int(kpis.get('OPS_WARNING') or 0)} warning",
            "delta_color": "inverse" if (kpis.get("OPS_FAILED") or 0) else "off",
            "help": "Dynamic table refreshes, tasks and procedures.",
        },
        {
            "label": "Mean time to resolve",
            "value": f"{fmt_num(kpis.get('MTTR_HOURS'), 1)}h",
            "delta": f"{int(kpis.get('RESOLVED_30D') or 0)} resolved / 30d",
            "delta_color": "off",
            "help": "Trailing 30 days, detection to resolution.",
        },
    ])

    if (kpis.get("MONITORS_NO_DATA") or 0) > 0:
        st.caption(
            f"{int(kpis['MONITORS_NO_DATA'])} monitor(s) have no measurement yet — "
            "newly attached DMFs report on their first scheduled evaluation."
        )

    st.divider()

    # --- What needs attention ---------------------------------------------
    left, right = st.columns([3, 2], gap="large")

    with left:
        st.subheader("Needs attention now")
        issues = q.open_issues(session)
        if issues.empty:
            empty_state(
                "No open issues.",
                "Either everything is within threshold, or the first evaluation cycle "
                "has not completed yet.",
            )
        else:
            priority = issues[
                (issues["SEVERITY"].isin(["CRITICAL", "HIGH"]))
                | (issues["SLA_STATE"] == "BREACHED")
            ].head(8)
            if priority.empty:
                priority = issues.head(8)

            for _, row in priority.iterrows():
                cols = st.columns([5, 2, 2])
                with cols[0]:
                    st.markdown(
                        f"**{row['RULE_NAME']}** — `{row['TARGET_FQN'].split('.', 1)[-1]}`"
                        + (f" · `{row['TARGET_COLUMN']}`" if row["TARGET_COLUMN"] else "")
                    )
                    st.caption(
                        f"measured {fmt_num(row['MEASURED_VALUE'], 2)} · expected "
                        f"{threshold_text(row['THRESHOLD_OPERATOR'], row['THRESHOLD_VALUE'])}"
                        f" · {row['DOMAIN']} / {row['LAYER']}"
                        f" · {row['STEWARD_NAME'] or 'unassigned'}"
                    )
                with cols[1]:
                    st.markdown(severity_badge(row["SEVERITY"]))
                with cols[2]:
                    st.markdown(sla_badge(row["SLA_STATE"]))

            if len(issues) > len(priority):
                st.caption(f"Showing {len(priority)} of {len(issues)} open issues — see Issue Queue.")

    with right:
        st.subheader("Open issues by severity")
        issues = q.open_issues(session)
        if issues.empty:
            empty_state("Nothing to chart yet.")
        else:
            counts = issues.groupby("SEVERITY").size().reset_index(name="count")
            chart = (
                alt.Chart(counts)
                .mark_arc(innerRadius=55)
                .encode(
                    theta=alt.Theta("count:Q"),
                    color=alt.Color(
                        "SEVERITY:N",
                        scale=alt.Scale(
                            domain=list(SEVERITY_COLOR.keys()),
                            range=list(SEVERITY_COLOR.values()),
                        ),
                        legend=alt.Legend(title=None, orient="bottom"),
                    ),
                    tooltip=["SEVERITY", "count"],
                )
                .properties(height=240)
            )
            st.altair_chart(chart, use_container_width=True)

    st.divider()

    # --- Where the problems are -------------------------------------------
    st.subheader("Where the problems are")
    tab_domain, tab_layer, tab_category, tab_object = st.tabs(
        ["By source system", "By layer", "By quality dimension", "Worst objects"]
    )

    with tab_domain:
        dom = q.health_by_domain(session)
        if dom.empty:
            empty_state("No monitors configured.")
        else:
            st.altair_chart(
                alt.Chart(dom)
                .mark_bar()
                .encode(
                    x=alt.X("HEALTH_SCORE:Q", title="Health score %", scale=alt.Scale(domain=[0, 100])),
                    y=alt.Y("DOMAIN:N", sort="x", title=None),
                    color=alt.Color(
                        "HEALTH_SCORE:Q",
                        scale=alt.Scale(scheme="redyellowgreen", domain=[0, 100]),
                        legend=None,
                    ),
                    tooltip=["DOMAIN", "HEALTH_SCORE", "MONITORS_TOTAL",
                             "MONITORS_PASSING", "MONITORS_FAILING"],
                )
                .properties(height=max(180, 42 * len(dom))),
                use_container_width=True,
            )
            st.dataframe(dom, use_container_width=True, hide_index=True)

    with tab_layer:
        lay = q.health_by_layer(session)
        if lay.empty:
            empty_state("No monitors configured.")
        else:
            st.altair_chart(
                alt.Chart(lay)
                .mark_bar()
                .encode(
                    x=alt.X("LAYER:N", title=None),
                    y=alt.Y("HEALTH_SCORE:Q", title="Health score %", scale=alt.Scale(domain=[0, 100])),
                    color=alt.Color(
                        "HEALTH_SCORE:Q",
                        scale=alt.Scale(scheme="redyellowgreen", domain=[0, 100]),
                        legend=None,
                    ),
                    tooltip=["LAYER", "HEALTH_SCORE", "MONITORS_TOTAL", "MONITORS_FAILING"],
                )
                .properties(height=260),
                use_container_width=True,
            )
            st.caption(
                "Use the layer breakdown to locate where defects were detected."
            )

    with tab_category:
        cat = q.category_breakdown(session)
        if cat.empty:
            empty_state("No monitors configured.")
        else:
            st.altair_chart(
                alt.Chart(cat)
                .mark_bar()
                .encode(
                    x=alt.X("MONITORS_FAILING:Q", title="Failing monitors"),
                    y=alt.Y("RULE_CATEGORY:N", sort="-x", title=None),
                    tooltip=["RULE_CATEGORY", "MONITORS_TOTAL", "MONITORS_FAILING", "HEALTH_SCORE"],
                )
                .properties(height=max(180, 40 * len(cat))),
                use_container_width=True,
            )
            st.dataframe(cat, use_container_width=True, hide_index=True)

    with tab_object:
        obj = q.health_by_object(session)
        if obj.empty:
            empty_state("No monitors configured.")
        else:
            st.dataframe(
                obj.head(20),
                use_container_width=True,
                hide_index=True,
                column_config={
                    "HEALTH_SCORE": st.column_config.ProgressColumn(
                        "Health", min_value=0, max_value=100, format="%.0f%%"
                    ),
                    "TARGET_FQN": st.column_config.TextColumn("Object", width="large"),
                },
            )
