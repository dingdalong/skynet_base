local agent_fs = require("agent_filesystem")
local json = require("cjson")
local process_runner = require("helper.process_runner")

local M = {}

M.KUBECTL_BIN = "/usr/local/bin/kubectl"

---@param args string[]
---@param opts table?
---@return boolean ok, string stdout, string stderr, integer exit_code
function M.run(args, opts)
    opts = opts or {}
    return process_runner.exec_binary(opts.bin or M.KUBECTL_BIN, args, opts)
end

local function run_with_manifest(sub_args, namespace, manifest_text, opts)
    opts = opts or {}
    assert(type(manifest_text) == "string" and #manifest_text > 0, "K8s 清单内容不能为空")
    local temp_path = assert(agent_fs.temporary_file(manifest_text))
    local cleanup <close> = setmetatable({}, {
        __close = function() os.remove(temp_path) end,
    })
    local args = {}
    for i = 1, #sub_args do
        args[#args + 1] = sub_args[i]
    end
    if namespace and namespace ~= "" then
        args[#args + 1] = "-n"
        args[#args + 1] = namespace
    end
    args[#args + 1] = "-f"
    args[#args + 1] = temp_path
    return M.run(args, opts)
end

---将清单写入 0600 临时文件并执行 kubectl apply --server-side。
---@param namespace string?
---@param manifest_text string
---@param opts table?
---@return boolean ok, string stdout, string stderr, integer exit_code
function M.apply(namespace, manifest_text, opts)
    opts = opts or {}
    local sub_args = { "apply", "--server-side", "--force-conflicts" }
    if opts.field_manager then
        sub_args[#sub_args + 1] = "--field-manager=" .. opts.field_manager
    end
    return run_with_manifest(sub_args, namespace, manifest_text, opts)
end

---将清单写入 0600 临时文件并执行 kubectl create。
---@param namespace string?
---@param manifest_text string
---@param opts table?
---@return boolean ok, string stdout, string stderr, integer exit_code
function M.create(namespace, manifest_text, opts)
    return run_with_manifest({ "create" }, namespace, manifest_text, opts)
end

---将清单写入 0600 临时文件并执行 kubectl replace（整份覆盖，清除已删键）。
---@param namespace string?
---@param manifest_text string
---@param opts table?
---@return boolean ok, string stdout, string stderr, integer exit_code
function M.replace(namespace, manifest_text, opts)
    return run_with_manifest({ "replace" }, namespace, manifest_text, opts)
end

---@param namespace string
---@param resource string
---@param name string?
---@param opts table?
---@return table? decoded, string? err
function M.get_json(namespace, resource, name, opts)
    opts = opts or {}
    local args = { "-n", namespace, "get", resource }
    if name and name ~= "" then
        args[#args + 1] = name
    end
    if opts.selector then
        args[#args + 1] = "-l"
        args[#args + 1] = opts.selector
    end
    args[#args + 1] = "-o"
    args[#args + 1] = "json"
    local ok, stdout, stderr = M.run(args, opts)
    if not ok then
        if stderr:find("NotFound", 1, true) or stderr:find("not found", 1, true) then
            return nil, "not_found"
        end
        return nil, stderr ~= "" and stderr or "kubectl get failed"
    end
    local ok_dec, decoded = pcall(json.decode, stdout)
    if not ok_dec or type(decoded) ~= "table" then
        return nil, "kubectl json decode failed"
    end
    return decoded
end

---@param namespace string
---@param resource string
---@param target string?
---@param opts table?
---@return boolean ok, string stderr
function M.delete(namespace, resource, target, opts)
    opts = opts or {}
    local args = { "-n", namespace, "delete", resource }
    if target and target ~= "" then
        args[#args + 1] = target
    end
    if opts.selector then
        args[#args + 1] = "-l"
        args[#args + 1] = opts.selector
    end
    args[#args + 1] = "--ignore-not-found=true"
    if opts.wait == false then
        args[#args + 1] = "--wait=false"
    end
    if opts.grace_period ~= nil then
        args[#args + 1] = "--grace-period=" .. tostring(opts.grace_period)
    end
    if opts.force then
        args[#args + 1] = "--force"
    end
    local ok, _, stderr = M.run(args, opts)
    return ok, stderr
end

---@param namespace string
---@param resource string
---@param replicas integer
---@param opts table?
---@return boolean ok, string stderr
function M.scale(namespace, resource, replicas, opts)
    opts = opts or {}
    local args = { "-n", namespace, "scale", resource, "--replicas=" .. tostring(replicas) }
    local ok, _, stderr = M.run(args, opts)
    return ok, stderr
end

---启动带 stdin 管道的 kubectl exec -i 流式子进程，供 Sandbox Manager 转发自有帧。
---@param namespace string
---@param pod string
---@param container string
---@param cmd_argv string[]
---@param opts table?
---@return userdata child
function M.spawn_exec(namespace, pod, container, cmd_argv, opts)
    opts = opts or {}
    local args = { "exec", "-i", "-n", namespace, pod, "-c", container, "--" }
    for i = 1, #cmd_argv do
        args[#args + 1] = cmd_argv[i]
    end
    return process_runner.spawn(opts.bin or M.KUBECTL_BIN, args, {
        launcher = opts.launcher,
        cwd = opts.cwd,
        env = opts.env,
        with_stdin = true,
    })
end

return M
