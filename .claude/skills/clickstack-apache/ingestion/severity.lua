-- =============================================================================
-- severity.lua — Fluent Bit Lua filter for Apache access log enrichment
-- =============================================================================
-- UNTESTED — authored statically, not yet run against a live Fluent Bit
-- install. Verify before production use.
--
-- Derives SeverityText/SeverityNumber from HTTP status code and sets
-- ServiceName and schema defaults not present in the combined log format.
-- Identical structure to clickstack-nginx's severity.lua, minus
-- upstream_response_time (not an Apache concept) and using request_time_us
-- (microseconds, populated only if %D is in your LogFormat) instead of
-- request_time (seconds).
-- =============================================================================

function enrich(tag, timestamp, record)
    -- Derive severity from HTTP status code (see common/COMMON.md §4).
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
    record["ServiceName"] = os.getenv("APACHE_SERVICE_NAME") or "apache"

    -- request_time_us: only present if your Apache LogFormat includes %D.
    -- Default combined format does not — defaults to 0. If you added %D and
    -- it's captured as a field named request_time_us by your parser:
    --   record["request_time_us"] = tonumber(record["request_time_us"]) or 0
    record["request_time_us"] = 0
    record["http_host"]       = os.getenv("APACHE_SERVICE_HOST") or ""

    -- OTel trace context defaults.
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
