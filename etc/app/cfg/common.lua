local skynet = require("skynet")
local loader = require("config.loader")
local defaults = loader.defaults()

defaults.database = loader.app_database("database.base", skynet.getenv("start") == "app_main")
defaults.application = loader.application_defaults()
defaults.cluster = {
    port = 0,
    peers = {
        center = "127.0.0.1:" .. (os.getenv("APP_CENTER_PORT") or "18081"),
    },
    exposed = {
        [".app_endpoint"] = {
            commands = {
                hello = true,
                request = true,
                disconnect = true,
                events = true,
                drain = true,
                finish = true,
            },
            require_app_key = true,
        },
    },
}

return defaults
