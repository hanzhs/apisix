local ngx = ngx
local pairs = pairs
local type = type
local setmetatable = setmetatable

local drivers = require("openresty.ai-gateway.drivers")
local healthcheck = require("openresty.ai-gateway.healthcheck")

local _M = {}

local function ensure_ctx_table(ctx)
    ctx.var = ctx.var or {}
    ctx.ai_gateway = ctx.ai_gateway or {
        request = {},
        response = {},
    }
end

function _M.set_logging(ctx, summaries, payloads)
    ensure_ctx_table(ctx)
    local metrics = ctx.ai_gateway

    if summaries then
        metrics.summary = {
            request_model = ctx.var.request_llm_model,
            model = ctx.var.llm_model,
            duration_ms = ctx.var.llm_time_to_first_token,
            prompt_tokens = ctx.var.llm_prompt_tokens,
            completion_tokens = ctx.var.llm_completion_tokens,
            upstream_response_time = ctx.var.upstream_response_time,
        }
    end

    if payloads then
        metrics.request = ctx.var.llm_request_body
        metrics.response = {
            text = ctx.var.llm_response_text,
        }
    end
end

local function merge_model_options(body, options)
    if not options then
        return
    end

    for k, v in pairs(options) do
        if body[k] == nil then
            body[k] = v
        end
    end
end

function _M.before_proxy(conf, ctx, on_error)
    ensure_ctx_table(ctx)

    while true do
        local instance = ctx.picked_ai_instance
        if not instance then
            return ngx.HTTP_SERVICE_UNAVAILABLE, "no ai instance picked"
        end

        local driver_mod, metadata = drivers.driver(instance.provider)
        if not driver_mod then
            return ngx.HTTP_BAD_GATEWAY, metadata
        end

        local driver = driver_mod.new(instance, metadata.options or {})

        local request_body, err = driver:validate_request(ctx)
        if not request_body then
            return ngx.HTTP_BAD_REQUEST, err
        end

        merge_model_options(request_body, instance.options)

        ctx.var.llm_model = request_body.model or (instance.options and instance.options.model)
        ctx.var.request_llm_model = request_body.model
        ctx.var.llm_prompt_tokens = 0
        ctx.var.llm_completion_tokens = 0
        ctx.var.llm_time_to_first_token = 0
        ctx.var.llm_response_text = nil
        ctx.var.llm_request_body = request_body

        local extra_opts = {
            endpoint = instance._endpoint,
            headers = instance.auth.header,
            query = instance.auth.query,
            timeout = conf.timeout,
            keepalive = conf.keepalive,
            keepalive_timeout = conf.keepalive_timeout,
            keepalive_pool = conf.keepalive_pool,
            ssl_verify = conf.ssl_verify,
            logging = conf.logging,
        }

        if type(conf.additional_headers) == "table" then
            extra_opts.additional_headers = conf.additional_headers
        end

        local status, body, headers, sent = driver:request(ctx, request_body, extra_opts)
        if status == nil then
            status = ngx.HTTP_BAD_GATEWAY
        end

        local has_active_checks = instance.checks and instance.checks.active

        if has_active_checks then
            if status >= 200 and status < 500 then
                healthcheck.mark_success(instance.name)
            else
                healthcheck.mark_failure(instance.name)
            end
        end

        ctx.ai_gateway.response_body = body
        ctx.ai_gateway.response_headers = headers
        ctx.ai_gateway.response_sent = sent

        if on_error then
            local abort = on_error(ctx, conf, status)
            if abort then
                return abort, body
            end
        else
            return status, body
        end
    end
end

return _M
