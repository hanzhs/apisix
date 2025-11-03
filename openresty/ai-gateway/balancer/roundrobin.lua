local ipairs = ipairs
local table_insert = table.insert
local math_random = math.random

local healthcheck = require("openresty.ai-gateway.healthcheck")

local roundrobin = {}
roundrobin.__index = roundrobin

function roundrobin.new(instances)
    local sequence = {}

    for _, instance in ipairs(instances) do
        local weight = instance.weight or 1
        if weight < 1 then
            weight = 1
        end

        for _ = 1, weight do
            table_insert(sequence, instance)
        end
    end

    local length = #sequence

    return setmetatable({
        sequence = sequence,
        length = length,
        seed = math_random(1, length > 0 and length or 1),
    }, roundrobin)
end

function roundrobin:next(state, tried)
    if self.length == 0 then
        return nil
    end

    local start = state.position or self.seed

    for offset = 0, self.length - 1 do
        local index = ((start + offset - 1) % self.length) + 1
        local instance = self.sequence[index]

        if instance and not tried[instance.name] and healthcheck.is_healthy(instance.name) then
            state.position = (index % self.length) + 1
            return instance
        end
    end

    return nil
end

return roundrobin
