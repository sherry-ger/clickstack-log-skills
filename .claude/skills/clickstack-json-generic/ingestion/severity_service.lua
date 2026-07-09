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
-- Body (preserved by the record_modifier filter before parsing).
-- =============================================================================

function enrich(tag, timestamp, record)
    -- CUSTOMIZE — Timestamp. Reference sample's "time" field is nginx-format;
    -- Fluent Bit's Lua filter has no strptime, so pass the raw string through
    -- and rely on the OUTPUT's Json_date_format / date_time_best_effort-style
    -- handling, OR pre-convert here if your format needs it. For ISO 8601
    -- fields ("@timestamp", "timestamp"), passing through as-is works with
    -- most ClickHouse JSONEachRow date parsing.
    record["Timestamp"] = record["time"] or timestamp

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

    -- LogAttributes: Fluent Bit's HTTP output with JSONEachRow doesn't nest
    -- the whole record under one JSON key automatically — the record's
    -- top-level fields ARE what gets sent, and ClickHouse's JSON column type
    -- accepts a flat JSONEachRow row directly into a JSON-typed column when
    -- the column name matches, OR you rely on skip_unknown_fields plus a
    -- separate re-serialization step. Simplest robust approach used here:
    -- explicitly serialize the ORIGINAL fields (before enrichment) back into
    -- a LogAttributes string field for ClickHouse to parse as JSON on insert.
    local orig = {}
    for k, v in pairs(record) do
        if k ~= "Timestamp" and k ~= "SeverityText" and k ~= "SeverityNumber"
           and k ~= "ServiceName" and k ~= "TraceId" and k ~= "SpanId"
           and k ~= "TraceFlags" and k ~= "Body" then
            orig[k] = v
        end
    end
    -- Fluent Bit's Lua filter has no built-in JSON encoder; if cjson is
    -- available in your build (most are), use it. Otherwise keep LogAttributes
    -- as the original discrete fields and accept them landing as top-level
    -- JSONEachRow columns outside LogAttributes (ClickHouse's
    -- skip_unknown_fields will then need those fields pre-declared, which
    -- defeats the generic-schema goal) — Vector is the recommended path for
    -- this skill specifically because VRL's parse_json + native object
    -- assignment (see vector.yaml step 7) avoids this limitation cleanly.
    if cjson then
        record["LogAttributes"] = cjson.encode(orig)
    end

    return 1, timestamp, record
end
