local Loader = require("config.loader")

local DomainConfig = setmetatable({}, { __index = Loader })

---领域级公共校验钩子：可在此补充跨节点统一约束（例如强制 cluster.auth 策略）。
---@param _ table
function DomainConfig.validate_domain(_)
end

---@param schema table|function?
---@return table
local function wrap_schema(schema)
    return {
        env = function()
            if type(schema) == "table" and schema.env then
                return schema.env(DomainConfig)
            end
            return {}
        end,
        normalize = function(config)
            if type(schema) == "table" and schema.normalize then
                schema.normalize(config, DomainConfig)
            end
        end,
        validate = function(config)
            DomainConfig.validate_domain(config)
            if type(schema) == "function" then
                schema(config, DomainConfig)
            elseif type(schema) == "table" and schema.validate then
                schema.validate(config, DomainConfig)
            end
        end,
    }
end

---@param common table
---@param override table?
---@param schema table|function?
---@param env table?
---@return table
function DomainConfig.build(common, override, schema, env)
    return Loader.build(common, override, wrap_schema(schema), env)
end

---@param schema table|function?
---@return table
function DomainConfig.load(schema)
    return Loader.load(wrap_schema(schema))
end

return DomainConfig
