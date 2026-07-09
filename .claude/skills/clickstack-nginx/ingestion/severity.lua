-- =============================================================================
-- severity.lua — Fluent Bit Lua filter for nginx access log enrichment
-- =============================================================================
-- Derives SeverityText/SeverityNumber from HTTP status code and sets
-- ServiceName and schema defaults not present in the combined log format.
--
-- Called by fluent-bit.conf FILTER lua section after the parser filter runs.
-- At that point the record contains all parsed fields plus Body (preserved
-- by the record_modify filter before parsing).
-- =============================================================================

function enrich(tag, timestamp, record)
    -- Derive severity from HTTP status code.
    -- Aligns with OTel severity numbers (see common/COMMON.md §4).
    local status = tonumber(record["status"]) or 0
    if status >= 500 then
        record["SeverityText"]   = "ERROR"
        record["SeverityNumber"] = 17
    elseif status >= 400 then
        record["SeverityText"]   = "WARN"
        record["SeverityNumber"] = 13
    else
        record["SeverityText"]   = "INFO"
        record["SeverityNumber"] = 9
    end

    -- Service identity shown in HyperDX service grouping.
    record["ServiceName"] = os.getenv("NGINX_SERVICE_NAME") or "nginx"

    -- Fields not present in nginx combined format; default to 0/empty.
    -- For extended format with $request_time, read it from the parsed field:
    --   record["request_time"] = tonumber(record["request_time"]) or 0.0
    record["request_time"]           = 0.0
    record["upstream_response_time"] = 0.0
    record["http_host"]              = os.getenv("NGINX_SERVICE_HOST") or ""

    -- OTel trace context defaults — populate if nginx emits trace IDs.
    record["TraceId"]    = ""
    record["SpanId"]     = ""
    record["TraceFlags"] = 0

    -- body_bytes_sent: parser Types handles integer casting; guard for "-" (zero-byte responses).
    if record["body_bytes_sent"] == nil or record["body_bytes_sent"] == "-" then
        record["body_bytes_sent"] = 0
    end

    -- remote_user: replace "-" (unauthenticated) with empty string.
    if record["remote_user"] == "-" then
        record["remote_user"] = ""
    end

    -- http_referer: replace "-" with empty string.
    if record["http_referer"] == "-" then
        record["http_referer"] = ""
    end

    -- Return code 1 = record modified, keep timestamp, use updated record.
    return 1, timestamp, record
end
