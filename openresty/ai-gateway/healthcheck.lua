local ngx = ngx
local http = require("resty.http")

local pairs = pairs
local ipairs = ipairs
local tonumber = tonumber
local math_max = math.max

local status_store = {}
local timers = {}

local function log(level, ...)
    ngx.log(level, "[ai-gateway] ", ...)
end

local function pick_interval(active, healthy)
    local fallback = (active.interval or 5000) / 1000
    if healthy then
        if active.healthy and active.healthy.interval then
            return math_max((active.healthy.interval or active.interval or 5000) / 1000, 0.001)
        end
        return fallback
    else
        if active.unhealthy and active.unhealthy.interval then
            return math_max((active.unhealthy.interval or active.interval or 5000) / 1000, 0.001)
        end
        return math_max((active.interval or 5000) / 1000, 0.001)
    end
end

local function evaluate_status(active, res)
    if not res then
        return false
    end

    local healthy = active.healthy and active.healthy.http_statuses
    local unhealthy = active.unhealthy and active.unhealthy.http_statuses

    local status = res.status or 0

    if healthy then
        for _, code in ipairs(healthy) do
            if code == status then
                return true
            end
        end
    end

    if unhealthy then
        for _, code in ipairs(unhealthy) do
            if code == status then
                return false
            end
        end
    end

    return status >= 200 and status < 400
end

local function run_check(premature, opts)
    if premature then
        return
    end

    local name = opts.instance.name
    local active = opts.instance.checks.active
    local endpoint = opts.instance._endpoint

    local ok = false
    local res
    local err

    local httpc = http.new()
    if active.timeout then
        httpc:set_timeout(active.timeout)
    end

    local scheme = endpoint.scheme or "https"
    local port = endpoint.port
    local path = active.http_path or endpoint.path or "/"
    local host = endpoint.host
    local req_opts = {
        method = active.http_method or "GET",
        path = path,
        ssl_verify = opts.ssl_verify,
        headers = {
            ["Host"] = (active.host or host),
        },
    }

    if active.http_headers then
        for k, v in pairs(active.http_headers) do
            req_opts.headers[k] = v
        end
    end

    res, err = httpc:request_uri(string.format("%s://%s:%d%s", scheme, host, port, path), req_opts)
    if not res then
        log(ngx.WARN, "health check request failed for instance ", name, ": ", err)
    else
        ok = evaluate_status(active, res)
        httpc:set_keepalive()
    end

    local state = status_store[name] or { healthy = true, version = 0 }
    state.healthy = ok
    state.version = (state.version or 0) + 1
    status_store[name] = state

    local interval = pick_interval(active, ok)
    local _, terr = ngx.timer.at(interval, run_check, opts)
    if terr then
        log(ngx.ERR, "failed to reschedule health check for instance ", name, ": ", terr)
    end
end

local function ensure_timer(instance, ssl_verify)
    if not instance.checks or not instance.checks.active then
        status_store[instance.name] = status_store[instance.name] or { healthy = true, version = 0 }
        return
    end

    if timers[instance.name] then
        return
    end

    timers[instance.name] = true

    local ok, err = ngx.timer.at(0, run_check, {
        instance = instance,
        ssl_verify = ssl_verify,
    })

    if not ok then
        log(ngx.ERR, "failed to start health check for instance ", instance.name, ": ", err)
    end
end

local _M = {}

function _M.sync(instances, ssl_verify)
    for _, instance in ipairs(instances) do
        ensure_timer(instance, ssl_verify ~= false)
    end
end

function _M.is_healthy(name)
    local state = status_store[name]
    if not state then
        return true
    end
    return state.healthy ~= false
end

function _M.mark_failure(name)
    local state = status_store[name] or { healthy = true, version = 0 }
    state.healthy = false
    state.version = (state.version or 0) + 1
    status_store[name] = state
end

function _M.mark_success(name)
    local state = status_store[name] or { healthy = true, version = 0 }
    state.healthy = true
    state.version = (state.version or 0) + 1
    status_store[name] = state
end

function _M.status_digest(instances)
    local total = 0
    for _, instance in ipairs(instances) do
        local state = status_store[instance.name]
        if state and state.version then
            total = total + state.version
        end
    end
    return total
end

return _M
