-- =============================================================================
-- severity.lua — Fluent Bit Lua filter for nginx access log enrichment
-- =============================================================================
-- Moves the parsed fields into LogAttributes under OTel semantic-convention
-- keys, derives SeverityText/SeverityNumber from the HTTP status code, and sets
-- ServiceName. The typed columns (status, request_uri, remote_addr, ...) are
-- MATERIALIZED from these keys in schema/custom_table.sql, which lists the key
-- set every agent must emit. Never send the typed columns themselves.
--
-- Called by fluent-bit.conf FILTER lua section after the parser filter runs.
-- At that point the record contains all parsed fields plus Body (preserved
-- by the modify filter before parsing).
-- =============================================================================

-- "-" is nginx's placeholder for an absent value; same rule in every agent.
local function dash_empty(v)
    if v == nil or v == "-" then return "" end
    return v
end

function enrich(tag, timestamp, record)
    local status = tonumber(record["status"]) or 0
    local bytes  = record["body_bytes_sent"]
    if bytes == nil or bytes == "-" then bytes = "0" end   -- "-" = zero-byte response

    -- LogAttributes is Map(String, String): every value is a string.
    record["LogAttributes"] = {
        ["client.address"]              = dash_empty(record["remote_addr"]),
        ["user.name"]                   = dash_empty(record["remote_user"]),
        ["http.request.method"]         = record["request_method"] or "",
        ["url.path"]                    = record["request_uri"] or "",
        ["http.version"]                = record["http_version"] or "",
        ["http.response.status_code"]   = string.format("%d", status),
        ["http.response.body.size"]     = tostring(bytes),
        ["http.request.header.referer"] = dash_empty(record["http_referer"]),
        ["user_agent.original"]         = record["http_user_agent"] or "",
        ["server.address"]              = os.getenv("NGINX_SERVICE_HOST") or "",
        -- For an extended log_format with $request_time, add a parser capture and:
        --   ["http.server.request.duration"] = record["request_time"] or "",
    }
    for _, k in ipairs({"remote_addr", "remote_user", "request_method", "request_uri",
                        "http_version", "status", "body_bytes_sent", "http_referer",
                        "http_user_agent"}) do
        record[k] = nil
    end

    -- Aligns with OTel severity numbers (see common/COMMON.md §4).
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

    -- OTel trace context defaults — populate if nginx emits trace IDs.
    record["TraceId"]    = ""
    record["SpanId"]     = ""
    record["TraceFlags"] = 0

    -- Return code 1 = record modified, keep timestamp, use updated record.
    return 1, timestamp, record
end
