local crypto = require("helper.crypto")

local M = {}

---@param app_id string
---@return string
function M.app_hash(app_id)
    assert(type(app_id) == "string" and app_id ~= "", "应用 ID 不能为空")
    return crypto.sha256_hex(app_id):sub(1, 12)
end

---@param app_id string
---@return string
function M.app_name(app_id)
    return "app-" .. M.app_hash(app_id)
end

---@param app_id string
---@param env_hash string
---@return string
function M.env_secret_name(app_id, env_hash)
    assert(type(env_hash) == "string" and env_hash:match("^[0-9a-f]+$") and #env_hash >= 8 and #env_hash <= 16,
        "环境变量哈希无效")
    return string.format("%s-env-%s", M.app_name(app_id), env_hash)
end

---@param app_id string
---@return string
function M.pvc_name(app_id)
    return "vol-" .. M.app_hash(app_id)
end

---@param app_id string
---@param template_name string
---@return string
function M.sandbox_policy_name(app_id, template_name)
    assert(type(template_name) == "string" and template_name ~= "", "沙盒模板名不能为空")
    return string.format("sb-%s-%s", M.app_hash(app_id), template_name)
end

---@param app_id string
---@param lease_hash string?
---@param suffix string
---@return string
function M.sandbox_pod_name(app_id, lease_hash, suffix)
    return string.format("sb-%s-%s-%s", M.app_hash(app_id), tostring(lease_hash or ""):sub(1, 8), suffix)
end

---@param app_id string
---@param apps_namespace string
---@return string
function M.app_host(app_id, apps_namespace)
    return string.format("%s.%s.svc", M.app_name(app_id), apps_namespace)
end

---@param project string
---@param app_id string
---@param role string?
---@param extra table<string, string>?
---@return table<string, string>
function M.base_labels(project, app_id, role, extra)
    local labels = {
        ["skynet.io/project"] = project,
        ["skynet.io/app"] = app_id,
        ["skynet.io/app-hash"] = M.app_hash(app_id),
        ["skynet.io/role"] = role or "app",
    }
    if type(extra) == "table" then
        for key, value in pairs(extra) do
            labels[key] = value
        end
    end
    return labels
end

return M
