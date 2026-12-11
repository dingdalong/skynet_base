local class = require("class")

local METRIC_NAME_PATTERN = "^[A-Za-z_:][A-Za-z0-9_:]*$"
local LABEL_NAME_PATTERN = "^[A-Za-z_][A-Za-z0-9_]*$"

local LABEL_ESCAPE_MAP = {
    ["\\"] = "\\\\",
    ['"'] = '\\"',
    ["\n"] = "\\n",
}

local HELP_ESCAPE_MAP = {
    ["\\"] = "\\\\",
    ["\n"] = "\\n",
}

---@class helper.MetricSample
---@field labels table<string, string>
---@field value number

---@class helper.MetricFamily
---@field name string
---@field type "counter"|"gauge"
---@field help string
---@field samples helper.MetricSample[]

---@class helper.InternalMetricSample
---@field labels table<string, string>
---@field sorted_keys string[]
---@field value number

---@class helper.InternalMetricFamily
---@field name string
---@field type "counter"|"gauge"
---@field help string
---@field samples table<string, helper.InternalMetricSample>

---@class helper.Metrics
---@field default_labels table<string, string>
---@field families table<string, helper.InternalMetricFamily>
---@overload fun(default_labels?: table<string, string|number|boolean>): helper.Metrics
local Metrics = class()

---@param value any
---@return boolean
local function is_finite_number(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

---@param name any
local function assert_metric_name(name)
    assert(
        type(name) == "string" and name:match(METRIC_NAME_PATTERN) ~= nil,
        string.format("无效的指标名: %s", tostring(name))
    )
end

---@param kind any
local function assert_metric_kind(kind)
    assert(
        kind == "counter" or kind == "gauge",
        string.format("无效的指标类型: %s", tostring(kind))
    )
end

---@param key any
local function assert_label_name(key)
    assert(
        type(key) == "string" and key:match(LABEL_NAME_PATTERN) ~= nil,
        string.format("无效的标签名: %s", tostring(key))
    )
end

---@param value any
---@return string
local function normalize_label_value(value)
    local value_type = type(value)
    if value_type == "string" then
        return value
    end
    if value_type == "number" or value_type == "boolean" then
        return tostring(value)
    end
    error(string.format("标签值必须是字符串、数字或布尔，当前类型=%s", value_type), 2)
end

---@param labels table<string, string|number|boolean>?
---@return table<string, string>
local function copy_validated_labels(labels)
    local result = {}
    if labels == nil then
        return result
    end
    assert(type(labels) == "table", "labels 必须是 table 或 nil")
    for key, value in pairs(labels) do
        assert_label_name(key)
        result[key] = normalize_label_value(value)
    end
    return result
end

---@param base table<string, string>
---@param extra table<string, string|number|boolean>?
---@return table<string, string> merged
---@return string[] sorted_keys
---@return string sample_key
local function merge_and_key_labels(base, extra)
    local merged = {}
    for key, value in pairs(base) do
        merged[key] = value
    end
    if extra ~= nil then
        assert(type(extra) == "table", "labels 必须是 table 或 nil")
        for key, value in pairs(extra) do
            assert_label_name(key)
            merged[key] = normalize_label_value(value)
        end
    end

    local keys = {}
    for key in pairs(merged) do
        keys[#keys + 1] = key
    end
    table.sort(keys)

    if #keys == 0 then
        return merged, keys, ""
    end

    -- 采用长度前缀编码，避免标签值含逗号/等号/换行时产生键冲突。
    local parts = {}
    for i = 1, #keys do
        local k = keys[i]
        local v = merged[k]
        parts[i] = string.format("%d:%s=%d:%s;", #k, k, #v, v)
    end
    return merged, keys, table.concat(parts)
end

---@param a helper.InternalMetricSample
---@param b helper.InternalMetricSample
---@return boolean
local function compare_samples(a, b)
    local ka, kb = a.sorted_keys, b.sorted_keys
    local na, nb = #ka, #kb
    local limit = na < nb and na or nb
    for i = 1, limit do
        if ka[i] ~= kb[i] then
            return ka[i] < kb[i]
        end
        local va, vb = a.labels[ka[i]], b.labels[kb[i]]
        if va ~= vb then
            return va < vb
        end
    end
    return na < nb
end

---@param families_map table<string, helper.InternalMetricFamily>
---@return helper.MetricFamily[]
local function export_families_map(families_map)
    local names = {}
    for name in pairs(families_map) do
        names[#names + 1] = name
    end
    table.sort(names)

    local result = {}
    for i = 1, #names do
        local family = families_map[names[i]]
        local internal_samples = {}
        for _, sample in pairs(family.samples) do
            internal_samples[#internal_samples + 1] = sample
        end
        table.sort(internal_samples, compare_samples)

        local exported_samples = {}
        for j = 1, #internal_samples do
            local sample = internal_samples[j]
            exported_samples[j] = {
                labels = table.copy(sample.labels),
                value = sample.value,
            }
        end

        result[i] = {
            name = family.name,
            type = family.type,
            help = family.help,
            samples = exported_samples,
        }
    end
    return result
end

---@param value number
---@return string
local function format_value(value)
    if value ~= value then
        return "NaN"
    end
    if value == math.huge then
        return "+Inf"
    end
    if value == -math.huge then
        return "-Inf"
    end
    if value == 0 then
        return "0"
    end
    local as_int = math.tointeger(value)
    if as_int ~= nil then
        return tostring(as_int)
    end
    return tostring(value)
end

---@param value string
---@return string
local function escape_label_value(value)
    return (value:gsub('[\\"\n]', LABEL_ESCAPE_MAP))
end

---@param help string
---@return string
local function escape_help(help)
    return (help:gsub("[\\\n]", HELP_ESCAPE_MAP))
end

---@param cls any
---@param default_labels table<string, string|number|boolean>?
---@return helper.Metrics
local function create_instance(cls, default_labels)
    local instance = setmetatable({}, cls)
    instance:ctor(default_labels)
    return instance
end

---@return any
local function current_class()
    local loaded = package.loaded["helper.metrics"]
    if type(loaded) == "table" then
        return loaded
    end
    return Metrics
end

---兼容 `Metrics:new(default_labels)` 与 `Metrics.new(default_labels)` 两种构造写法。
---@overload fun(default_labels?: table<string, string|number|boolean>): helper.Metrics
---@param first helper.Metrics
---@param second table<string, string|number|boolean>?
---@return helper.Metrics
function Metrics.new(first, second)
    local cls = current_class()
    if first == cls or first == Metrics then
        return create_instance(cls, second)
    end
    if type(first) == "table" and rawget(first, "__index") == first and type(rawget(first, "ctor")) == "function" then
        return create_instance(first, second)
    end
    return create_instance(cls, first)
end

---@param target any
---@param mt table
local function attach_metatable(target, mt)
    setmetatable(target, mt)
end

attach_metatable(Metrics, {
    __call = function(cls, default_labels)
        return create_instance(cls, default_labels)
    end,
})

---@param default_labels table<string, string|number|boolean>?
function Metrics:ctor(default_labels)
    self.default_labels = copy_validated_labels(default_labels)
    self.families = {}
end

---@param name string
---@param kind "counter"|"gauge"
---@param help string?
---@return helper.InternalMetricFamily
function Metrics:_ensure_family(name, kind, help)
    assert_metric_name(name)
    assert_metric_kind(kind)
    assert(help == nil or type(help) == "string", "help 必须是字符串或 nil")

    local family = self.families[name]
    if family then
        assert(
            family.type == kind,
            string.format("指标类型冲突 name=%s existing=%s got=%s", name, family.type, kind)
        )
        if family.help == "" and help and help ~= "" then
            family.help = help
        end
        return family
    end

    family = {
        name = name,
        type = kind,
        help = help or "",
        samples = {},
    }
    self.families[name] = family
    return family
end

---@param name string
---@param kind "counter"|"gauge"
---@param help string?
---@return helper.Metrics
function Metrics:define(name, kind, help)
    self:_ensure_family(name, kind, help)
    return self
end

---@param name string
---@param labels table<string, string|number|boolean>?
---@param delta number? 默认 1，须为非负有限数字
---@param help string?
---@return number
function Metrics:inc(name, labels, delta, help)
    if delta == nil then
        delta = 1
    end
    assert(is_finite_number(delta) and delta >= 0, "counter 增量必须是非负有限数字")
    local family = self:_ensure_family(name, "counter", help)
    local merged, sorted_keys, sample_key = merge_and_key_labels(self.default_labels, labels)
    local sample = family.samples[sample_key]
    if sample then
        sample.value = sample.value + delta
    else
        sample = {
            labels = merged,
            sorted_keys = sorted_keys,
            value = delta,
        }
        family.samples[sample_key] = sample
    end
    return sample.value
end

---@param name string
---@param labels table<string, string|number|boolean>?
---@param value number
---@param help string?
---@return number
function Metrics:set(name, labels, value, help)
    assert(type(value) == "number", "gauge 值必须是数字")
    local family = self:_ensure_family(name, "gauge", help)
    local merged, sorted_keys, sample_key = merge_and_key_labels(self.default_labels, labels)
    local sample = family.samples[sample_key]
    if sample then
        sample.value = value
    else
        sample = {
            labels = merged,
            sorted_keys = sorted_keys,
            value = value,
        }
        family.samples[sample_key] = sample
    end
    return sample.value
end

---导出可供 RPC 序列化的纯表指标族数组（按指标名与标签确定性排序）。
---@return helper.MetricFamily[]
function Metrics:export()
    return export_families_map(self.families)
end

---合并多份导出指标族列表（支持传入 `Metrics` 实例或 `export()` 数组）。
---同名指标校验类型一致、保留首个非空 help；同标签 counter 求和、gauge 取最新值。
---@param exports_list (helper.MetricFamily[]|helper.Metrics)[]
---@return helper.MetricFamily[]
function Metrics.merge(exports_list)
    assert(type(exports_list) == "table", "exports_list 必须是数组")
    ---@type table<string, helper.InternalMetricFamily>
    local merged_families = {}
    local empty_base = {}

    local cls = current_class()
    for _, item in ipairs(exports_list) do
        local list = item
        if
            getmetatable(item) == cls
            or getmetatable(item) == Metrics
            or (type(item) == "table" and type(item.export) == "function")
        then
            list = item:export()
        end
        assert(type(list) == "table", "exports_list 中的每一项必须是指标族数组或 Metrics 实例")

        for _, family in ipairs(list) do
            assert(type(family) == "table", "指标族必须是 table")
            assert_metric_name(family.name)
            assert_metric_kind(family.type)
            assert(family.help == nil or type(family.help) == "string", "help 必须是字符串或 nil")
            assert(family.samples == nil or type(family.samples) == "table", "samples 必须是 table 或 nil")

            local dest = merged_families[family.name]
            if dest then
                assert(
                    dest.type == family.type,
                    string.format("合并指标类型冲突 name=%s existing=%s got=%s", family.name, dest.type, family.type)
                )
                if dest.help == "" and family.help and family.help ~= "" then
                    dest.help = family.help
                end
            else
                dest = {
                    name = family.name,
                    type = family.type,
                    help = family.help or "",
                    samples = {},
                }
                merged_families[family.name] = dest
            end

            if family.samples then
                for _, sample in ipairs(family.samples) do
                    assert(type(sample) == "table", "sample 必须是 table")
                    assert(type(sample.value) == "number", "sample.value 必须是数字")
                    local labels, sorted_keys, sample_key = merge_and_key_labels(empty_base, sample.labels)
                    local existing = dest.samples[sample_key]
                    if existing then
                        if dest.type == "counter" then
                            existing.value = existing.value + sample.value
                        else
                            existing.value = sample.value
                        end
                    else
                        dest.samples[sample_key] = {
                            labels = labels,
                            sorted_keys = sorted_keys,
                            value = sample.value,
                        }
                    end
                end
            end
        end
    end

    return export_families_map(merged_families)
end

---将指标族数组渲染为 Prometheus 文本暴露格式（每族仅输出一次 `# HELP`/`# TYPE`）。
---@param families helper.MetricFamily[]|helper.Metrics
---@return string
function Metrics.render(families)
    assert(type(families) == "table", "families 必须是 table")
    local normalized = current_class().merge({ families })
    if #normalized == 0 then
        return ""
    end

    local lines = {}
    for _, family in ipairs(normalized) do
        if family.help ~= "" then
            lines[#lines + 1] = string.format("# HELP %s %s", family.name, escape_help(family.help))
        end
        lines[#lines + 1] = string.format("# TYPE %s %s", family.name, family.type)

        for _, sample in ipairs(family.samples) do
            local label_keys = {}
            for key in pairs(sample.labels) do
                label_keys[#label_keys + 1] = key
            end
            table.sort(label_keys)

            local value_text = format_value(sample.value)
            if #label_keys == 0 then
                lines[#lines + 1] = string.format("%s %s", family.name, value_text)
            else
                local label_parts = {}
                for i = 1, #label_keys do
                    local k = label_keys[i]
                    label_parts[i] = string.format('%s="%s"', k, escape_label_value(sample.labels[k]))
                end
                lines[#lines + 1] = string.format(
                    "%s{%s} %s",
                    family.name,
                    table.concat(label_parts, ","),
                    value_text
                )
            end
        end
    end

    return table.concat(lines, "\n") .. "\n"
end

return Metrics
