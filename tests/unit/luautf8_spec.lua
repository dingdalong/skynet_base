local lutf8 = require("lua-utf8")

describe("lua-utf8 原生扩展", function()
    it("支持中英文长度、显示宽度、安全截断、大小写折叠与合法性校验", function()
        local name = "龙骑士AB12"
        assert.are.equal(7, lutf8.len(name))
        -- 3 个汉字各占宽 2 + 4 个 ASCII 各占宽 1 = 10
        assert.are.equal(10, lutf8.width(name))
        assert.are.equal("龙骑士", lutf8.sub(name, 1, 3))
        assert.are.equal("AB12", lutf8.sub(name, 4))

        assert.are.equal("hello мир", lutf8.lower("HeLLo МИР"))
        assert.are.equal("HELLO МИР", lutf8.upper("HeLLo мир"))
        assert.are.equal(lutf8.fold("ÄÖÜПривет"), lutf8.fold("äöüПРИВЕТ"))
        assert.are.equal(0, lutf8.ncasecmp("Привет", "ПРИВЕТ"))

        assert.is_true(lutf8.isvalid(name))
        assert.is_false(lutf8.isvalid("\xff\xfe"))

        local replaced, n = lutf8.gsub("你好，世界！", "世界", "玩家")
        assert.are.equal("你好，玩家！", replaced)
        assert.are.equal(1, n)
    end)
end)
