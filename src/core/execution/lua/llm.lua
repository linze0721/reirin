local remaining_calls = ...
local call = tools.call
local array, null = json.array, json.null
local type, error = type, error
local filter_schema = {
    type = "object",
    properties = { match = { type = "boolean" }, reason = { type = "string" } },
    required = { "match", "reason" },
    additionalProperties = false,
}

local function map(items, prompt, schema)
    if type(items) ~= "table" then error("llm items must be a list", 2) end
    local count = #items
    if count > remaining_calls() then error("llm helper exceeds remaining tool call budget; split across actions", 2) end
    local ids, calls = {}, {}
    for i = 1, count do
        local item = items[i]
        local id, text
        if type(item) == "string" then
            id, text = i - 1, item
        elseif type(item) == "table" then
            id, text = item.id, item.text
            if id == nil then id = item.path end
        end
        if id == nil or type(text) ~= "string" then error("llm item must be a string, {id, text}, or {path, text}", 2) end
        ids[i] = id
        calls[i] = call("ask_model", { prompt = prompt, input = text, schema = schema })
    end
    local replies = array({})
    for i = 1, count do
        local reply = calls[i]
        if reply.ok then
            local data = reply.result.json
            if data == nil then data = null end
            replies[i] = { id = ids[i], ok = true, data = data }
        else
            local failure = reply.result
            if failure == nil then failure = null end
            replies[i] = { id = ids[i], ok = false, error = failure }
        end
    end
    return replies
end

local function filter(items, question)
    local replies = map(items, question, filter_schema)
    local matches, failed = array({}), array({})
    for i = 1, #replies do
        local reply = replies[i]
        if not reply.ok then
            failed[#failed + 1] = { id = reply.id, error = reply.error }
        elseif reply.data.match then
            matches[#matches + 1] = { id = reply.id, reason = reply.data.reason }
        end
    end
    return { matches = matches, failed = failed }
end

return { map = map, filter = filter }
