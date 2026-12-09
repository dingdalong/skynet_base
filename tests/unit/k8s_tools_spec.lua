local crane = require("k8s.crane")
local kubectl = require("k8s.kubectl")
local names = require("k8s.names")
local lfs = require("lfs")

local function rm_rf(path)
    local attr = lfs.symlinkattributes(path)
    if not attr then return end
    if attr.mode == "directory" then
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then
                rm_rf(path .. "/" .. name)
            end
        end
        lfs.rmdir(path)
    else
        os.remove(path)
    end
end

local function write_executable(path, content)
    local f <close> = assert(io.open(path, "wb"))
    assert(f:write(content))
    assert(f:flush())
    assert(os.execute("chmod 755 " .. path))
end

local function tar_header(name, size, typeflag, linkname)
    local h = string.rep("\0", 512)
    local function put(off, s)
        h = h:sub(1, off - 1) .. s .. h:sub(off + #s)
    end
    put(1, name:sub(1, 100))
    put(101, "0000644\0")
    put(109, "0000000\0")
    put(117, "0000000\0")
    put(125, string.format("%011o\0", size))
    put(137, "00000000000\0")
    put(149, "        ")
    put(157, typeflag or "0")
    if linkname then
        put(158, linkname:sub(1, 100))
    end
    put(258, "ustar\0")
    put(264, "00")
    local sum = 0
    for i = 1, 512 do sum = sum + h:byte(i) end
    put(149, string.format("%06o\0 ", sum))
    return h
end

local function tar_entry(name, body, typeflag, linkname)
    local pad = (512 - (#body % 512)) % 512
    return tar_header(name, #body, typeflag, linkname) .. body .. string.rep("\0", pad)
end

local function tar_pax_entry(full_path, body)
    local rec = string.format("path=%s\n", full_path)
    local len = #rec + 2
    while true do
        local line = string.format("%d %s", len, rec)
        if #line == len then
            rec = line
            break
        end
        len = #line
    end
    return tar_entry("PaxHeaders.0/x", rec, "x") .. tar_entry("short", body, "0")
end

describe("k8s.kubectl 与 k8s.crane", function()
    local root

    before_each(function()
        root = os.tmpname()
        os.remove(root)
        assert(lfs.mkdir(root))
    end)

    after_each(function()
        rm_rf(root)
    end)

    it("k8s.names 统一生成稳定 12 位应用哈希、资源名与标签", function()
        local hash = names.app_hash("abc")
        assert.are.equal("ba7816bf8f01", hash)
        assert.are.equal("app-" .. hash, names.app_name("abc"))
        assert.are.equal("app-" .. hash .. "-env-0123456789", names.env_secret_name("abc", "0123456789"))
        assert.has_error(function() names.env_secret_name("abc", "INVALID") end)
        assert.are.equal("vol-" .. hash, names.pvc_name("abc"))
        assert.are.equal("sb-" .. hash .. "-workspace", names.sandbox_policy_name("abc", "workspace"))
        assert.are.equal("sb-" .. hash .. "-11223344-fedcba", names.sandbox_pod_name("abc", "112233445566", "fedcba"))
        assert.are.equal("app-" .. hash .. ".demo-apps.svc", names.app_host("abc", "demo-apps"))
        local labels = names.base_labels("skynet-demo", "abc", "sandbox", { extra = "v" })
        assert.are.equal("skynet-demo", labels["skynet.io/project"])
        assert.are.equal("abc", labels["skynet.io/app"])
        assert.are.equal(hash, labels["skynet.io/app-hash"])
        assert.are.equal("sandbox", labels["skynet.io/role"])
        assert.are.equal("v", labels.extra)
    end)

    it("kubectl.apply 通过 0600 临时文件调用 server-side apply 并在返回后自动删除临时文件", function()
        local fake_bin = root .. "/fake-kubectl"
        local args_log = root .. "/args.txt"
        write_executable(fake_bin, "#!/bin/sh\n" ..
            "printf '%s\\n' \"$@\" > " .. args_log .. "\n" ..
            "while [ $# -gt 0 ]; do if [ \"$1\" = -f ]; then f=\"$2\"; break; fi; shift; done\n" ..
            "stat -c '%a' \"$f\"\n" ..
            "cat \"$f\"\n")

        local ok, stdout, stderr, code = kubectl.apply("demo-apps", '{"kind":"Service"}', { bin = fake_bin })
        assert.is_true(ok, stderr)
        assert.are.equal(0, code)
        assert.matches("^600\n", stdout)
        assert.matches('{"kind":"Service"}', stdout, 1, true)

        local logged = assert(io.open(args_log, "rb")):read("a")
        assert.matches("--server-side", logged, 1, true)
        assert.matches("--force-conflicts", logged, 1, true)
        assert.matches("\n-n\ndemo-apps\n", logged, 1, true)
        local temp_file = logged:match("\n%-f\n([^\n]+)")
        assert.is_truthy(temp_file)
        assert.is_nil(lfs.attributes(temp_file))

        -- create 同样以 0600 临时文件传递清单并在退出后删除
        local ok_op, out_op, err_op, code_op = kubectl.create("demo-apps", '{"kind":"Secret"}', { bin = fake_bin })
        assert.is_true(ok_op, err_op)
        assert.are.equal(0, code_op)
        assert.matches("^600\n", out_op)
        assert.matches('{"kind":"Secret"}', out_op, 1, true)
        local op_log = assert(io.open(args_log, "rb")):read("a")
        assert.matches("^create\n%-n\ndemo%-apps\n%-f\n", op_log)
        local op_tmp = op_log:match("\n%-f\n([^\n]+)")
        assert.is_truthy(op_tmp)
        assert.is_nil(lfs.attributes(op_tmp))

        -- delete 支持 wait=true 与 timeout 参数
        local fake_del = root .. "/fake-kubectl-del"
        write_executable(fake_del, "#!/bin/sh\nprintf '%s\\n' \"$@\" > " .. args_log .. "\n")
        local ok_del, err_del = kubectl.delete("demo-apps", "deployment,service,secret,networkpolicy,pvc", nil, {
            bin = fake_del,
            selector = "skynet.io/app-hash=" .. names.app_hash("abc"),
            wait = true,
            timeout = "90s",
        })
        assert.is_true(ok_del, err_del)
        local del_log = assert(io.open(args_log, "rb")):read("a")
        assert.matches("delete\ndeployment,service,secret,networkpolicy,pvc\n", del_log, 1, true)
        assert.matches("--ignore-not-found=true", del_log, 1, true)
        assert.matches("--wait=true", del_log, 1, true)
        assert.matches("--timeout=90s", del_log, 1, true)
    end)

    it("kubectl.run 超时能主动终止子进程并返回退出码 124", function()
        local fake_bin = root .. "/slow-kubectl"
        write_executable(fake_bin, "#!/bin/sh\nsleep 10\n")
        local ok, _, stderr, code = kubectl.run({ "get", "pods" }, { bin = fake_bin, timeout_ms = 120 })
        assert.is_false(ok)
        assert.are.equal(124, code)
        assert.matches("timeout", stderr)
    end)

    it("crane.normalize_repo 与 crane.digest 正确保留带端口的私仓并拼装 @sha256 锁定引用", function()
        assert.are.equal("registry.skynet-registry.svc:15000/agent",
            crane.normalize_repo("registry.skynet-registry.svc:15000/agent:local"))
        assert.are.equal("registry.skynet-registry.svc:15000/agent",
            crane.normalize_repo("registry.skynet-registry.svc:15000/agent@sha256:" .. string.rep("a", 64)))
        assert.are.equal("ghcr.io/org/demo", crane.normalize_repo("ghcr.io/org/demo"))

        local digest = "sha256:" .. string.rep("b", 64)
        local fake_crane = root .. "/fake-crane"
        write_executable(fake_crane, "#!/bin/sh\n" ..
            "test \"$1\" = digest && test \"$2\" = --platform && test \"$3\" = linux/arm64 && test \"$4\" = --insecure\n" ..
            "printf '%s\\n' '" .. digest .. "'\n")
        local pinned, got = crane.digest("registry.skynet-registry.svc:15000/agent:v1", {
            bin = fake_crane,
            platform = "linux/arm64",
            insecure = true,
        })
        assert.are.equal(digest, got)
        assert.are.equal("registry.skynet-registry.svc:15000/agent@" .. digest, pinned)
    end)

    it("crane.export_paths 仅流式落盘 deploy.json 与 client/，跳过无关大文件并拒绝符号链接", function()
        local tar_path = root .. "/image.tar"
        local long_client_path = "opt/skynet/client/assets/" .. string.rep("x", 90) .. "/bundle.js"
        local tar_data = table.concat({
            tar_entry("bin", "", "2", "usr/bin"),
            tar_entry("usr/bin/huge-ignored", string.rep("Z", 128 * 1024), "0"),
            tar_entry("./opt/skynet/deploy.json", '{"memory_mib":512}', "0"),
            tar_entry("opt/skynet/client/manifest.json", '{"id":"demo"}', "0"),
            tar_pax_entry(long_client_path, "console.log('ok');"),
            string.rep("\0", 1024),
        })
        do
            local f <close> = assert(io.open(tar_path, "wb"))
            assert(f:write(tar_data))
        end
        local fake_crane = root .. "/fake-crane"
        write_executable(fake_crane, "#!/bin/sh\ncat " .. tar_path .. "\n")

        local out_dir = root .. "/out"
        local pinned = "registry.local:15000/demo@sha256:" .. string.rep("c", 64)
        local stats = crane.export_paths(pinned, out_dir, { bin = fake_crane })
        assert.are.equal(out_dir .. "/deploy.json", stats.deploy_json)
        assert.are.equal(out_dir .. "/client", stats.client_dir)
        assert.are.equal(3, stats.files)
        assert.is_nil(lfs.attributes(out_dir .. "/usr"))
        assert.are.equal('{"memory_mib":512}', assert(io.open(out_dir .. "/deploy.json", "rb")):read("a"))
        assert.are.equal("console.log('ok');",
            assert(io.open(out_dir .. "/client/assets/" .. string.rep("x", 90) .. "/bundle.js", "rb")):read("a"))

        -- 符号链接位于白名单路径内必须直接拒绝。
        local bad_tar = root .. "/bad.tar"
        do
            local f <close> = assert(io.open(bad_tar, "wb"))
            assert(f:write(tar_entry("opt/skynet/client/link.js", "", "2", "/etc/passwd") .. string.rep("\0", 1024)))
        end
        write_executable(fake_crane, "#!/bin/sh\ncat " .. bad_tar .. "\n")
        assert.error_matches(function()
            crane.export_paths(pinned, root .. "/out-bad", { bin = fake_crane })
        end, "仅允许普通文件")

        -- crane 失败且 stdout 为空时应准确透出退出码与 stderr。
        write_executable(fake_crane, "#!/bin/sh\nprintf 'registry denied' >&2\nexit 1\n")
        assert.error_matches(function()
            crane.export_paths(pinned, root .. "/out-fail", { bin = fake_crane })
        end, "registry denied")
    end)
end)
