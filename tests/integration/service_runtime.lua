local skynet = require("skynet.manager")
local rpc = require("rpc")
local base_error = require("base_error")
local lfs = require("lfs")

local function read_all(path)
    local handle <close> = assert(io.open(path, "rb"))
    return assert(handle:read("a"))
end

local function write_all(path, content)
    local handle <close> = assert(io.open(path, "wb"))
    assert(handle:write(content))
end

local function remove_tree(path)
    if not lfs.symlinkattributes(path) then return end
    for entry in lfs.dir(path) do
        if entry ~= "." and entry ~= ".." then
            local child = path .. "/" .. entry
            if lfs.symlinkattributes(child, "mode") == "directory" then
                remove_tree(child)
            else
                os.remove(child)
            end
        end
    end
    lfs.rmdir(path)
end

skynet.start(function()
    local temp_dir
    local ok, err = xpcall(function()
        skynet.timeout(1500, function() os.exit(99) end)
        assert(table.concat(table.copy({ "preload", "ready" }), ":") == "preload:ready")
        assert(not pcall(skynet.newservice, "missing_runtime_worker"), "不存在的服务主体必须启动失败")
        local address = skynet.newservice("runtime_worker")
        assert(rpc.call(address, "version") == base_error.invalid_command)
        assert(rpc.call(address, "init", {}) == base_error.succ)
        local result = table.pack(rpc.call(address, "echo", nil, false, "tail", nil))
        assert(result.n == 6 and result[1] == base_error.succ and result[2] == skynet.self())
        assert(result[3] == nil and result[4] == false and result[5] == "tail" and result[6] == nil)
        assert(rpc.call(address, "ctor") == base_error.invalid_command)
        assert(rpc.call(address, "failure") == base_error.call_fail)
        assert(rpc.call(address, "wait", 310) == base_error.timeout)
        skynet.sleep(10)
        local wait_code, value = rpc.call_no_timeout(address, "wait", 310)
        assert(wait_code == base_error.succ and value == 2)
        result = table.pack(rpc.call_no_timeout(address, "echo", nil, false, "tail", nil))
        assert(result.n == 6 and result[1] == base_error.succ and result[2] == skynet.self())
        assert(result[3] == nil and result[4] == false and result[5] == "tail" and result[6] == nil)
        local code, version, value, class_identity, stable_class = rpc.call(address, "version")
        assert(code == base_error.succ and version == "v1" and value == 2 and stable_class)
        local prepared
        code, prepared = rpc.call(address, "prepare_update")
        assert(code == base_error.succ and prepared)
        local updated, update_error = skynet.call(address, "debug", "HOTFIX", "runtime_worker")
        assert(updated, update_error)
        local updated_identity
        code, version, value, updated_identity, stable_class = rpc.call(address, "version")
        assert(code == base_error.succ and version == "v2" and value == 2 and stable_class)
        assert(class_identity == updated_identity)
        assert(rpc.call(address, "close") == base_error.succ)
        assert(rpc.call(address, "close") == base_error.succ)
        assert(rpc.send(address, "status") == base_error.succ)
        skynet.kill(address)
        assert(rpc.call(address, "version") == base_error.call_fail)
        assert(rpc.call_no_timeout(address, "version") == base_error.call_fail)
        assert(rpc.send(address, "status") == base_error.call_fail)

        -- 对同一个运行中的 .database 实例分别热修 database.base 和项目入口 database。
        local db = skynet.newservice("database")
        skynet.name(".database", db)
        assert(rpc.call(db, "init", {}) == base_error.succ)
        local find_code, row = rpc.call(db, "find_one", "items", { _id = "k1" })
        assert(find_code == base_error.succ and row.collection == "items" and row.id == "k1" and row.source == "base-v1")
        local tag_code, tag = rpc.call(db, "project_tag", "check")
        assert(tag_code == base_error.succ and tag == "project-v1:check")

        -- 准备带修补后 database.base 的临时路径并注入到 .database VM 的 package.path。
        temp_dir = os.tmpname()
        os.remove(temp_dir)
        assert(lfs.mkdir(temp_dir))
        assert(lfs.mkdir(temp_dir .. "/database"))
        local base_source = read_all("src/service/database/base.lua")
        local needle = "function Database:find_one(_, collection, filter, projection)\n"
            .. "    return get_collection(self.db, collection):findOne(filter, projection)\nend"
        local patched_base, replaced = base_source:gsub(
            needle:gsub("([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1"),
            "function Database:find_one(_, collection, filter, projection)\n"
            .. "    local doc = get_collection(self.db, collection):findOne(filter, projection)\n"
            .. "    if doc then doc.source = 'base-v2' end\n"
            .. "    return doc\nend",
            1
        )
        assert(replaced == 1, "未找到 database.base.find_one")
        write_all(temp_dir .. "/database/base.lua", patched_base)
        local inject_path = temp_dir .. "/prepend_path.lua"
        write_all(inject_path, string.format(
            'package.path = %q .. ";" .. package.path\n',
            temp_dir .. "/?.lua;tests/fixtures/runtime/v2/service/?/init.lua"
        ))
        local inject_ok = skynet.call(db, "debug", "RUN", read_all(inject_path), inject_path)
        assert(inject_ok ~= false, "注入临时搜索路径失败")

        local ok_base, err_base, report_base = skynet.call(db, "debug", "HOTFIX", "database.base")
        assert(ok_base, err_base)
        assert(#report_base.updated == 1 and report_base.updated[1] == "database.base")
        find_code, row = rpc.call(db, "find_one", "items", { _id = "k1" })
        assert(find_code == base_error.succ and row.source == "base-v2", "database.base 热修未生效")
        tag_code, tag = rpc.call(db, "project_tag", "check")
        assert(tag_code == base_error.succ and tag == "project-v1:check")

        local ok_sub, err_sub, report_sub = skynet.call(db, "debug", "HOTFIX", "database")
        assert(ok_sub, err_sub)
        assert(#report_sub.updated == 1 and report_sub.updated[1] == "database")
        tag_code, tag = rpc.call(db, "project_tag", "check")
        assert(tag_code == base_error.succ and tag == "project-v2:check", "项目 database 热修未生效")
        find_code, row = rpc.call(db, "find_one", "items", { _id = "k1" })
        assert(find_code == base_error.succ and row.source == "base-v2", "基类热修不应被子类热修回退")

        assert(rpc.call(db, "close") == base_error.succ)
        skynet.kill(db)
    end, debug.traceback)
    if temp_dir then remove_tree(temp_dir) end
    io.stderr:write(ok and "SERVICE_RUNTIME_OK\n" or "SERVICE_RUNTIME_FAILED: " .. tostring(err) .. "\n")
    io.stderr:flush()
    os.exit(ok and 0 or 1)
end)
