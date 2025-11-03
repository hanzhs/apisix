local ngx = ngx
local http = require("resty.http")
local cjson = require("cjson.safe")
local sse = require("openresty.ai-gateway.drivers.sse")

local pairs = pairs
local type = type
local ipairs = ipairs
local tostring = tostring
local table_concat = table.concat
local math_floor = math.floor
local ngx_now = ngx.now
local ngx_escape_uri = ngx.escape_uri

local CONTENT_TYPE_JSON = "application/json"

local function log(level, ...)
    ngx.log(level, "[ai-gateway] ", ...)
end

local function read_body()
    ngx.req.read_body()
    local body = ngx.req.get_body_data()
    if body then
        return body
    end

    local file = ngx.req.get_body_file()
    if not file then
        return nil
    end

    local fd, err = io.open(file, "rb")
    if not fd then
        return nil, err
    end

    local data = fd:read("*a")
    fd:close()
    return data
end

local function build_query(query)
    local parts = {}
    if not query then
        return nil
    end

    for k, v in pairs(query) do
        parts[#parts + 1] = ngx_escape_uri(k) .. "=" .. ngx_escape_uri(v)
    end

    if #parts == 0 then
        return nil
    end

    return table_concat(parts, "&")
end

local function merge_headers(base, extra)
    local headers = {}
    if base then
        for k, v in pairs(base) do
            headers[k] = v
        end
    end
    if extra then
        for k, v in pairs(extra) do
            headers[k] = v
        end
    end
    return headers
end

local function shallow_copy(tbl)
    local copy = {}
    for k, v in pairs(tbl) do
        copy[k] = v
    end
    return copy
end

local driver = {}
local driver_mt = { __index = driver }

function driver.new(instance, opts)
    return setmetatable({
        instance = instance,
        opts = opts or {},
    }, driver_mt)
end

function driver:validate_request(ctx)
    local headers = ngx.req.get_headers()
    local ct = headers["content-type"] or headers["Content-Type"] or CONTENT_TYPE_JSON
    if not ct:find(CONTENT_TYPE_JSON, 1, true) then
        return nil, "unsupported content-type: " .. ct
    end

    local raw_body, err = read_body()
    if err then
        log(ngx.ERR, "failed to read request body: ", err)
        return nil, "failed to read request body"
    end

    if not raw_body or raw_body == "" then
        raw_body = "{}"
    end

    local body, decode_err = cjson.decode(raw_body)
    if not body then
        return nil, "invalid json body: " .. (decode_err or "unknown error")
    end

    return body
end

local function set_response_headers(res)
    for k, v in pairs(res.headers or {}) do
        local lower = k:lower()
        if lower ~= "connection" and lower ~= "transfer-encoding" then
            ngx.header[k] = v
        end
    end
end

local function update_usage(ctx, usage)
    if type(usage) ~= "table" then
        return
    end

    ctx.var.llm_prompt_tokens = usage.prompt_tokens or 0
    ctx.var.llm_completion_tokens = usage.completion_tokens or 0
    ctx.var.llm_response_text = ctx.var.llm_response_text or ""
    ctx.ai_gateway = ctx.ai_gateway or {}
    ctx.ai_gateway.usage = usage
end

local function handle_stream(ctx, res)
    local reader = res.body_reader
    if not reader then
        return res.status
    end

    ngx.status = res.status
    set_response_headers(res)

    local full_contents = {}

    while true do
        local chunk, err = reader()
        if err then
            log(ngx.ERR, "failed to read stream chunk: ", err)
            return ngx.HTTP_BAD_GATEWAY
        end
        if not chunk then
            break
        end

        if ctx.var.llm_time_to_first_token == 0 then
            ctx.var.llm_time_to_first_token = math_floor((ngx_now() - ctx.llm_request_start_time) * 1000)
        end

        local events = sse.decode(chunk)
        for _, event in ipairs(events) do
            if event.type == "message" and event.data and event.data ~= "" then
                local data = cjson.decode(event.data)
                if data and data.choices then
                    for _, choice in ipairs(data.choices) do
                        if choice.delta and choice.delta.content then
                            full_contents[#full_contents + 1] = choice.delta.content
                        end
                    end
                end
                if data and data.usage then
                    update_usage(ctx, data.usage)
                end
            elseif event.type == "done" then
                ctx.var.llm_request_done = true
            end
        end

        ngx.print(chunk)
        ngx.flush(true)
    end

    ctx.var.llm_response_text = table_concat(full_contents, "")
    ctx.var.upstream_response_time = math_floor((ngx_now() - ctx.llm_request_start_time) * 1000)

    return res.status, nil, nil, true
end

function driver:request(ctx, request_body, extra_opts)
    local endpoint = extra_opts.endpoint
    local httpc, err = http.new()
    if not httpc then
        log(ngx.ERR, "failed to create http client: ", err)
        return ngx.HTTP_BAD_GATEWAY
    end

    if extra_opts.timeout then
        httpc:set_timeout(extra_opts.timeout)
    end

    local ok, conn_err = httpc:connect(endpoint.host, endpoint.port)
    if not ok then
        log(ngx.ERR, "failed to connect to upstream: ", conn_err)
        return ngx.HTTP_BAD_GATEWAY
    end

    if endpoint.scheme == "https" then
        local ssl_ok, ssl_err = httpc:ssl_handshake(nil, endpoint.host, extra_opts.ssl_verify ~= false)
        if not ssl_ok then
            log(ngx.ERR, "failed ssl handshake: ", ssl_err)
            return ngx.HTTP_BAD_GATEWAY
        end
    end

    if request_body.stream then
        ctx.var.request_type = "ai_stream"
    else
        ctx.var.request_type = "ai_chat"
    end

    local payload = shallow_copy(request_body)
    if self.opts.remove_model then
        payload.model = nil
    end

    local body, encode_err = cjson.encode(payload)
    if not body then
        return ngx.HTTP_BAD_REQUEST, encode_err
    end

    ctx.llm_request_start_time = ngx_now()

    local headers = merge_headers(extra_opts.headers, extra_opts.additional_headers)
    headers["Content-Type"] = CONTENT_TYPE_JSON
    headers["Accept"] = "application/json, text/event-stream"

    local path = endpoint.path or "/"
    local query_segments = {}
    if endpoint.query then
        query_segments[#query_segments + 1] = endpoint.query
    end
    local extra_query = build_query(extra_opts.query)
    if extra_query then
        query_segments[#query_segments + 1] = extra_query
    end
    local query = ""
    if #query_segments > 0 then
        query = "?" .. table_concat(query_segments, "&")
    end

    local res, req_err = httpc:request({
        method = "POST",
        path = path .. query,
        body = body,
        headers = headers,
    })

    if not res then
        log(ngx.ERR, "failed to send request: ", req_err)
        return ngx.HTTP_GATEWAY_TIMEOUT
    end

    local content_type = res.headers["Content-Type"] or res.headers["content-type"]
    if content_type and content_type:find("text/event-stream", 1, true) then
        local status = handle_stream(ctx, res)
        if extra_opts.keepalive ~= false then
            httpc:set_keepalive(extra_opts.keepalive_timeout or 60000, extra_opts.keepalive_pool or 16)
        else
            httpc:close()
        end
        return status, nil, nil, true
    end

    local raw_body, read_err = res:read_body()
    if not raw_body then
        log(ngx.ERR, "failed to read response body: ", read_err)
        return ngx.HTTP_BAD_GATEWAY
    end

    ngx.status = res.status
    set_response_headers(res)
    if extra_opts.keepalive ~= false then
        httpc:set_keepalive(extra_opts.keepalive_timeout or 60000, extra_opts.keepalive_pool or 16)
    else
        httpc:close()
    end

    local decoded = cjson.decode(raw_body)
    if decoded then
        if decoded.usage then
            update_usage(ctx, decoded.usage)
        end
        if decoded.choices then
            local contents = {}
            for _, choice in ipairs(decoded.choices) do
                if choice.message and choice.message.content then
                    contents[#contents + 1] = choice.message.content
                end
            end
            ctx.var.llm_response_text = table_concat(contents, "\n")
        end
    end

    if ctx.var.llm_time_to_first_token == 0 then
        ctx.var.llm_time_to_first_token = math_floor((ngx_now() - ctx.llm_request_start_time) * 1000)
    end
    ctx.var.upstream_response_time = ctx.var.llm_time_to_first_token

    return res.status, raw_body, res.headers, false
end

return {
    new = function(instance, opts)
        return driver.new(instance, opts)
    end
}
