local ngx = ngx
local ipairs = ipairs
local type = type
local table_concat = table.concat
local tostring = tostring

local resty_chash = require("resty.chash")

local roundrobin = require("openresty.ai-gateway.balancer.roundrobin")
local healthcheck = require("openresty.ai-gateway.healthcheck")

local chash = {}
chash.__index = chash

local function normalize_var(expr)
    if type(expr) ~= "string" or expr == "" then
        return nil
    end

    if expr:sub(1, 1) == "$" then
        expr = expr:sub(2)
    end

    return expr
end

local function resolve_var(ctx, expr)
    expr = normalize_var(expr)
    if not expr or not ctx or not ctx.var then
        return nil
    end

    return ctx.var[expr]
end

local function resolve_consumer(ctx)
    local consumer = ctx.authenticated_consumer
    if not consumer then
        return nil
    end

    return consumer.consumer_id or consumer.id or consumer.username or consumer.user_id
end

function chash.new(instances, conf)
    local nodes = {}
    local map = {}

    for _, instance in ipairs(instances) do
        local weight = instance.weight or 1
        if weight < 1 then
            weight = 1
        end

        nodes[instance.name] = weight
        map[instance.name] = instance
    end

    local picker, err = resty_chash:new(nodes)
    if not picker then
        return nil, err
    end

    return setmetatable({
        balancer = conf.balancer or {},
        picker = picker,
        nodes = nodes,
        instances = map,
        fallback = roundrobin.new(instances),
    }, chash)
end

function chash:compute_hash_key(ctx)
    local balancer = self.balancer
    local hash_on = balancer.hash_on or "vars"
    local key = balancer.key

    if hash_on == "vars" then
        return resolve_var(ctx, key)
    end

    if hash_on == "vars_combinations" then
        if type(key) == "table" then
            local parts = {}
            for idx, expr in ipairs(key) do
                parts[idx] = resolve_var(ctx, expr) or ""
            end
            return table_concat(parts, "#")
        elseif type(key) == "string" then
            return resolve_var(ctx, key)
        end
    end

    if hash_on == "header" then
        if not key then
            return nil
        end
        local headers = ngx.req.get_headers()
        local value = headers and headers[key]
        if type(value) == "table" then
            value = value[1]
        end
        return value
    end

    if hash_on == "cookie" then
        if not key or not ctx or not ctx.var then
            return nil
        end
        local cookie_var = "cookie_" .. key
        return ctx.var[cookie_var]
    end

    if hash_on == "consumer" then
        return resolve_consumer(ctx)
    end

    return key and tostring(key) or nil
end

function chash:next(state, tried, ctx)
    local key = self:compute_hash_key(ctx)
    if not key then
        state.fallback = state.fallback or {}
        return self.fallback:next(state.fallback, tried)
    end

    local server = self.picker:find(key)
    if not server then
        return nil
    end

    local instance = self.instances[server]
    if not instance then
        return nil
    end

    if tried[instance.name] or not healthcheck.is_healthy(instance.name) then
        tried[instance.name] = true
        state.fallback = state.fallback or {}
        return self.fallback:next(state.fallback, tried)
    end

    return instance
end

return chash
