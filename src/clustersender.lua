local socket = require("skynet.socket")
local config = require("etc.cfg")

-- 统一大小包发送优先级，避免 >32 KiB 跨节点大请求被小包插队乱序或饿死。
socket.lwrite = socket.write
assert(loadfile(config.runtime.skynet_root .. "service/clustersender.lua"))(...)
