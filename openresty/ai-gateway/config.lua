local ipairs = ipairs
local tonumber = tonumber
local string_match = string.match
local string_lower = string.lower

local drivers = require("openresty.ai-gateway.drivers")
local healthcheck = require("openresty.ai-gateway.healthcheck")

local _M = {}

local state = {
    version = 0,
    conf = nil,
}

local endpoint_pattern = "^(https?)://([^/?#:]+):?(%d*)(/?.*)$"

local function parse_endpoint(endpoint, metadata)
    if not endpoint or endpoint == "" then
        endpoint = metadata.default_endpoint
    end

    if not endpoint then
        return nil, "provider requires explicit endpoint"
    end

    local scheme, host, port, path = string_match(endpoint, endpoint_pattern)
    if not scheme then
        return nil, "invalid endpoint: " .. endpoint
    end

    if port == nil or port == "" then
        if scheme == "https" then
            port = 443
        else
            port = 80
        end
    else
        port = tonumber(port)
    end

    local raw_path = path ~= "" and path or metadata.default_path or "/"
    local clean_path, query = raw_path:match("^([^?]*)%??(.*)$")
    if clean_path == "" then
        clean_path = "/"
    end

    return {
        scheme = string_lower(scheme),
        host = host,
        port = port,
        path = clean_path,
        query = query ~= "" and query or nil,
    }
end

local function normalize_instance(instance)
    if type(instance.name) ~= "string" or instance.name == "" then
        return nil, "instance name is required"
    end

    if type(instance.provider) ~= "string" or instance.provider == "" then
        return nil, "instance provider is required"
    end

    local metadata = drivers.metadata(instance.provider)
    if not metadata then
        return nil, "unsupported provider: " .. instance.provider
    end

    instance.weight = tonumber(instance.weight or 1) or 1
    if instance.weight < 1 then
        instance.weight = 1
    end

    instance.priority = tonumber(instance.priority or 0) or 0

    instance.auth = instance.auth or { header = {}, query = {} }
    instance.auth.header = instance.auth.header or {}
    instance.auth.query = instance.auth.query or {}
    instance.options = instance.options or {}

    local endpoint = nil
    if instance.override and instance.override.endpoint then
        endpoint = instance.override.endpoint
    end

    local parsed, err = parse_endpoint(endpoint, metadata)
    if not parsed then
        return nil, err
    end

    instance._endpoint = parsed
    instance._driver_name = metadata.driver
    instance._driver_opts = metadata.options or {}
    instance._default_path = metadata.default_path

    if not instance.checks then
        instance.checks = nil
    end

    return instance
end

function _M.set(conf)
    if type(conf) ~= "table" then
        return nil, "configuration must be a table"
    end

    if type(conf.instances) ~= "table" or #conf.instances == 0 then
        return nil, "at least one instance is required"
    end

    if not conf.balancer then
        conf.balancer = { algorithm = "roundrobin" }
    end

    if conf.balancer.algorithm ~= "roundrobin" then
        return nil, "only roundrobin balancer is supported in OpenResty port"
    end

    for idx, instance in ipairs(conf.instances) do
        local ok, err = normalize_instance(instance)
        if not ok then
            return nil, string.format("invalid instance at index %d: %s", idx, err)
        end
    end

    state.conf = conf
    state.version = state.version + 1

    local verify = conf.ssl_verify
    if verify == nil then
        verify = true
    end
    healthcheck.sync(conf.instances, verify)

    return true
end

function _M.get()
    return state.conf
end

function _M.version()
    return state.version
end

return _M
