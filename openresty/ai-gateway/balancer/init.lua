local ngx = ngx
local ipairs = ipairs
local type = type
local table_concat = table.concat

local config = require("openresty.ai-gateway.config")
local healthcheck = require("openresty.ai-gateway.healthcheck")
local priority = require("openresty.ai-gateway.balancer.priority")
local roundrobin = require("openresty.ai-gateway.balancer.roundrobin")
local chash = require("openresty.ai-gateway.balancer.chash")

local _M = {}

local algorithms = {
    roundrobin = roundrobin,
    chash = chash,
}

local pickers = {}

local function log(level, ...)
    ngx.log(level, "[ai-gateway] ", ...)
end

local function picker_key(conf)
    local algo = conf.balancer and conf.balancer.algorithm or "roundrobin"
    local digest = healthcheck.status_digest(conf.instances)
    return table_concat({config.version(), algo, digest}, ":")
end

local function get_picker(conf)
    local algo_name = conf.balancer and conf.balancer.algorithm or "roundrobin"
    local algorithm = algorithms[algo_name]
    if not algorithm then
        return nil, "unsupported balancer algorithm: " .. tostring(algo_name)
    end

    local key = picker_key(conf)
    local picker = pickers[key]
    if picker then
        return picker
    end

    local built, err = priority.build(conf, algorithm, key)
    if not built then
        return nil, err
    end

    pickers[key] = built
    return built
end

function _M.pick_instance(conf, ctx)
    if #conf.instances == 1 then
        local instance = conf.instances[1]
        ctx.ai_multi_state = {
            version = "single",
            tried = { [instance.name] = true },
        }
        return instance
    end

    local picker, err = get_picker(conf)
    if not picker then
        log(ngx.ERR, err)
        return nil
    end

    local instance = picker:pick(ctx)
    if not instance then
        log(ngx.ERR, "no available ai instance for request")
        return nil
    end

    return instance
end

local function strategy_has(strategy, name)
    if not strategy then
        return false
    end

    if type(strategy) == "string" then
        return strategy == name
    end

    if type(strategy) == "table" then
        for _, value in ipairs(strategy) do
            if value == name then
                return true
            end
        end
    end

    return false
end

function _M.retry(ctx, conf, status)
    local state = ctx.ai_multi_state
    if not state or #conf.instances <= 1 then
        return status
    end

    local should_retry = false
    if status == 429 and strategy_has(conf.fallback_strategy, "http_429") then
        should_retry = true
    elseif status >= 500 and status < 600 and strategy_has(conf.fallback_strategy, "http_5xx") then
        should_retry = true
    end

    if not should_retry then
        return status
    end

    local picker, err = get_picker(conf)
    if not picker then
        log(ngx.ERR, err)
        return status
    end

    local instance = picker:pick(ctx)
    if not instance then
        return ngx.HTTP_BAD_GATEWAY
    end

    ctx.picked_ai_instance = instance
    ctx.picked_ai_instance_name = instance.name

    return nil
end

return _M
