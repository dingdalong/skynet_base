local skynet = require("skynet")
local config = require("etc.cfg")
local Echo = require("class")()
local rpc = require("rpc")
Echo.commands = { handle_request = true, drain = true }

function Echo:ctor()
    self.drain_ticks = 0
    self.last_client = nil
end

function Echo:init()
    self.drain_ticks = math.tointeger(config.echo and config.echo.drain_ticks or 0) or 0
end

function Echo:handle_request(context, identity, name, args)
    assert(name == "EchoRepeatReq")
    self.last_client = {
        router = context.source,
        username = identity.username,
    }
    rpc.send(context.source, "publish", identity.username, "EchoRepeatedNtf", args)
    return args
end

function Echo:drain()
    if self.drain_ticks > 0 then
        skynet.sleep(self.drain_ticks)
        if self.last_client then
            rpc.send(
                self.last_client.router,
                "publish",
                self.last_client.username,
                "EchoRepeatedNtf",
                { item = { echo_value = "drain-final" } }
            )
        end
    end
    return true
end

return Echo
