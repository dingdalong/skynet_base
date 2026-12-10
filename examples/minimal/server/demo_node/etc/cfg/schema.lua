local Schema = {}

---@param loader table
---@return table
function Schema.env(loader)
    local prefix = loader.env("DEMO_GREETING_PREFIX")
    if not prefix then
        return {}
    end
    return {
        greeting = {
            prefix = prefix,
        },
    }
end

---@param config table
---@param loader table
function Schema.validate(config, loader)
    local greeting = loader.table_field(config.greeting, "greeting")
    loader.string_field(greeting.prefix, "greeting.prefix")
end

return Schema
