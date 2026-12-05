local json = require("cjson")
local command = require("docker.command")
local M = { socket = "/var/run/docker.sock", api = "/v1.47" }

local function escape(value)
    return (value:gsub("[^%w._~-]", function(byte) return string.format("%%%02X", byte:byte()) end))
end

function M.request(method, path, body, missing)
    local args = { "curl", "-q", "--silent", "--show-error", "--noproxy", "*", "--max-time", "30",
        "--unix-socket", M.socket, "-X", method, "-w", "%{http_code}", "http://localhost" .. M.api .. path }
    if body then
        table.move({ "-H", "Content-Type: application/json", "--data-binary", "@-" }, 1, 4, #args + 1, args)
    end
    local output = assert(command.run(args, body and json.encode(body)), "Docker 连接失败")
    local status = tonumber(output:sub(-3))
    if missing and status == 404 then return nil end
    assert(status and (status >= 200 and status < 300 or status == 304),
        string.format("Docker %s %s HTTP %s", method, path, status))
    if #output > 3 then return json.decode(output:sub(1, -4)) end
end

function M.image_id(image)
    return assert(M.request("GET", "/images/" .. escape(image) .. "/json").Id)
end

function M.tag(image, repository, tag)
    M.request("POST", "/images/" .. escape(image) .. "/tag?repo=" .. escape(repository) .. "&tag=" .. escape(tag))
end

function M.inspect(id, missing)
    return M.request("GET", "/containers/" .. escape(id) .. "/json", nil, missing)
end

function M.matches(actual, expected)
    if type(actual) ~= "table" then return false end
    for k, v in pairs(expected) do
        if actual[k] ~= v then return false end
    end
    return true
end

function M.list(labels)
    local filters = {}
    for k, v in pairs(labels) do filters[#filters + 1] = k .. "=" .. v end
    return M.request("GET", "/containers/json?all=1&filters=" .. escape(json.encode({ label = filters })))
end

function M.start(id)
    M.request("POST", "/containers/" .. escape(id) .. "/start")
end

function M.wait(id, timeout)
    local args = { "curl", "-q", "--silent", "--show-error", "--noproxy", "*",
        "--max-time", tostring(timeout or 15),
        "--unix-socket", M.socket, "-X", "POST", "-w", "%{http_code}",
        "http://localhost" .. M.api .. "/containers/" .. escape(id) .. "/wait" }
    local output = command.run(args)
    if not output then return nil end
    local status = tonumber(output:sub(-3))
    if not status or status < 200 or status >= 300 then return nil end
    local decoded = #output > 3 and json.decode(output:sub(1, -4)) or {}
    return decoded.StatusCode
end

function M.archive(id, path, dest, limit)
    local url = "http://localhost" .. M.api .. "/containers/" .. escape(id) .. "/archive?path=" .. escape(path)
    local status = assert(command.run({ "curl", "-q", "--silent", "--show-error", "--noproxy", "*",
        "--max-time", "30", "--max-filesize", tostring(limit), "--output", dest, "--write-out", "%{http_code}",
        "--unix-socket", M.socket, url }), "容器归档读取失败或超出限额")
    if status == "404" and M.inspect(id, true) then return false end
    assert(status == "200", "容器归档读取失败 HTTP " .. status)
    return true
end

function M.remove(id, force, missing, volumes)
    M.request("DELETE", "/containers/" .. escape(id) .. "?force=" .. (force and "1" or "0")
        .. "&v=" .. (volumes and "1" or "0"), nil, missing)
end

return M
