-- =============================================================================
-- severity_service.lua — Fluent Bit Lua filter for generic JSON log enrichment
-- =============================================================================
-- THIS IS WHERE PER-DEPLOYMENT FIELD MAPPING LIVES for the Fluent Bit path.
-- Reference version below matches sample_logs/nginx_json_logs.txt's shape
-- (time/remote_ip/remote_user/request/response/bytes/referrer/agent) — same
-- CUSTOMIZE points as ingestion/vector.yaml, adapt before deploying against
-- your own data. See SKILL.md's detection wizard for how these get decided.
--
-- Called by fluent-bit.conf FILTER lua section after the json_generic parser
-- runs. At that point the record contains all parsed top-level JSON keys plus
-- Body (preserved by the modify filter before parsing).
-- =============================================================================

function enrich(tag, timestamp, record)
    -- Timestamp: set by the parser (parsers.conf Time_Key/Time_Format) and
    -- written by the HTTP output's Json_date_key. Don't set it here: a second
    -- "Timestamp" key in the row breaks the INSERT.

    -- CUSTOMIZE — Severity. Reference sample has none; defaults to INFO/9.
    -- If your data has "level"/"severity"/"loglevel":
    --   record["SeverityText"] = string.upper(record["level"] or "INFO")
    record["SeverityText"] = "INFO"
    record["SeverityNumber"] = 9

    -- CUSTOMIZE — ServiceName. Reference sample has none — static env value.
    -- If your data has "service"/"app"/"logger":
    --   record["ServiceName"] = record["service"] or os.getenv("JSON_SERVICE_NAME") or ""
    record["ServiceName"] = os.getenv("JSON_SERVICE_NAME") or ""

    -- CUSTOMIZE (optional) — trace correlation, only if present in your data.
    record["TraceId"] = record["trace_id"] or ""
    record["SpanId"] = record["span_id"] or ""
    record["TraceFlags"] = 0

    -- LogAttributes (a ClickHouse JSON column): the original parsed fields.
    -- A Lua table is converted to a map, which the output serializes as a nested
    -- JSON object, so no JSON encoder is needed (Fluent Bit's Lua has none).
    -- The same fields also stay top-level; skip_unknown_fields drops them.
    local orig = {}
    for k, v in pairs(record) do
        if k ~= "SeverityText" and k ~= "SeverityNumber" and k ~= "ServiceName"
           and k ~= "TraceId" and k ~= "SpanId" and k ~= "TraceFlags" and k ~= "Body" then
            orig[k] = v
        end
    end
    record["LogAttributes"] = orig

    return 1, timestamp, record
end
