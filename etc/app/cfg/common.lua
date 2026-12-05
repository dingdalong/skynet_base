local skynet = require("skynet")
local loader = require("config.loader")
local defaults = loader.defaults()

defaults.database = loader.app_database("database.base", skynet.getenv("start") == "app_main")
defaults.application = loader.application_defaults()
defaults.cluster = loader.app_cluster()

return defaults
