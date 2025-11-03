local ngx_re = require("ngx.re")
local table_insert = table.insert
local table_concat = table.concat
local tonumber = tonumber
local ipairs = ipairs
local tostring = tostring
local ngx = ngx

local function log(level, ...)
    ngx.log(level, "[ai-gateway] ", ...)
end

local _M = {}

function _M.decode(chunk)
    local events = {}
    if not chunk or chunk == "" then
        return events
    end

    local raw_events, err = ngx_re.split(chunk, "\n\n", "jo")
    if not raw_events then
        log(ngx.WARN, "failed to split SSE chunk: ", err)
        return events
    end

    for _, raw_event in ipairs(raw_events) do
        local event = {
            type = "message",
            data = {},
        }

        if raw_event == "data: [DONE]" or raw_event == "data: [DONE]\n" then
            event.type = "done"
            event.data = "[DONE]"
            table_insert(events, event)
            goto CONTINUE
        end

        local lines, line_err = ngx_re.split(raw_event, "\n", "jo")
        if not lines then
            log(ngx.WARN, "failed to split SSE lines: ", line_err)
            goto CONTINUE
        end

        for _, line in ipairs(lines) do
            local name, value = line:match("^([^:]+): ?(.+)$")
            if name then
                local lower = name:lower()
                if lower == "data" then
                    table_insert(event.data, value)
                elseif lower == "event" then
                    event.type = value
                elseif lower == "id" then
                    event.id = value
                elseif lower == "retry" then
                    event.retry = tonumber(value)
                end
            end
        end

        event.data = table_concat(event.data, "\n")
        table_insert(events, event)

        ::CONTINUE::
    end

    return events
end

function _M.encode(event)
    local parts = {}
    if event.type and event.type ~= "message" and event.type ~= "done" then
        table_insert(parts, "event: " .. event.type)
    end

    if event.id then
        table_insert(parts, "id: " .. tostring(event.id))
    end

    if event.retry then
        table_insert(parts, "retry: " .. tostring(event.retry))
    end

    local data = event.data
    if data then
        if event.type == "done" then
            table_insert(parts, "data: " .. tostring(data))
        else
            for line in tostring(data):gmatch("([^\n]+)") do
                table_insert(parts, "data: " .. line)
            end
        end
    end

    table_insert(parts, "")
    return table_concat(parts, "\n")
end

return _M
