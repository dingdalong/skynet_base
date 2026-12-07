local Frame = require("network.frame")
local Fragments = require("network.fragments")

describe("network.fragments 固定上限薄分片层", function()
    it("从共享 common/proto/wire.json 按需加载并缓存一致的传输上限", function()
        local limits = Frame.limits()
        assert.are.equal(262144, limits.max_frame_bytes)
        assert.are.equal(196608, limits.fragment_chunk_bytes)
        assert.are.equal(4194304, limits.max_message_bytes)
        assert.are.equal(limits, Frame.limits())
    end)

    it("不超过 192 KiB 的消息零开销原样直发并原样接收", function()
        local limits = Frame.limits()
        local payload = Frame.pack(Frame.request, 1, "agent", string.rep("a", limits.fragment_chunk_bytes - 11))
        assert.are.equal(limits.fragment_chunk_bytes, #payload)
        local sent = {}
        local count = Fragments.write(payload, function(frame)
            sent[#sent + 1] = frame
        end)
        assert.are.equal(1, count)
        assert.are.equal(payload, sent[1])

        local state = {}
        local packet, err_kind = Fragments.receive(state, sent[1])
        assert.is_nil(err_kind)
        assert.are.equal(payload, packet)
        assert.is_nil(state.total)
    end)

    it("超过 192 KiB 的消息按 9 字节头顺序分片并在末片完整重组", function()
        local limits = Frame.limits()
        local payload = Frame.pack(Frame.response, 7, "agent", string.rep("x", 512 * 1024))
        local sent = {}
        local count = Fragments.write(payload, function(frame)
            sent[#sent + 1] = frame
        end)
        assert.are.equal(3, count)
        for index, frame in ipairs(sent) do
            assert.is_true(#frame <= limits.max_frame_bytes)
            assert.are.equal(Frame.fragment, frame:byte(1))
            local _, total, offset = string.unpack(">BI4I4", frame)
            assert.are.equal(#payload, total)
            assert.are.equal((index - 1) * limits.fragment_chunk_bytes, offset)
        end

        local state = {}
        assert.is_nil(Fragments.receive(state, sent[1]))
        assert.is_nil(Fragments.receive(state, sent[2]))
        local packet, err_kind = Fragments.receive(state, sent[3])
        assert.is_nil(err_kind)
        assert.are.equal(payload, packet)
        assert.is_nil(state.total)
    end)

    it("支持精确 4 MiB 整包并拒绝超限消息", function()
        local limits = Frame.limits()
        local exact = Frame.pack(Frame.response, 2, "agent", string.rep("z", limits.max_message_bytes - 11))
        assert.are.equal(limits.max_message_bytes, #exact)
        local state = {}
        local received
        local chunks = Fragments.write(exact, function(frame)
            assert.is_true(#frame <= limits.max_frame_bytes)
            local packet, err_kind = Fragments.receive(state, frame)
            assert.is_nil(err_kind)
            if packet then received = packet end
        end)
        assert.are.equal(22, chunks)
        assert.are.equal(exact, received)

        assert.has_error(function()
            Fragments.write(exact .. "!", function() end)
        end)
    end)

    it("拒绝超限单帧、总长超限、小包分片、乱序、非末片过短和穿插非分片帧", function()
        local limits = Frame.limits()
        -- 1. 单帧超过 max_frame_bytes
        local _, kind = Fragments.receive({}, string.rep("a", limits.max_frame_bytes + 1))
        assert.are.equal("size", kind)

        -- 2. 分片声明 total > max_message_bytes
        local over_total = string.pack(">BI4I4", Frame.fragment, limits.max_message_bytes + 1, 0)
            .. string.rep("a", limits.fragment_chunk_bytes)
        _, kind = Fragments.receive({}, over_total)
        assert.are.equal("size", kind)

        -- 3. 小消息不允许分片（total <= 192 KiB）
        local tiny = string.pack(">BI4I4", Frame.fragment, 1024, 0) .. string.rep("a", 1024)
        _, kind = Fragments.receive({}, tiny)
        assert.are.equal("protocol", kind)

        -- 4. 非末片小于 fragment_chunk_bytes（防 1 字节碎片泛洪）
        local tiny_chunk = string.pack(">BI4I4", Frame.fragment, limits.fragment_chunk_bytes + 100, 0) .. "abc"
        _, kind = Fragments.receive({}, tiny_chunk)
        assert.are.equal("protocol", kind)

        -- 5. 首片 offset 不为 0
        local bad_offset = string.pack(">BI4I4", Frame.fragment, limits.fragment_chunk_bytes + 10, 1) .. "0123456789"
        _, kind = Fragments.receive({}, bad_offset)
        assert.are.equal("protocol", kind)

        -- 6. 分片未完成时穿插普通帧或总长/偏移突变
        local total = limits.fragment_chunk_bytes + 32
        local first = string.pack(">BI4I4", Frame.fragment, total, 0) .. string.rep("a", limits.fragment_chunk_bytes)
        local state = {}
        assert.is_nil(Fragments.receive(state, first))
        _, kind = Fragments.receive(state, Frame.pack(Frame.request, 1, "agent", "hi"))
        assert.are.equal("protocol", kind)

        local state2 = {}
        assert.is_nil(Fragments.receive(state2, first))
        local wrong_total = string.pack(">BI4I4", Frame.fragment, total + 1, limits.fragment_chunk_bytes)
            .. string.rep("b", 33)
        _, kind = Fragments.receive(state2, wrong_total)
        assert.are.equal("protocol", kind)

        local state3 = {}
        assert.is_nil(Fragments.receive(state3, first))
        local wrong_offset = string.pack(">BI4I4", Frame.fragment, total, limits.fragment_chunk_bytes - 1)
            .. string.rep("b", 33)
        _, kind = Fragments.receive(state3, wrong_offset)
        assert.are.equal("protocol", kind)
    end)
end)
