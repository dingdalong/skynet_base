local loader = require("domain.config")
local defaults = loader.defaults()

-- 全内网互信节点显式声明 auth = "none"；若暴露给不可信调用方则改为 "allowlist" 并配置 exposed。
defaults.cluster = {
    auth = "none",
    bind_host = "127.0.0.1",
    port = 0,
}
defaults.greeting = {
    prefix = "Hello",
}

return defaults
