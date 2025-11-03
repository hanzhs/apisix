local ipairs = ipairs
local table_insert = table.insert
local table_sort = table.sort

local priority = {}
priority.__index = priority

local function build_groups(instances)
    local groups = {}
    local index = {}

    for _, instance in ipairs(instances) do
        local level = instance.priority or 0
        local bucket = groups[level]
        if not bucket then
            bucket = { priority = level, instances = {} }
            groups[level] = bucket
            table_insert(index, bucket)
        end

        table_insert(bucket.instances, instance)
    end

    table_sort(index, function(a, b)
        return a.priority < b.priority
    end)

    return index
end

local function ensure_state(ctx, picker)
    ctx.ai_multi_state = ctx.ai_multi_state or {}
    local state = ctx.ai_multi_state

    if state.version ~= picker.version then
        state.version = picker.version
        state.groups = {}
        state.tried = {}
    end

    return state
end

function priority.build(conf, algorithm, version_key)
    local ordered_groups = build_groups(conf.instances)
    local groups = {}

    for _, group in ipairs(ordered_groups) do
        local picker, err = algorithm.new(group.instances, conf)
        if not picker then
            return nil, err or "failed to build balancer picker"
        end

        table_insert(groups, {
            priority = group.priority,
            picker = picker,
        })
    end

    return setmetatable({
        version = version_key,
        groups = groups,
    }, priority)
end

function priority:pick(ctx)
    local state = ensure_state(ctx, self)

    for _, group in ipairs(self.groups) do
        local gstate = state.groups[group.priority]
        if not gstate then
            gstate = {}
            state.groups[group.priority] = gstate
        end

        local instance = group.picker:next(gstate, state.tried, ctx)
        if instance then
            state.tried[instance.name] = true
            return instance
        end
    end

    return nil
end

return priority
