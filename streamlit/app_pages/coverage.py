"""Coverage — what is not being watched.

Configured and measured coverage are distinct. This reference page uses the
wider framework's inventory; the pilot uses an explicit output allowlist.
"""

from __future__ import annotations

import altair as alt
import pandas as pd
import streamlit as st

from lib import actions, queries as q
from lib.config import SCHEDULE_PRESETS
from lib.ui import empty_state, page_header, result_message


def render(session) -> None:
    page_header(
        "Coverage",
        "Which objects are monitored, which are blind spots, and how to close the gap.",
        ":material/radar:",
    )

    cov = q.coverage(session)
    if cov.empty:
        empty_state("Could not read object inventory.")
        return

    monitored = cov[~cov["IS_UNMONITORED"]]
    unmonitored = cov[cov["IS_UNMONITORED"]]
    pct = round(100.0 * len(monitored) / len(cov), 1) if len(cov) else 0

    m = st.columns(4)
    m[0].metric("Objects in scope", len(cov), border=True)
    m[1].metric("Monitored", len(monitored), border=True)
    m[2].metric(
        "Unmonitored", len(unmonitored), border=True, delta_color="inverse",
        delta="blind spots" if len(unmonitored) else None,
    )
    m[3].metric("Coverage", f"{pct}%", border=True)

    st.divider()

    left, right = st.columns([3, 2], gap="large")

    with left:
        st.subheader("Coverage by layer")
        by_layer = (
            cov.groupby("LAYER")
            .agg(objects=("TARGET_FQN", "count"),
                 monitored=("IS_UNMONITORED", lambda s: int((~s).sum())))
            .reset_index()
        )
        by_layer["coverage_pct"] = (
            100.0 * by_layer["monitored"] / by_layer["objects"]
        ).round(1)
        st.altair_chart(
            alt.Chart(by_layer)
            .mark_bar()
            .encode(
                x=alt.X("LAYER:N", title=None),
                y=alt.Y("coverage_pct:Q", title="Coverage %", scale=alt.Scale(domain=[0, 100])),
                color=alt.Color(
                    "coverage_pct:Q",
                    scale=alt.Scale(scheme="redyellowgreen", domain=[0, 100]),
                    legend=None,
                ),
                tooltip=["LAYER", "objects", "monitored", "coverage_pct"],
            )
            .properties(height=280),
            use_container_width=True,
        )
        st.dataframe(by_layer, use_container_width=True, hide_index=True)

    with right:
        st.subheader("Quality dimensions covered")
        st.caption(
            "An object with only a row-count check is technically monitored but "
            "unprotected against nulls, duplicates or staleness."
        )
        cats = monitored["CATEGORIES_COVERED"].dropna()
        if cats.empty:
            empty_state("No categories recorded.")
        else:
            exploded = (
                cats.str.split(", ").explode().str.strip().value_counts().reset_index()
            )
            exploded.columns = ["category", "objects"]
            st.altair_chart(
                alt.Chart(exploded)
                .mark_bar()
                .encode(
                    x=alt.X("objects:Q", title="Objects covered"),
                    y=alt.Y("category:N", sort="-x", title=None),
                    tooltip=["category", "objects"],
                )
                .properties(height=max(200, 34 * len(exploded))),
                use_container_width=True,
            )

    st.divider()

    if not unmonitored.empty:
        st.subheader("Blind spots")
        st.caption("Sorted by row count — the largest unmonitored objects carry the most risk.")
        st.dataframe(
            unmonitored[["TARGET_FQN", "OBJ_TYPE", "LAYER", "ROW_COUNT"]],
            use_container_width=True, hide_index=True,
            column_config={
                "TARGET_FQN": st.column_config.TextColumn("Object", width="large"),
                "ROW_COUNT": st.column_config.NumberColumn("Rows"),
            },
        )
        _render_bulk_onboard(session, unmonitored)
    else:
        st.success("Every object in scope has at least one monitor.", icon=":material/check_circle:")

    st.divider()
    st.subheader("Full inventory")
    st.dataframe(
        cov[["TARGET_FQN", "OBJ_TYPE", "LAYER", "ROW_COUNT", "MONITOR_COUNT",
             "ATTACHED_COUNT", "CATEGORIES_COVERED"]],
        use_container_width=True, hide_index=True,
        column_config={"TARGET_FQN": st.column_config.TextColumn("Object", width="large")},
    )


def _render_bulk_onboard(session, unmonitored: pd.DataFrame) -> None:
    """Apply a baseline of checks to unmonitored objects in one action.

    The baseline is deliberately conservative — volume and freshness only. Both
    are table- or timestamp-scoped, so they can be applied without knowing
    anything about the object's business meaning. Column-level rules need human
    judgement about which column matters and are left to the Monitors page.
    """
    st.subheader("Close the gap")
    st.caption(
        "Applies a conservative baseline: a row-count floor, plus a freshness check "
        "where a suitable timestamp column exists. Column-level rules need a human "
        "decision about which column matters, so they are not applied automatically."
    )

    stewards = q.stewards(session)
    rules = q.rules(session)

    with st.form("bulk_onboard"):
        c1, c2, c3 = st.columns(3)
        with c1:
            targets = st.multiselect(
                "Objects", unmonitored["TARGET_FQN"].tolist(),
            )
        with c2:
            names = stewards["STEWARD_NAME"].tolist()
            stw = st.selectbox("Assign steward", names)
            sched = st.selectbox("Cadence", SCHEDULE_PRESETS, index=3)
        with c3:
            add_volume = st.toggle("Row count floor", value=True)
            add_freshness = st.toggle("Freshness", value=True)
            attach_now = st.toggle("Attach immediately", value=False)

        if st.form_submit_button("Apply baseline", type="primary", icon=":material/playlist_add:"):
            if not targets:
                st.error("Select at least one object.", icon=":material/error:")
                return
            if not (add_volume or add_freshness):
                st.error("Select at least one baseline check.", icon=":material/error:")
                return

            sid = stewards[stewards["STEWARD_NAME"] == stw].iloc[0]["STEWARD_ID"]
            has_volume = not rules.empty and "R_ROW_COUNT" in set(rules["RULE_ID"])
            has_fresh = not rules.empty and "R_FRESHNESS" in set(rules["RULE_ID"])
            if (add_volume and not has_volume) or (add_freshness and not has_fresh):
                st.error("The selected baseline checks require matching seeded rules.")
                return
            results, failures = [], []

            for fqn in targets:
                db, schema, obj = fqn.split(".")
                obj_type = unmonitored[unmonitored["TARGET_FQN"] == fqn].iloc[0]["OBJ_TYPE"]
                row_count = unmonitored[unmonitored["TARGET_FQN"] == fqn].iloc[0]["ROW_COUNT"]

                if add_volume and has_volume:
                    # Floor at 80% of current volume: catches a truncated load
                    # without firing on normal churn.
                    floor = max(1, int((row_count or 1) * 0.8))
                    try:
                        results.append(actions.register_monitor(
                            session, rule_id="R_ROW_COUNT", database=db, schema=schema,
                            object_name=obj, object_type=obj_type, column=None,
                            arguments=None, schedule=sched, operator=">=",
                            threshold=float(floor), severity="HIGH", domain=None,
                            layer=schema, steward_id=sid, sla_hours=24,
                            business_context="Baseline volume floor applied from coverage analysis.",
                            auto_attach=attach_now,
                        ))
                    except Exception as exc:
                        failures.append(f"{fqn} volume: {exc}")

                if add_freshness and has_fresh:
                    cols = q.columns_for_object(session, db, schema, obj)
                    ts_cols = cols[cols["DATA_TYPE"].str.upper().str.startswith(("TIMESTAMP", "DATE"))]
                    if ts_cols.empty:
                        continue
                    # Prefer an explicit modification timestamp over any date column.
                    preferred = ts_cols[
                        ts_cols["COLUMN_NAME"].str.upper().str.contains(
                            "UPDATED|MODIFIED|REFRESH|LOAD"
                        )
                    ]
                    ts_col = (preferred if not preferred.empty else ts_cols).iloc[0]["COLUMN_NAME"]
                    try:
                        results.append(actions.register_monitor(
                            session, rule_id="R_FRESHNESS", database=db, schema=schema,
                            object_name=obj, object_type=obj_type, column=ts_col,
                            arguments=None, schedule=sched, operator="<=",
                            threshold=86400.0, severity="HIGH", domain=None,
                            layer=schema, steward_id=sid, sla_hours=12,
                            business_context=f"Baseline freshness on {ts_col} (24h) from coverage analysis.",
                            auto_attach=attach_now,
                        ))
                    except Exception as exc:
                        failures.append(f"{fqn} freshness: {exc}")

            actions.clear_caches()
            result_message(f"Created {len(results)} monitor(s) across {len(targets)} object(s)")
            if failures:
                with st.expander(f"{len(failures)} did not apply"):
                    for f in failures:
                        st.caption(f)
