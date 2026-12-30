# Streamlit design reference only

Do not run or deploy this sample. It illustrates the overview and issue workflow, not a tested application or an authorization model. [P9 in the playbook](../docs/COCO_PLAYBOOK.html#p9) builds a separate app in your own DEV scope.

The sample has unresolved `DQ_SCHEMA` and `DOMAIN_SOURCE` imports and environment placeholders. Its owner-rights/session pattern, broad queries, and shared caches are not suitable for per-viewer data. Several pages expose admin, raw-row, SQL, attachment, or alert operations and do not consistently enforce assignment, viewer identity, or `FIELD_POLICY`. Do not copy those paths into the pilot. `snowflake.reference.yml` is retained for inspection, not CLI deployment.