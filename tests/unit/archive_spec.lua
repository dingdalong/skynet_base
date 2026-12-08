local agent_archive = require("agent_archive")
local lfs = require("lfs")
local process_runner = require("helper.process_runner")
local unistd = require("posix.unistd")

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

local function tar_entry(name, body, typeflag, linkname)
    local h = string.rep("\0", 512)
    local function put(off, s)
        h = h:sub(1, off - 1) .. s .. h:sub(off + #s)
    end
    put(1, name:sub(1, 100))
    put(101, "0000644\0")
    put(109, "0000000\0")
    put(117, "0000000\0")
    put(125, string.format("%011o\0", #body))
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
    local pad = (512 - (#body % 512)) % 512
    return h .. body .. string.rep("\0", pad)
end

describe("agent_archive", function()
    local root

    before_each(function()
        root = os.tmpname()
        os.remove(root)
        assert(lfs.mkdir(root))
    end)

    after_each(function()
        rm_rf(root)
    end)

    it("open_file 区分普通文件、目录与符号链接并支持 read/skip", function()
        local tar_path = root .. "/sample.tar"
        local payload = table.concat({
            tar_entry("dir/", "", "5"),
            tar_entry("dir/skip.bin", string.rep("X", 2048), "0"),
            tar_entry("dir/link", "", "2", "target"),
            tar_entry("dir/hello.txt", "hello world", "0"),
            string.rep("\0", 1024),
        })
        do
            local f <close> = assert(io.open(tar_path, "wb"))
            assert(f:write(payload))
        end

        local seen = {}
        do
            local reader <close> = agent_archive.open_file(tar_path)
            while true do
                local path, kind, size = reader:next()
                if not path then break end
                if path == "dir/hello.txt" then
                    seen[path] = { kind = kind, size = size, data = reader:read(size) }
                else
                    seen[path] = { kind = kind, size = size }
                    reader:skip()
                end
            end
        end

        assert.are.equal("dir", seen["dir/"].kind)
        assert.are.equal("file", seen["dir/skip.bin"].kind)
        assert.are.equal("other", seen["dir/link"].kind)
        assert.are.equal("file", seen["dir/hello.txt"].kind)
        assert.are.equal("hello world", seen["dir/hello.txt"].data)
    end)

    it("open_fd 支持空流并保留 stderr，且在超时后报错", function()
        local child = process_runner.spawn("/bin/sh", { "-c", "printf 'boom-err' >&2; exit 2" })
        local out_fd, err_fd = child:fds()
        local err_text = ""
        do
            local reader <close> = agent_archive.open_fd(out_fd, err_fd, 5000)
            assert.is_nil(reader:next())
            err_text = reader:stderr()
        end
        local status, full_err, timed_out = process_runner.finish_stream(
            child, out_fd, err_fd, process_runner.monotonic_ms() + 5000, err_text
        )
        assert.is_false(timed_out)
        assert.are.equal(2, status)
        assert.matches("boom-err", full_err, 1, true)

        local slow = process_runner.spawn("/bin/sh", { "-c", "sleep 5" })
        local s_out, s_err = slow:fds()
        local guard <close> = setmetatable({}, {
            __close = function()
                if s_out and s_out >= 0 then pcall(unistd.close, s_out) end
                if s_err and s_err >= 0 then pcall(unistd.close, s_err) end
                pcall(slow.terminate, slow)
                pcall(slow.close, slow)
            end,
        })
        assert.error_matches(function()
            local reader <close> = agent_archive.open_fd(s_out, s_err, 100)
            reader:next()
        end, "超时")
    end)
end)
