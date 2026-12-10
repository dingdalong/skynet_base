local class = require("class")
local greeting = require("domain.greeting")

---@class demo.HelloService
---@field new fun(self: demo.HelloService): demo.HelloService
---@field prefix string? 问候语前缀
local Hello = class()

Hello.commands = {
    greet = true,
}

function Hello:ctor()
    self.prefix = nil
end

function Hello:init()
    self.prefix = require("etc.cfg").greeting.prefix
end

---@param _ base.CommandContext
---@param name string?
---@return string
function Hello:greet(_, name)
    return greeting.format(assert(self.prefix, "服务尚未初始化"), name)
end

return Hello
