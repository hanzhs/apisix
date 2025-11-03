# OpenResty `ai-gateway` Module

This directory contains a standalone implementation of the APISIX `ai-proxy-multi` plugin that can be embedded into a vanilla OpenResty deployment under the `ai-gateway` module namespace.

```
.
├── balancer
├── drivers
└── proxy
```

## Modules

| File | Purpose |
| --- | --- |
| `handler.lua` | Entry point that exposes `load`, `init_worker`, `access`, and `log` helpers to wire into OpenResty phases. |
| `config.lua` | Validates and stores plugin configuration, resolves endpoints, and wires health checks. |
| `balancer/init.lua` | Entry point that wires algorithm pickers with priority failover and retry helpers. |
| `balancer/roundrobin.lua` | Weighted round-robin picker used for default balancing and fallbacks. |
| `balancer/chash.lua` | Consistent-hashing picker that supports `hash_on` strategies. |
| `balancer/priority.lua` | Priority-aware wrapper that orders instance pools. |
| `proxy/init.lua` | Shared request pipeline that prepares the driver and collects logging metadata. |
| `healthcheck.lua` | Lightweight active HTTP health checker built on `lua-resty-http`. |
| `drivers/openai.lua` | OpenAI-compatible driver that performs request validation, proxying, SSE handling, and usage extraction. |
| `drivers/sse.lua` | Minimal Server-Sent Event parser used by the OpenAI driver. |
| `drivers/init.lua` | Provider registry that maps logical provider names to driver options. |

## Usage Overview

1. **Install dependencies**
   Ensure `lua-resty-http` and `lua-resty-core` are available in your OpenResty deployment. The health checker uses `ngx.timer` APIs, so the `http` subsystem must be enabled.

2. **Load configuration at init**
   ```lua
   local ai_gateway = require("openresty.ai-gateway.handler")

   ngx.timer.at(0, function()
       ai_gateway.load({
           timeout = 45000,
           keepalive = true,
           fallback_strategy = {"http_429", "http_5xx"},
           instances = {
               {
                   name = "primary-openai",
                   provider = "openai",
                   weight = 5,
                   auth = {
                       header = { Authorization = "Bearer ${OPENAI_KEY}" }
                   },
                   options = {
                       model = "gpt-4o-mini",
                       temperature = 0.2,
                   },
                   checks = {
                       active = {
                           type = "http",
                           http_path = "/v1/models",
                           interval = 5000,
                           healthy = { http_statuses = {200, 204}, interval = 5000 },
                           unhealthy = { http_statuses = {429, 500, 502, 503, 504}, interval = 3000 },
                       }
                   }
               },
               {
                   name = "backup-azure",
                   provider = "azure-openai",
                   priority = 1,
                   auth = {
                       header = { ["api-key"] = "${AZURE_KEY}" }
                   },
                   override = {
                       endpoint = "https://example-resource.openai.azure.com/openai/deployments/gpt-4o/chat/completions?api-version=2024-06-01"
                   }
               }
           ],
           logging = {
               summaries = true,
               payloads = false,
           }
       })
   end)
   ```

3. **Wire phases in `nginx.conf`**
   ```nginx
   init_worker_by_lua_block {
       require("openresty.ai-gateway.handler").init_worker()
   }

   server {
       location /v1/chat {
           access_by_lua_block {
               require("openresty.ai-gateway.handler").access()
           }

           log_by_lua_block {
               require("openresty.ai-gateway.handler").log()
           }
       }
   }
   ```

4. **Emit responses**
   The driver streams SSE responses back to the client whenever upstream supports `text/event-stream`. Non-streaming responses are buffered and written after the upstream request completes.

5. **Inspect logging metadata**
   Per-request metadata is attached under `ngx.ctx.ai_gateway`, for example:
   ```lua
   local ctx = ngx.ctx
   ngx.log(ngx.INFO, require("cjson.safe").encode(ctx.ai_gateway.summary))
   ```

## Limitations Compared to APISIX

- Supports both `roundrobin` and `chash` load-balancing algorithms with priority pools.
- Configuration hot reload is handled by calling `handler.load` again; integrate with your own config distribution mechanism as needed.
- Health checks use simple HTTP probes via `lua-resty-http`. More advanced strategies (gRPC, TCP) can be added in `healthcheck.lua`.

