"""Rule Library — the catalogue of reusable checks.

Separating rules from monitors is what makes the framework extensible: a rule is
authored once and bound to many objects. This reference also illustrates a
custom Data Metric Function authoring surface, which the pilot does not expose.
"""

from __future__ import annotations

import streamlit as st

from lib import actions, queries as q
from lib.config import RULE_CATEGORIES, SEVERITIES
from lib.ui import empty_state, page_header, result_message


def render(session) -> None:
    page_header(
        "Rule Library",
        "Reusable quality rules: Snowflake system metrics and custom logic.",
        ":material/library_books:",
    )

    tab_browse, tab_custom, tab_register = st.tabs(
        ["Browse rules", "Author a custom DMF", "Register a rule"]
    )

    with tab_browse:
        _render_browse(session)
    with tab_custom:
        _render_custom_dmf(session)
    with tab_register:
        _render_register(session)


def _render_browse(session) -> None:
    rules = q.rules(session)
    if rules.empty:
        empty_state("Rule library is empty.")
        return

    c1, c2, c3 = st.columns(3)
    with c1:
        f_cat = st.multiselect("Category", RULE_CATEGORIES)
    with c2:
        f_kind = st.selectbox("Origin", ["All", "Snowflake system", "Custom"])
    with c3:
        f_scope = st.multiselect("Scope", sorted(rules["RULE_SCOPE"].dropna().unique()))

    view = rules.copy()
    if f_cat:
        view = view[view["RULE_CATEGORY"].isin(f_cat)]
    if f_kind == "Snowflake system":
        view = view[~view["IS_CUSTOM"]]
    elif f_kind == "Custom":
        view = view[view["IS_CUSTOM"]]
    if f_scope:
        view = view[view["RULE_SCOPE"].isin(f_scope)]

    m = st.columns(4)
    m[0].metric("Rules", len(rules), border=True)
    m[1].metric("System", int((~rules["IS_CUSTOM"]).sum()), border=True)
    m[2].metric("Custom", int(rules["IS_CUSTOM"].sum()), border=True)
    m[3].metric("Categories", rules["RULE_CATEGORY"].nunique(), border=True)

    st.caption(f"{len(view)} of {len(rules)} rules")
    st.dataframe(
        view[[
            "RULE_NAME", "RULE_CATEGORY", "RULE_SCOPE", "IS_CUSTOM", "METRIC_NAME",
            "DEFAULT_OPERATOR", "DEFAULT_THRESHOLD", "DEFAULT_SEVERITY",
            "SUPPORTS_METRIC_SCAN",
        ]],
        use_container_width=True,
        hide_index=True,
        column_config={
            "IS_CUSTOM": st.column_config.CheckboxColumn("Custom"),
            "SUPPORTS_METRIC_SCAN": st.column_config.CheckboxColumn(
                "Row drill-down",
                help="System metrics support SYSTEM$DATA_METRIC_SCAN, which returns the "
                     "offending rows. Custom metrics use a stored predicate instead.",
            ),
        },
    )

    st.divider()
    labels = {r["RULE_NAME"]: r["RULE_ID"] for _, r in view.iterrows()}
    if not labels:
        return
    picked = st.selectbox("Inspect a rule", list(labels.keys()))
    rule = view[view["RULE_ID"] == labels[picked]].iloc[0]

    with st.container(border=True):
        st.markdown(f"#### {rule['RULE_NAME']}")
        st.caption(
            f"`{rule['METRIC_DATABASE']}.{rule['METRIC_SCHEMA']}.{rule['METRIC_NAME']}` · "
            f"{rule['RULE_CATEGORY']} · {rule['RULE_SCOPE']} · "
            f"{'Custom' if rule['IS_CUSTOM'] else 'Snowflake system'}"
        )
        st.markdown(f"**What it measures.** {rule['DESCRIPTION'] or '—'}")
        st.markdown(f"**Default judgement.** `{rule['DEFAULT_OPERATOR']} {rule['DEFAULT_THRESHOLD']}` "
                    f"at {rule['DEFAULT_SEVERITY']} severity")
        if rule["REMEDIATION_HINT"]:
            st.info(rule["REMEDIATION_HINT"], icon=":material/lightbulb:")

        mons = q.monitors(session)
        used = mons[mons["RULE_ID"] == rule["RULE_ID"]] if not mons.empty else mons
        st.markdown(f"**In use on {len(used)} monitor(s).**")
        if not used.empty:
            st.dataframe(
                used[["TARGET_FQN", "TARGET_COLUMN", "EVALUATION_STATUS",
                      "MEASURED_VALUE", "SEVERITY", "STEWARD_NAME"]],
                use_container_width=True, hide_index=True,
            )


def _render_custom_dmf(session) -> None:
    st.caption(
        "Custom Data Metric Functions encode business rules that generic metrics cannot. "
        "Once created, register it as a rule and it becomes bindable to any object."
    )

    with st.expander("Authoring constraints Snowflake enforces", expanded=False):
        st.markdown(
            """
- This example supports one `TABLE(...)` argument with one or more columns.
  Snowflake also supports DMFs with multiple table arguments.
- The body must be **one `SELECT` returning a single scalar**.
- Snowflake DMFs return `NUMBER`.
- **Non-deterministic functions are rejected.** `CURRENT_TIMESTAMP()` and
  `CURRENT_DATE()` will fail to compile. Use
  `SNOWFLAKE.CORE.DATA_METRIC_SCHEDULED_TIME()`, which also makes backfilled
  evaluations reproducible.
- Prefer a character class `[.]` over an escaped dot in regexes: dollar-quoted
  bodies do not process backslash escapes.
            """
        )

    with st.form("create_dmf"):
        c1, c2 = st.columns(2)
        with c1:
            name = st.text_input("Function name", value="DMF_MY_CHECK_COUNT")
            arg_defs = st.text_input(
                "Argument definition", value="arg_value VARCHAR",
                help="Inside of TABLE(...). Multi-column example: arg_a NUMBER, arg_b NUMBER",
            )
        with c2:
            returns = "NUMBER"
            comment = st.text_input("Description", value="Counts rows violating a business rule")

        body = st.text_area(
            "Body (single SELECT returning one scalar)",
            placeholder="Enter a reviewed scalar measurement query",
            height=170,
        )

        if st.form_submit_button("Create function", type="primary", icon=":material/functions:"):
            if not name.strip() or not body.strip():
                st.error("Name and body are required.", icon=":material/error:")
            else:
                try:
                    msg = actions.create_custom_dmf(
                        session, name=name.strip(), arg_defs=arg_defs.strip(),
                        returns=returns, body=body.strip(), comment=comment,
                    )
                    actions.clear_caches()
                    result_message(msg)
                    st.caption("Now register it as a rule on the next tab so it can be bound to objects.")
                except Exception as exc:
                    st.error(f"Could not create function: {exc}", icon=":material/error:")


def _render_register(session) -> None:
    st.caption(
        "Registering a rule makes a metric available in the Monitors page with sensible "
        "defaults and steward-facing guidance attached."
    )

    with st.form("register_rule"):
        c1, c2 = st.columns(2)
        with c1:
            rule_id = st.text_input("Rule ID", value="R_MY_RULE")
            rule_name = st.text_input("Display name", value="My business rule")
            category = st.selectbox("Category", RULE_CATEGORIES)
            scope = st.selectbox("Scope", ["COLUMN", "TABLE", "MULTI_COLUMN"])
        with c2:
            is_custom = st.toggle("Custom metric", value=True)
            metric_db = st.text_input("Metric database", value=session.sql("SELECT CURRENT_DATABASE()").collect()[0][0] if is_custom else "SNOWFLAKE")
            metric_schema = st.text_input("Metric schema", value="DQ" if is_custom else "CORE")
            metric_name = st.text_input("Metric name", value="DMF_MY_CHECK_COUNT")

        d1, d2, d3 = st.columns(3)
        with d1:
            op = st.selectbox("Default operator", ["<=", "<", "=", ">=", ">", "!="])
        with d2:
            thresh = st.number_input("Default threshold", value=0.0, step=1.0)
        with d3:
            sev = st.selectbox("Default severity", SEVERITIES, index=2)

        description = st.text_area("What it measures", height=70)
        hint = st.text_area(
            "Remediation guidance (shown to the steward when it fires)", height=90
        )
        predicate = st.text_input(
            "Drill-down predicate (optional)",
            placeholder="{col} IS NULL   —  {col} is replaced with the monitored column",
            help="Lets the app show the offending rows for custom metrics, which "
                 "SYSTEM$DATA_METRIC_SCAN does not support.",
        )

        if st.form_submit_button("Register rule", type="primary", icon=":material/add:"):
            if not rule_id.strip() or not metric_name.strip():
                st.error("Rule ID and metric name are required.", icon=":material/error:")
            else:
                try:
                    msg = actions.register_rule(
                        session, rule_id=rule_id.strip().upper(), rule_name=rule_name,
                        metric_database=metric_db.strip().upper(),
                        metric_schema=metric_schema.strip().upper(),
                        metric_name=metric_name.strip().upper(),
                        rule_scope=scope, rule_category=category, is_custom=is_custom,
                        operator=op, threshold=thresh, severity=sev,
                        description=description, remediation_hint=hint,
                        supports_scan=not is_custom,
                        drill_predicate=predicate or None,
                    )
                    actions.clear_caches()
                    result_message(msg)
                except Exception as exc:
                    st.error(f"Could not register rule: {exc}", icon=":material/error:")
