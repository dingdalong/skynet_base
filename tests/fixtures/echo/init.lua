local skynet = require("skynet")
local Echo = require("class")()
local rpc = require("rpc")
Echo.commands = { handle_request = "handle_request", disconnect = "disconnect", drain = "drain" }

function Echo:ctor()
    self.drain_ticks = 0
    self.last_client = nil
end

function Echo:init()
    self.drain_ticks = math.tointeger(os.getenv("ECHO_DRAIN_TICKS") or "0") or 0
end

function Echo:handle_request(context, identity, connection, name, args, draining)
    assert(not draining and name == "EchoRepeatReq")
    self.last_client = {
        router = context.source,
        username = identity.username,
        connection = connection,
    }
    rpc.send(context.source, "publish", identity.username, "EchoRepeatedNtf", args, connection)
    return args
end

function Echo:disconnect() end

function Echo:drain()
    if self.drain_ticks > 0 then
        skynet.sleep(self.drain_ticks)
        if self.last_client then
            rpc.send(
                self.last_client.router,
                "publish",
                self.last_client.username,
                "EchoRepeatedNtf",
                { item = { echo_value = "drain-final" } },
                self.last_client.connection
            )
        end
    end
    return true
end

return Echo
