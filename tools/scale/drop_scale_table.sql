-- Drop a J10 scale table. Run through `python -m tools.scale.drop --table <name>`, which refuses
-- any name not starting with app_logs_scale before sending this. The clickstack_scale user's
-- grants enforce the same boundary server-side.
DROP TABLE IF EXISTS logs.__TABLE__ SYNC
