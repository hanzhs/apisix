local setmetatable = setmetatable
local type = type
local ipairs = ipairs
local pairs = pairs

local registry = {}
local driver_cache = {}

local function register(name, metadata)
    if type(name) ~= "string" then
        error("driver name must be string")
    end
    metadata.driver = metadata.driver or "openresty.ai-gateway.drivers.openai"
    registry[name] = metadata
end

register("openai", {
    driver = "openresty.ai-gateway.drivers.openai",
    default_endpoint = "https://api.openai.com/v1/chat/completions",
    default_path = "/v1/chat/completions",
    options = {
        remove_model = false,
    }
})

register("deepseek", {
    driver = "openresty.ai-gateway.drivers.openai",
    default_endpoint = "https://api.deepseek.com/v1/chat/completions",
    default_path = "/v1/chat/completions",
    options = {
        remove_model = false,
    }
})

register("aimlapi", {
    driver = "openresty.ai-gateway.drivers.openai",
    default_endpoint = "https://api.aimlapi.com/v1/chat/completions",
    default_path = "/v1/chat/completions",
    options = {
        remove_model = false,
    }
})

register("openai-compatible", {
    driver = "openresty.ai-gateway.drivers.openai",
    default_endpoint = nil,
    default_path = "/v1/chat/completions",
    options = {
        remove_model = false,
    }
})

register("azure-openai", {
    driver = "openresty.ai-gateway.drivers.openai",
    default_endpoint = nil,
    default_path = "/openai/deployments/chat/completions",
    options = {
        remove_model = true,
    }
})

local _M = {}

function _M.metadata(name)
    return registry[name]
end

function _M.driver(name)
    local metadata = registry[name]
    if not metadata then
        return nil, "unknown provider: " .. tostring(name)
    end

    local mod = driver_cache[metadata.driver]
    if not mod then
        mod = require(metadata.driver)
        driver_cache[metadata.driver] = mod
    end

    return mod, metadata
end

return _M
