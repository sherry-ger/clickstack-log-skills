-- =============================================================================
-- severity.lua — Fluent Bit Lua filter for wire-protocol syslog enrichment
-- =============================================================================
-- Derives facility_code/severity_code/priority/SeverityText/SeverityNumber
-- from the record Fluent Bit's syslog-rfc3164/rfc5424 parser produces, sets
-- ServiceName and Body, and moves the parsed fields into LogAttributes.
--
-- Called by fluent-bit.conf FILTER lua section after the syslog input parses
-- the wire message. Field names (pri, host, ident, pid, msg, ...) are per
-- Fluent Bit's built-in syslog parser output — verify against your installed
-- version if fields don't populate as expected.
-- =============================================================================

local facility_names = {
    [0] = "kern", [1] = "user", [2] = "mail", [3] = "daemon", [4] = "auth",
    [5] = "syslog", [6] = "lpr", [7] = "news", [8] = "uucp", [9] = "cron",
    [10] = "authpriv", [11] = "ftp", [12] = "ntp", [13] = "security",
    [14] = "console", [15] = "solaris-cron", [16] = "local0", [17] = "local1",
    [18] = "local2", [19] = "local3", [20] = "local4", [21] = "local5",
    [22] = "local6", [23] = "local7"
}

function enrich(tag, timestamp, record)
    -- Fluent Bit's syslog parser exposes the raw PRI as "pri" (0-191).
    local pri = tonumber(record["pri"]) or 0
    local facility_code = math.floor(pri / 8)
    local severity_code = pri % 8

    record["priority"]       = pri
    record["facility_code"]  = facility_code
    record["facility"]       = facility_names[facility_code] or ""
    record["severity_code"]  = severity_code

    -- SeverityText/SeverityNumber from severity_code — see common/COMMON.md §4.
    if severity_code <= 1 then
        record["SeverityText"] = "FATAL"; record["SeverityNumber"] = 21
    elseif severity_code <= 3 then
        record["SeverityText"] = "ERROR"; record["SeverityNumber"] = 17
    elseif severity_code == 4 then
        record["SeverityText"] = "WARN"; record["SeverityNumber"] = 13
    elseif severity_code <= 6 then
        record["SeverityText"] = "INFO"; record["SeverityNumber"] = 9
    else
        record["SeverityText"] = "DEBUG"; record["SeverityNumber"] = 5
    end

    -- Map Fluent Bit's syslog field names to schema column names.
    record["hostname"] = record["host"] or ""
    record["appname"]  = record["ident"] or ""
    record["procid"]   = tostring(record["pid"] or "")
    if record["procid"] == "-" then record["procid"] = "" end
    record["msgid"]    = record["msgid"] or ""
    if record["msgid"] == "-" then record["msgid"] = "" end
    record["message"]  = record["message"] or ""
    -- RFC 5424 structured data, raw as sent ("[id k=\"v\"]..."); "-" means none.
    -- (Vector's config stores it as JSON instead; both fit the String column.)
    local sd = record["extradata"]
    if sd == nil or sd == "-" then sd = "" end
    record["structured_data"] = sd
    record["extradata"] = nil

    -- Body: reconstruct from parsed parts (Fluent Bit's syslog input doesn't
    -- retain a single raw-line field once parsed).
    local procid_part = ""
    if record["procid"] ~= "" then
        procid_part = "[" .. record["procid"] .. "]"
    end
    record["Body"] = (record["hostname"] or "") .. " " .. (record["appname"] or "")
        .. procid_part .. ": " .. (record["message"] or "")

    record["ServiceName"] = os.getenv("SYSLOG_SERVICE_NAME") or "syslog"

    -- Move every parsed field into LogAttributes (Map(String, String): values
    -- are strings) under the syslog-native keys in schema/custom_table.sql.
    -- ClickHouse derives the typed columns from them; never send those.
    local attrs = {}
    for _, k in ipairs({"hostname", "appname", "procid", "msgid", "facility",
                        "structured_data", "message"}) do
        attrs[k] = tostring(record[k] or "")
        record[k] = nil
    end
    for _, k in ipairs({"facility_code", "priority", "severity_code"}) do
        attrs[k] = string.format("%d", record[k] or 0)
        record[k] = nil
    end
    record["LogAttributes"] = attrs

    -- Remove Fluent Bit's raw parser fields not in the ClickHouse schema.
    record["pri"] = nil
    record["host"] = nil
    record["ident"] = nil
    record["pid"] = nil
    return 1, timestamp, record
end
