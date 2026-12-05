local command = require("docker.command")
local M = {}

-- 调用方确定清单（可省略，此时仅用标准输入或项目名）、目标服务及操作。应用配置通过标准输入覆盖。
function M.run(project, file, args, input, env)
    local argv = { "timeout", "90", "docker", "compose", "-p", project }
    if file then table.move({ "-f", file }, 1, 2, #argv + 1, argv) end
    if input then table.move({ "-f", "-" }, 1, 2, #argv + 1, argv) end
    table.move(args, 1, #args, #argv + 1, argv)
    return command.run(argv, input, env)
end

return M
