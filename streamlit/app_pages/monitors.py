"""Monitors — attach, tune and retire data quality checks.

A monitor is one rule bound to one object (and optionally one column) with its
own threshold, cadence, severity, steward and SLA. Adding monitoring is a
configuration action here, not a code change.

Attachment and enablement are deliberately separate:
  * is_enabled  = whether the framework evaluates and raises issues
  * is_attached = whether the DMF exists in Snowflake and is being billed
Disabling silences a noisy check while keeping history; detaching stops the cost.
"""

from __future__ import annotations

import pandas as pd
import streamlit as st

from lib import actions, queries as q
from lib.config import (
    RULE_CATEGORIES,
    SCHEDULE_PRESETS,
    SEVERITIES,
    get_layers,
)
from lib.ui import empty_state, fmt_num, page_header, result_message, severity_badge


def render(session) -> None:
    page_header(
        "Monitors",
        "Bind quality rules to tables, dynamic tables and columns.",
        ":material/rule:",
    )

    tab_active, tab_add, tab_bulk = st.tabs(
        ["Active monitors", "Add a monitor", "Cadence & cost"]
    )

    with tab_active:
        _render_active(session)
    with tab_add:
        _render_add(session)
    with tab_bulk:
        _render_bulk(session)


# ---------------------------------------------------------------------------
# Active monitors
# ---------------------------------------------------------------------------

def _render_active(session) -> None:
    mons = q.monitors(session)
    if mons.empty:
        empty_state("No monitors configured.", "Use the 'Add a monitor' tab.")
        return

    c1, c2, c3, c4 = st.columns(4)
    with c1:
        f_status = st.multiselect("Evaluation", ["FAIL", "PASS", "NO_DATA"])
    with c2:
        f_layer = st.multiselect("Layer", [l for l in get_layers(session) if l in set(mons["LAYER"].dropna())])
    with c3:
        f_cat = st.multiselect("Category", sorted(mons["RULE_CATEGORY"].dropna().unique()))
    with c4:
        f_state = st.selectbox("State", ["All", "Enabled only", "Disabled only", "Not attached"])

    view = mons.copy()
    if f_status:
        view = view[view["EVALUATION_STATUS"].isin(f_status)]
    if f_layer:
        view = view[view["LAYER"].isin(f_layer)]
    if f_cat:
        view = view[view["RULE_CATEGORY"].isin(f_cat)]
    if f_state == "Enabled only":
        view = view[view["IS_ENABLED"]]
    elif f_state == "Disabled only":
        view = view[~view["IS_ENABLED"]]
    elif f_state == "Not attached":
        view = view[~view["IS_ATTACHED"]]

    st.caption(f"{len(view)} of {len(mons)} monitors")

    st.dataframe(
        view[[
            "EVALUATION_STATUS", "RULE_NAME", "TARGET_FQN", "TARGET_COLUMN", "METRIC_NAME",
            "MEASURED_VALUE", "THRESHOLD_OPERATOR", "THRESHOLD_VALUE", "SEVERITY",
            "DOMAIN", "LAYER", "STEWARD_NAME", "SCHEDULE", "SLA_HOURS",
            "IS_ENABLED", "IS_ATTACHED", "MEASUREMENT_TIME",
        ]],
        use_container_width=True,
        hide_index=True,
        column_config={
            "EVALUATION_STATUS": st.column_config.TextColumn("Status", width="small"),
            "TARGET_FQN": st.column_config.TextColumn("Object", width="medium"),
            "IS_ENABLED": st.column_config.CheckboxColumn("Enabled"),
            "IS_ATTACHED": st.column_config.CheckboxColumn("Attached"),
        },
    )

    st.divider()
    st.subheader("Edit a monitor")

    labels = {
        f"{r['RULE_NAME']} — {r['TARGET_FQN'].split('.', 1)[-1]}"
        + (f" · {r['TARGET_COLUMN']}" if r["TARGET_COLUMN"] else ""): r["MONITOR_ID"]
        for _, r in view.iterrows()
    }
    if not labels:
        return

    picked = st.selectbox("Monitor", list(labels.keys()))
    mid = labels[picked]
    row = view[view["MONITOR_ID"] == mid].iloc[0]
    stewards = q.stewards(session)

    with st.container(border=True):
        info = st.columns([3, 1, 1, 1])
        info[0].markdown(f"**{row['RULE_NAME']}** on `{row['TARGET_FQN']}`")
        info[1].markdown(severity_badge(row["SEVERITY"]))
        info[2].markdown(
            f":{'green' if row['EVALUATION_STATUS'] == 'PASS' else 'red'}-badge[{row['EVALUATION_STATUS']}]"
        )
        info[3].markdown(
            f":{'green' if row['IS_ATTACHED'] else 'gray'}-badge[{'ATTACHED' if row['IS_ATTACHED'] else 'DETACHED'}]"
        )
        if row.get("BUSINESS_CONTEXT"):
            st.caption(row["BUSINESS_CONTEXT"])
        st.caption(
            f"Last measured {row['MEASUREMENT_TIME']} · value "
            f"{fmt_num(row['MEASURED_VALUE'], 2)} · metric `{row['METRIC_NAME']}`"
        )

    edit_l, edit_r = st.columns([3, 2], gap="large")

    with edit_l:
        with st.form(f"edit_{mid}"):
            st.markdown("**Tune threshold and ownership**")
            e1, e2 = st.columns(2)
            with e1:
                op = st.selectbox(
                    "Operator", ["<=", "<", "=", ">=", ">", "!="],
                    index=["<=", "<", "=", ">=", ">", "!="].index(row["THRESHOLD_OPERATOR"])
                    if row["THRESHOLD_OPERATOR"] in ["<=", "<", "=", ">=", ">", "!="] else 0,
                )
                sev = st.selectbox(
                    "Severity", SEVERITIES,
                    index=SEVERITIES.index(row["SEVERITY"]) if row["SEVERITY"] in SEVERITIES else 2,
                )
            with e2:
                thresh = st.number_input(
                    "Threshold", value=float(row["THRESHOLD_VALUE"] or 0), step=1.0
                )
                sla = st.number_input(
                    "SLA (hours)", value=int(row["SLA_HOURS"] or 24), min_value=1, step=1
                )
            names = stewards["STEWARD_NAME"].tolist()
            cur = row["STEWARD_NAME"] if row["STEWARD_NAME"] in names else None
            stw = st.selectbox("Steward", names, index=names.index(cur) if cur else 0)

            if st.form_submit_button("Save changes", type="primary", icon=":material/save:"):
                sid = stewards[stewards["STEWARD_NAME"] == stw].iloc[0]["STEWARD_ID"]
                msg = actions.update_monitor_threshold(
                    session, mid, op, thresh, sev, int(sla), sid
                )
                actions.clear_caches()
                result_message(msg)
                st.rerun()

    with edit_r:
        st.markdown("**Lifecycle**")
        st.caption(
            "Disable to stop raising issues but keep the DMF and its history. "
            "Detach to stop serverless evaluation and its cost."
        )
        b1, b2 = st.columns(2)
        with b1:
            if row["IS_ENABLED"]:
                if st.button("Disable", icon=":material/pause:", key=f"dis_{mid}"):
                    result_message(actions.set_monitor_enabled(session, mid, False))
                    actions.clear_caches()
                    st.rerun()
            else:
                if st.button("Enable", icon=":material/play_arrow:", key=f"en_{mid}"):
                    result_message(actions.set_monitor_enabled(session, mid, True))
                    actions.clear_caches()
                    st.rerun()
        with b2:
            if row["IS_ATTACHED"]:
                if st.button("Detach DMF", icon=":material/link_off:", key=f"det_{mid}"):
                    result_message(actions.detach_monitor(session, mid))
                    actions.clear_caches()
                    st.rerun()
            else:
                if st.button("Attach DMF", icon=":material/link:", key=f"att_{mid}"):
                    result_message(actions.attach_monitor(session, mid))
                    actions.clear_caches()
                    st.rerun()

        st.divider()
        if st.button("Reconcile with Snowflake", icon=":material/sync:", key="sync_att"):
            st.caption("Imports matching attachments; verify stale flags independently.")
            result_message(actions.sync_attachments(session))
            actions.clear_caches()


# ---------------------------------------------------------------------------
# Add a monitor
# ---------------------------------------------------------------------------

def _render_add(session) -> None:
    st.caption(
        "Pick a rule from the library and bind it to an object. Defaults come from "
        "the rule, so the common case is three clicks."
    )

    rules = q.rules(session)
    objects = q.selectable_objects(session)
    stewards = q.stewards(session)

    if rules.empty or objects.empty:
        empty_state("Rule library or object list is empty.")
        return

    c1, c2 = st.columns(2, gap="large")

    with c1:
        st.markdown("**1. Choose a rule**")
        cat = st.selectbox("Category", ["All"] + RULE_CATEGORIES)
        pool = rules if cat == "All" else rules[rules["RULE_CATEGORY"] == cat]
        if pool.empty:
            empty_state("No rules in this category.")
            return
        rule_labels = {
            f"{r['RULE_NAME']}  ({'custom' if r['IS_CUSTOM'] else 'system'}, {r['RULE_SCOPE']})": r["RULE_ID"]
            for _, r in pool.iterrows()
        }
        rule_pick = st.selectbox("Rule", list(rule_labels.keys()))
        rule_id = rule_labels[rule_pick]
        rule = pool[pool["RULE_ID"] == rule_id].iloc[0]

        st.info(rule["DESCRIPTION"] or "No description.", icon=":material/info:")
        st.caption(f"Metric: `{rule['METRIC_DATABASE']}.{rule['METRIC_SCHEMA']}.{rule['METRIC_NAME']}`")

    with c2:
        st.markdown("**2. Choose the target**")
        obj_labels = {
            f"{r['TARGET_SCHEMA']}.{r['TARGET_OBJECT']}  ({r['TARGET_OBJECT_TYPE'].lower()}, "
            f"{int(r['ROW_COUNT']) if pd.notna(r['ROW_COUNT']) else '?'} rows)": idx
            for idx, r in objects.iterrows()
        }
        obj_pick = st.selectbox("Object", list(obj_labels.keys()))
        obj = objects.loc[obj_labels[obj_pick]]

        scope = rule["RULE_SCOPE"]
        column_value = None
        arguments = None

        if scope == "TABLE":
            st.caption("Table-scoped rule — no column selection needed.")
        else:
            cols = q.columns_for_object(
                session, obj["TARGET_DATABASE"], obj["TARGET_SCHEMA"], obj["TARGET_OBJECT"]
            )
            if cols.empty:
                empty_state("Could not read columns for this object.")
                return

            col_display = [f"{r['COLUMN_NAME']}  ({r['DATA_TYPE']})" for _, r in cols.iterrows()]
            name_of = dict(zip(col_display, cols["COLUMN_NAME"]))

            if scope == "MULTI_COLUMN":
                # Two distinct shapes share this scope: referential integrity
                # (one source column plus a reference table) and multi-column
                # custom DMFs (an ordered column list).
                is_ref = rule["METRIC_NAME"] == "REFERENTIAL_INTEGRITY_COUNT"
                if is_ref:
                    picked = st.selectbox("Source column (foreign key)", col_display)
                    column_value = name_of[picked]
                    ref_labels = {
                        f"{r['TARGET_SCHEMA']}.{r['TARGET_OBJECT']}": idx
                        for idx, r in objects.iterrows()
                    }
                    ref_pick = st.selectbox("Referenced table", list(ref_labels.keys()))
                    ref_obj = objects.loc[ref_labels[ref_pick]]
                    ref_cols = q.columns_for_object(
                        session, ref_obj["TARGET_DATABASE"], ref_obj["TARGET_SCHEMA"],
                        ref_obj["TARGET_OBJECT"],
                    )
                    ref_col = st.selectbox("Referenced column", ref_cols["COLUMN_NAME"].tolist())
                    arguments = (
                        f"TABLE({ref_obj['TARGET_DATABASE']}.{ref_obj['TARGET_SCHEMA']}."
                        f"{ref_obj['TARGET_OBJECT']}({ref_col}))"
                    )
                    st.caption(f"Will check: `{column_value}` has a match in `{ref_col}`")
                else:
                    picked = st.multiselect(
                        "Columns (order must match the function signature)", col_display
                    )
                    if picked:
                        column_value = ", ".join(name_of[p] for p in picked)
                        st.caption(f"ON ({column_value})")
            else:
                picked = st.selectbox("Column", col_display)
                column_value = name_of[picked]

    st.divider()
    st.markdown("**3. Threshold, ownership and cadence**")

    with st.form("add_monitor"):
        f1, f2, f3 = st.columns(3)
        with f1:
            ops = ["<=", "<", "=", ">=", ">", "!="]
            default_op = rule["DEFAULT_OPERATOR"] if rule["DEFAULT_OPERATOR"] in ops else "<="
            op = st.selectbox("Operator", ops, index=ops.index(default_op))
            thresh = st.number_input(
                "Threshold", value=float(rule["DEFAULT_THRESHOLD"] or 0), step=1.0
            )
        with f2:
            default_sev = rule["DEFAULT_SEVERITY"] if rule["DEFAULT_SEVERITY"] in SEVERITIES else "MEDIUM"
            sev = st.selectbox("Severity", SEVERITIES, index=SEVERITIES.index(default_sev))
            sla = st.number_input("SLA (hours)", value=24, min_value=1, step=1)
        with f3:
            names = stewards["STEWARD_NAME"].tolist()
            stw = st.selectbox("Steward", names)
            sched = st.selectbox("Evaluation cadence", SCHEDULE_PRESETS, index=3)

        g1, g2 = st.columns(2)
        with g1:
            domain = st.text_input(
                "Domain", value=_infer_domain(session, obj["TARGET_OBJECT"], obj["TARGET_SCHEMA"])
            )
        with g2:
            layer = st.selectbox(
                "Layer", get_layers(session),
                index=get_layers(session).index(obj["TARGET_SCHEMA"]) if obj["TARGET_SCHEMA"] in get_layers(session) else 0,
            )

        context = st.text_area(
            "Business context",
            placeholder="Why this check matters. Shown to the steward when it fires.",
            height=80,
        )
        auto_attach = st.toggle(
            "Attach immediately", value=False,
            help="Off registers the configuration without starting evaluation or incurring cost.",
        )

        if st.form_submit_button("Create monitor", type="primary", icon=":material/add:"):
            if rule["RULE_SCOPE"] != "TABLE" and not column_value:
                st.error("Select the column(s) this rule applies to.", icon=":material/error:")
            else:
                sid = stewards[stewards["STEWARD_NAME"] == stw].iloc[0]["STEWARD_ID"]
                msg = actions.register_monitor(
                    session,
                    rule_id=rule_id,
                    database=obj["TARGET_DATABASE"],
                    schema=obj["TARGET_SCHEMA"],
                    object_name=obj["TARGET_OBJECT"],
                    object_type=obj["TARGET_OBJECT_TYPE"],
                    column=column_value,
                    arguments=arguments,
                    schedule=sched,
                    operator=op,
                    threshold=thresh,
                    severity=sev,
                    domain=domain or None,
                    layer=layer,
                    steward_id=sid,
                    sla_hours=int(sla),
                    business_context=context or None,
                    auto_attach=auto_attach,
                )
                actions.clear_caches()
                result_message(msg)


def _infer_domain(session, object_name: str, schema: str) -> str:
    """Infer domain from NAMING_CONVENTION table, with a safe fallback.

    Falls back to the first active domain in DOMAIN_REGISTRY, then to empty
    string — so monitor registration still works if the table is unpopulated.
    """
    name = object_name.upper()
    try:
        rows = session.sql(
            "SELECT implies_domain, match_type, match_value "
            "FROM NAMING_CONVENTION "
            "WHERE is_active AND implies_domain IS NOT NULL "
            "ORDER BY priority"
        ).collect()
        for r in rows:
            mt, mv = r[1].upper(), r[2].upper()
            if mt == 'PREFIX'   and name.startswith(mv):
                return r[0]
            if mt == 'SUFFIX'   and name.endswith(mv):
                return r[0]
            if mt == 'CONTAINS' and mv in name:
                return r[0]
            if mt == 'SCHEMA'   and schema.upper() == mv:
                return r[0]
    except Exception:
        pass
    # Final fallback: first domain in registry
    try:
        row = session.sql(
            "SELECT domain_code FROM DOMAIN_REGISTRY "
            "WHERE is_active ORDER BY display_order LIMIT 1"
        ).collect()
        return row[0][0] if row else ""
    except Exception:
        return ""


# ---------------------------------------------------------------------------
# Cadence and cost
# ---------------------------------------------------------------------------

def _render_bulk(session) -> None:
    st.caption(
        "DMF evaluation runs on Snowflake-managed serverless compute and is billed per "
        "evaluation, so cadence is the main cost lever. Because DATA_METRIC_SCHEDULE is "
        "a property of the object rather than of each metric, all DMFs on a table share "
        "one cadence."
    )

    profile = q.cost_profile(session)
    if profile.empty:
        empty_state("No attached monitors yet.")
    else:
        total = profile["METRIC_EVALUATIONS_PER_MONTH"].fillna(0).sum()
        m = st.columns(3)
        m[0].metric("Objects monitored", len(profile), border=True)
        m[1].metric("Metrics attached", int(profile["DMF_COUNT"].sum()), border=True)
        m[2].metric(
            "Metric evaluations / month", f"{int(total):,}", border=True,
            help="Excludes CRON and TRIGGER_ON_CHANGES schedules, which are not a fixed rate.",
        )
        st.dataframe(profile, use_container_width=True, hide_index=True)

    st.divider()
    st.subheader("Change cadence in bulk")

    with st.form("bulk_schedule"):
        b1, b2, b3 = st.columns(3)
        with b1:
            sched = st.selectbox("New cadence", SCHEDULE_PRESETS, index=3)
        with b2:
            layer = st.selectbox("Limit to layer", ["All"] + get_layers(session))
        with b3:
            mons = q.monitors(session)
            domains = sorted(mons["DOMAIN"].dropna().unique()) if not mons.empty else []
            domain = st.selectbox("Limit to domain", ["All"] + list(domains))

        st.warning(
            "This issues ALTER statements against every matching object. Tightening "
            "cadence increases serverless spend proportionally.",
            icon=":material/warning:",
        )
        if st.form_submit_button("Apply cadence", type="primary", icon=":material/schedule:"):
            msg = actions.set_schedule_bulk(
                session, sched,
                None if layer == "All" else layer,
                None if domain == "All" else domain,
            )
            actions.clear_caches()
            result_message(msg)
