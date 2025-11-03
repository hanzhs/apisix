local ngx = ngx
local ipairs = ipairs
local pairs = pairs
local table_insert = table.insert
local table_sort = table.sort
local math_random = math.random

local config = require("openresty.ai-gateway.config")
local healthcheck = require("openresty.ai-gateway.healthcheck")

local _M = {}

local pickers = {}

local function log(level, ...)
    ngx.log(level, "[ai-gateway] ", ...)
end

local function build_groups(instances)
    local groups = {}
    for _, instance in ipairs(instances) do
        local priority = instance.priority or 0
        local group = groups[priority]
        if not group then
            group = { priority = priority, sequence = {}, weight = 0 }
            groups[priority] = group
        end
        local weight = instance.weight or 1
        group.weight = group.weight + weight
        for _ = 1, weight do
            table_insert(group.sequence, instance)
        end
    end

    local ordered = {}
    for _, group in pairs(groups) do
        group.length = #group.sequence
        group.seed = math_random(1, group.length > 0 and group.length or 1)
        table_insert(ordered, group)
    end

    table_sort(ordered, function(a, b)
        return a.priority < b.priority
    end)

    return ordered
end

local function picker_key(version, digest)
    return version .. ":" .. digest
end

local function build_picker(conf)
    local digest = healthcheck.status_digest(conf.instances)
    local key = picker_key(config.version(), digest)
    local picker = pickers[key]
    if picker then
        return picker
    end

    picker = {
        version = key,
        groups = build_groups(conf.instances),
    }
    pickers[key] = picker
    return picker
end

local function next_instance(picker, ctx)
    ctx.ai_multi_state = ctx.ai_multi_state or {}
    local state = ctx.ai_multi_state
    if state.version ~= picker.version then
        state.version = picker.version
        state.positions = {}
        state.tried = {}
    end

    for _, group in ipairs(picker.groups) do
        if group.length > 0 then
            local start = state.positions[group.priority] or group.seed
            for offset = 0, group.length - 1 do
                local index = ((start + offset - 1) % group.length) + 1
                local instance = group.sequence[index]
                if not instance then
                    goto CONTINUE_GROUP
                end
                if not state.tried[instance.name] and healthcheck.is_healthy(instance.name) then
                    state.positions[group.priority] = index % group.length + 1
                    state.tried[instance.name] = true
                    return instance
                end
            end
        end
        ::CONTINUE_GROUP::
    end

    return nil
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

    local picker = build_picker(conf)
    local instance = next_instance(picker, ctx)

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
    if not state then
        return status
    end

    if not (#conf.instances > 1) then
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

    local picker = build_picker(conf)
    local instance = next_instance(picker, ctx)
    if not instance then
        return ngx.HTTP_BAD_GATEWAY
    end

    ctx.picked_ai_instance = instance
    ctx.picked_ai_instance_name = instance.name

    return nil
end

return _M
