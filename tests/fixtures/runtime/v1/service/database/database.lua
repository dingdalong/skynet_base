local class = require("class")
local Base = require("database.base")

local Database = setmetatable(class(), { __index = Base })

Database.commands = setmetatable({
    project_tag = "project_tag",
}, { __index = Base.commands })

function Database:init()
    self.db = {
        getCollection = function(_, collection)
            return {
                findOne = function(_, filter)
                    return { collection = collection, id = filter._id, source = "base-v1" }
                end,
            }
        end,
    }
end

function Database:project_tag(_, label)
    return "project-v1:" .. tostring(label)
end

return Database
