local Scope = require("testkit.modules")
local TokenBucket = require("helper.token_bucket")

describe("helper.token_bucket", function()
    it("校验构造参数与 cost 参数边界", function()
        assert.has_error(function() TokenBucket:new(0, 1) end)
        assert.has_error(function() TokenBucket:new(-5, 1) end)
        assert.has_error(function() TokenBucket:new(0 / 0, 1) end)
        assert.has_error(function() TokenBucket:new(math.huge, 1) end)
        assert.has_error(function() TokenBucket:new(10, -0.1) end)
        assert.has_error(function() TokenBucket:new(10, 0 / 0) end)
        assert.has_error(function() TokenBucket:new(10, math.huge) end)
        assert.has_error(function() TokenBucket:new(10, 1, "bad") end)

        local tb = TokenBucket:new(5, 1, function() return 0 end)
        assert.has_error(function() tb:allow(0) end)
        assert.has_error(function() tb:allow(-1) end)
        assert.has_error(function() tb:allow(0 / 0) end)
        assert.has_error(function() tb:allow(math.huge) end)
        assert.has_error(function() tb:allow(1, 0 / 0) end)
    end)

    it("按速率补充令牌、不超过容量且支持自定义 cost 与浮点消耗", function()
        local clock = 100
        local tb = TokenBucket:new(5, 2, function() return clock end)

        assert.are.equal(5, tb:tokens())
        assert.is_true(tb:allow(3))
        assert.are.equal(2, tb:tokens())
        assert.is_false(tb:allow(3))
        assert.are.equal(2, tb:tokens())

        -- 经过 0.5 秒补充 1 个令牌
        clock = 100.5
        assert.are.equal(3, tb:tokens())
        assert.is_true(tb:allow(2.5))
        assert.are.equal(0.5, tb:tokens())

        -- 经过 10 秒补充但不超过容量 5
        clock = 110.5
        assert.are.equal(5, tb:tokens())

        -- cost 大于容量时恒返回 false 且不消耗令牌
        assert.is_false(tb:allow(6))
        assert.are.equal(5, tb:tokens())
    end)

    it("rate 为 0 时不自动补充，reset 可恢复满容量", function()
        local clock = 0
        local tb = TokenBucket:new(2, 0, function() return clock end)

        assert.is_true(tb:allow())
        assert.is_true(tb:allow())
        assert.is_false(tb:allow())

        clock = 1000
        assert.are.equal(0, tb:tokens())
        assert.is_false(tb:allow())

        tb:reset()
        assert.are.equal(2, tb:tokens())
        assert.is_true(tb:allow(2))
        assert.are.equal(0, tb:tokens())

        tb:reset(2000)
        assert.are.equal(2, tb:tokens(2000))
    end)

    it("时间回退时将 dt 钳制为 0 且不倒退基准时间", function()
        local tb = TokenBucket:new(10, 5)
        assert.is_true(tb:allow(8, 50))
        assert.are.equal(2, tb:tokens(50))

        -- 传入更早的 now，令牌不得减少也不得因后续回到 50 而多补
        assert.are.equal(2, tb:tokens(40))
        assert.is_false(tb:allow(3, 45))
        assert.are.equal(2, tb:tokens(50))

        -- 真正推进到 51 秒才补充 5 个
        assert.are.equal(7, tb:tokens(51))
    end)

    it("未传 now_fn 时默认使用 skynet.now() / 100 单调时钟", function()
        local ticks = 1000
        local scope = Scope.new({
            skynet = {
                now = function() return ticks end,
            },
        })
        finally(function() scope:restore() end)

        local tb = TokenBucket:new(4, 2)
        assert.is_true(tb:allow(4))
        assert.is_false(tb:allow(1))

        ticks = 1050 -- +0.5 秒 -> +1 令牌
        assert.are.equal(1, tb:tokens())
        assert.is_true(tb:allow(1))
        assert.is_false(tb:allow(1))

        ticks = 1200 -- +1.5 秒 -> +3 令牌
        assert.are.equal(3, tb:tokens())
    end)
end)
