local Frame = require("network.frame")

---固定上限、无协商的 WebSocket 薄分片层：
---<= fragment_chunk_bytes（192 KiB）零开销原样直发；
---> fragment_chunk_bytes 按 9 字节头（marker=5 | total_len:u32 | offset:u32）顺序切分，整包上限 4 MiB。
local Fragments = {
    header_bytes = 9,
}

---@param packet string
---@param send_fn fun(frame: string)
---@return integer chunks
function Fragments.write(packet, send_fn)
    local limits = Frame.limits()
    assert(type(packet) == "string" and #packet > 0 and #packet <= limits.max_message_bytes, "业务消息长度超出限制")
    local total = #packet
    local chunk_size = limits.fragment_chunk_bytes
    if total <= chunk_size then
        send_fn(packet)
        return 1
    end
    local offset = 0
    local count = 0
    while offset < total do
        local chunk = packet:sub(offset + 1, offset + chunk_size)
        send_fn(string.pack(">BI4I4", Frame.fragment, total, offset) .. chunk)
        offset = offset + #chunk
        count = count + 1
    end
    return count
end

---@class network.FragmentState
---@field total integer?
---@field received integer?
---@field parts string[]?

---@param state network.FragmentState
---@param frame string
---@return string? packet 完整公共帧；仍在等待后续分片或出错时返回 nil
---@return ("size"|"protocol")? err_kind
---@return string? err_msg
function Fragments.receive(state, frame)
    local limits = Frame.limits()
    if type(frame) ~= "string" or #frame == 0 then
        return nil, "protocol", "空消息帧"
    end
    if #frame > limits.max_frame_bytes then
        return nil, "size", "单帧长度超过上限"
    end
    if frame:byte(1) ~= Frame.fragment then
        if state.total ~= nil then
            return nil, "protocol", "分片传输未完成时收到非分片帧"
        end
        return frame
    end
    if #frame <= Fragments.header_bytes then
        return nil, "protocol", "分片帧头或载荷不完整"
    end
    local _, total, offset = string.unpack(">BI4I4", frame)
    local chunk = frame:sub(Fragments.header_bytes + 1)
    if total > limits.max_message_bytes then
        return nil, "size", "业务消息超过整包上限"
    end
    if total <= limits.fragment_chunk_bytes then
        return nil, "protocol", "小消息不允许分片"
    end
    if #chunk > limits.fragment_chunk_bytes then
        return nil, "size", "分片载荷超过上限"
    end
    if offset + #chunk > total then
        return nil, "protocol", "分片偏移越界"
    end
    if offset + #chunk < total and #chunk ~= limits.fragment_chunk_bytes then
        return nil, "protocol", "非末片大小无效"
    end
    if state.total == nil then
        if offset ~= 0 then
            return nil, "protocol", "首片偏移必须为 0"
        end
        state.total = total
        state.received = #chunk
        state.parts = { chunk }
        return nil
    end
    if total ~= state.total or offset ~= state.received then
        return nil, "protocol", "分片总长或偏移不连续"
    end
    local parts = state.parts
    parts[#parts + 1] = chunk
    state.received = offset + #chunk
    if state.received == state.total then
        state.total = nil
        state.received = 0
        state.parts = nil
        return table.concat(parts)
    end
    return nil
end

return Fragments
