-- =============================================================================
-- severity_service.lua — Fluent Bit Lua filter for generic JSON log enrichment
-- =============================================================================
-- THIS IS WHERE PER-DEPLOYMENT FIELD MAPPING LIVES for the Fluent Bit path.
-- Same CUSTOMIZE points as ingestion/vector.yaml; adapt before deploying
-- against your own data. See SKILL.md's detection wizard for how these get
-- decided.
--
-- Called by fluent-bit.conf FILTER lua section after the json_generic parser
-- runs. At that point the record contains all parsed top-level JSON keys plus
-- Body (preserved by the modify filter before parsing).
--
-- LogAttributes is the canonical Map(LowCardinality(String), String) column,
-- so the parsed object is FLATTENED to dot keys with string values, with the
-- same rules as vector.yaml and fluentd.conf (all agents must agree):
--   string -> as is; number/bool -> text; nested object -> dot keys;
--   array -> compact JSON (object keys sorted); empty object -> dropped.
-- Known Fluent Bit differences (Lua limits, not fixable here):
--   * null values arrive as nil, so the key is absent (Vector writes ""); the
--     MATERIALIZED columns read '' either way.
--   * an empty array is indistinguishable from an empty object, so it's dropped.
--   * integers above 2^53 lose precision (Lua numbers are doubles).
--   * tiny/huge non-integral floats print in exponent form (1e-06).
-- =============================================================================

-- Integral numbers print without a decimal point (38 not 38.0), matching
-- Vector's to_string; others use Lua's shortest form (38.4).
local function scalar(v)
    if type(v) == "number" then
        if v == math.floor(v) and math.abs(v) < 2^63 then
            return string.format("%.0f", v)
        end
        return tostring(v)
    elseif type(v) == "boolean" then
        return v and "true" or "false"
    end
    return tostring(v)
end

-- A table is an array when its keys are exactly 1..n.
local function is_array(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n > 0 and n == #t
end

local escapes = { ['"'] = '\\"', ['\\'] = '\\\\', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }

-- Minimal JSON encoder for array values (Fluent Bit's Lua has no cjson).
-- Object keys are sorted so the text matches Vector's encode_json.
local function encode(v)
    local t = type(v)
    if t == "string" then
        return '"' .. v:gsub('[%c"\\]', function(c)
            return escapes[c] or string.format("\\u%04x", c:byte())
        end) .. '"'
    elseif t == "number" or t == "boolean" then
        return scalar(v)
    elseif t == "table" then
        local parts = {}
        if is_array(v) then
            for i = 1, #v do parts[i] = encode(v[i]) end
            return "[" .. table.concat(parts, ",") .. "]"
        end
        local keys = {}
        for k in pairs(v) do keys[#keys + 1] = tostring(k) end
        table.sort(keys)
        for i, k in ipairs(keys) do parts[i] = encode(k) .. ":" .. encode(v[k]) end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    return "null"
end

local function flatten(t, prefix, out)
    for k, v in pairs(t) do
        local key = prefix and (prefix .. "." .. tostring(k)) or tostring(k)
        if type(v) == "table" then
            if is_array(v) then
                out[key] = encode(v)
            else
                flatten(v, key, out)   -- an empty object adds nothing
            end
        else
            out[key] = scalar(v)
        end
    end
    return out
end

local severity_numbers = { FATAL = 21, ERROR = 17, WARN = 13, INFO = 9, DEBUG = 5 }

function enrich(tag, timestamp, record)
    -- Timestamp: set by the parser (parsers.conf Time_Key/Time_Format) and
    -- written by the HTTP output's Json_date_key. Don't set it here: a second
    -- "Timestamp" key in the row breaks the INSERT.

    local body = record["Body"]
    record["Body"] = nil

    -- CUSTOMIZE — Severity. Default: "level" (any case), INFO/9 when absent.
    -- Scale per common/COMMON.md §4.
    local lvl = string.upper(tostring(record["level"] or "info"))
    if lvl == "WARNING" then lvl = "WARN" end
    if lvl == "CRITICAL" then lvl = "FATAL" end
    if not severity_numbers[lvl] then lvl = "INFO" end

    -- Only canonical columns go out; the parsed fields live in LogAttributes.
    -- (Leaving them top-level would let a JSON key named like a column,
    -- e.g. "ServiceName", collide with it.)
    return 1, timestamp, {
        Body           = body,
        SeverityText   = lvl,
        SeverityNumber = severity_numbers[lvl],
        -- CUSTOMIZE — ServiceName. Default: static env value. If your data has
        -- "service"/"app"/"logger": record["service"] or os.getenv(...) or ""
        ServiceName    = os.getenv("JSON_SERVICE_NAME") or "",
        -- CUSTOMIZE (optional) — trace correlation, only if present in your data.
        TraceId        = record["trace_id"] and tostring(record["trace_id"]) or "",
        SpanId         = record["span_id"] and tostring(record["span_id"]) or "",
        TraceFlags     = 0,
        LogAttributes  = flatten(record, nil, {}),
    }
end
