local ngx = ngx
local pairs = pairs
local math_randomseed = math.randomseed
local ngx_time = ngx.time
local worker_pid = ngx.worker and ngx.worker.pid

local config = require("openresty.ai-gateway.config")
local balancer = require("openresty.ai-gateway.balancer")
local proxy = require("openresty.ai-gateway.proxy")

local _M = {}

function _M.load(conf)
    return config.set(conf)
end

function _M.init_worker()
    local pid = worker_pid and worker_pid() or 0
    math_randomseed(ngx_time() + pid)
end

local function send_response(ctx, status, body)
    status = status or ngx.HTTP_INTERNAL_SERVER_ERROR
    local response_headers = ctx.ai_gateway and ctx.ai_gateway.response_headers
    if response_headers then
        for k, v in pairs(response_headers) do
            ngx.header[k] = v
        end
    end

    local response_sent = ctx.ai_gateway and ctx.ai_gateway.response_sent
    if not response_sent and body then
        ngx.status = status
        ngx.print(body)
    else
        ngx.status = status
    end

    return ngx.exit(status)
end

function _M.access()
    local conf = config.get()
    if not conf then
        return ngx.exit(ngx.HTTP_SERVICE_UNAVAILABLE)
    end

    local ctx = ngx.ctx
    local instance = balancer.pick_instance(conf, ctx)
    if not instance then
        return ngx.exit(ngx.HTTP_SERVICE_UNAVAILABLE)
    end

    ctx.picked_ai_instance = instance
    ctx.picked_ai_instance_name = instance.name
    local status, body = proxy.before_proxy(conf, ctx, function(c, plugin_conf, code)
        return balancer.retry(c, plugin_conf, code)
    end)

    return send_response(ctx, status, body)
end

function _M.log()
    local conf = config.get()
    if not conf or not conf.logging then
        return
    end

    proxy.set_logging(ngx.ctx, conf.logging.summaries, conf.logging.payloads)
end

return _M
