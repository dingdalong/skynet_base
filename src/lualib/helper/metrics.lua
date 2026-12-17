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

---@class helper.HistogramState
---@field bounds number[]
---@field counts integer[]
---@field count integer
---@field sum number

---@class helper.MetricSample
---@field labels table<string, string>
---@field value number?
---@field bounds number[]?
---@field counts integer[]?
---@field count integer?
---@field sum number?

---@class helper.MetricFamily
---@field name string
---@field type "counter"|"gauge"|"histogram"
---@field help string
---@field samples helper.MetricSample[]

---@class helper.InternalMetricSample
---@field labels table<string, string>
---@field sorted_keys string[]
---@field value number?
---@field bounds number[]?
---@field counts integer[]?
---@field count integer?
---@field sum number?

---@class helper.InternalMetricFamily
---@field name string
---@field type "counter"|"gauge"|"histogram"
---@field help string
---@field bounds number[]?
---@field samples table<string, helper.InternalMetricSample>

---@class helper.Metrics
---@field LATENCY_BUCKETS number[]
---@field default_labels table<string, string>
---@field families table<string, helper.InternalMetricFamily>
---@overload fun(default_labels?: table<string, string|number|boolean>): helper.Metrics
local Metrics = class()

Metrics.LATENCY_BUCKETS = {
    0.001,
    0.0025,
    0.005,
    0.01,
    0.025,
    0.05,
    0.1,
    0.25,
    0.5,
    1,
    2.5,
    5,
    10,
}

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
        kind == "counter" or kind == "gauge" or kind == "histogram",
        string.format("无效的指标类型: %s", tostring(kind))
    )
end

---@param value any
---@return integer?
local function to_non_negative_int(value)
    if not is_finite_number(value) or value < 0 then
        return nil
    end
    return math.tointeger(value)
end

---@param bounds any
---@return number[]
local function validate_and_copy_bounds(bounds)
    assert(type(bounds) == "table", "histogram 桶边界必须是数组")
    local count = #bounds
    assert(count >= 1, "histogram 桶边界不能为空")
    local total_keys = 0
    for key in pairs(bounds) do
        total_keys = total_keys + 1
        assert(
            type(key) == "number" and math.type(key) == "integer" and key >= 1 and key <= count,
            "histogram 桶边界必须是连续数组"
        )
    end
    assert(total_keys == count, "histogram 桶边界必须是连续数组")

    local copied = {}
    local prev
    for i = 1, count do
        local bound = bounds[i]
        assert(is_finite_number(bound), "histogram 桶边界必须是有限数字")
        if prev ~= nil then
            assert(bound > prev, "histogram 桶边界必须严格递增")
        end
        copied[i] = bound
        prev = bound
    end
    return copied
end

---@param a number[]
---@param b number[]
---@return boolean
local function bounds_equal(a, b)
    if #a ~= #b then
        return false
    end
    for i = 1, #a do
        if a[i] ~= b[i] then
            return false
        end
    end
    return true
end

---@param arr number[]|integer[]
---@return number[]|integer[]
local function copy_array(arr)
    local out = {}
    for i = 1, #arr do
        out[i] = arr[i]
    end
    return out
end

---@param state any
---@return number[] bounds
---@return integer[] counts
---@return integer count
---@return number sum
local function validate_and_copy_histogram(state)
    assert(type(state) == "table", "histogram 状态必须是 table")
    local bounds = validate_and_copy_bounds(state.bounds)
    local n = #bounds
    assert(type(state.counts) == "table", "histogram counts 必须是数组")

    local total_keys = 0
    for key in pairs(state.counts) do
        total_keys = total_keys + 1
        assert(
            type(key) == "number" and math.type(key) == "integer" and key >= 1 and key <= n,
            "histogram counts 必须是与 bounds 等长的连续数组"
        )
    end
    assert(total_keys == n, "histogram counts 必须是与 bounds 等长的连续数组")

    local counts = {}
    local bucket_sum = 0
    for i = 1, n do
        local ci = to_non_negative_int(state.counts[i])
        assert(ci ~= nil, "histogram 桶计数必须是非负整数")
        counts[i] = ci
        bucket_sum = bucket_sum + ci
    end

    local total_count = to_non_negative_int(state.count)
    assert(total_count ~= nil and total_count >= bucket_sum, "histogram 总计数必须是不小于桶累计的非负整数")
    assert(is_finite_number(state.sum), "histogram sum 必须是有限数字")
    return bounds, counts, total_count, state.sum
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
            if family.type == "histogram" then
                exported_samples[j] = {
                    labels = table.copy(sample.labels),
                    bounds = copy_array(sample.bounds),
                    counts = copy_array(sample.counts),
                    count = sample.count,
                    sum = sample.sum,
                }
            else
                exported_samples[j] = {
                    labels = table.copy(sample.labels),
                    value = sample.value,
                }
            end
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

---创建热路径直方图纯表状态（默认使用延迟桶 `Metrics.LATENCY_BUCKETS`）。
---@param bounds number[]?
---@return helper.HistogramState
function Metrics.new_histogram(bounds)
    local copied = bounds == nil and copy_array(Metrics.LATENCY_BUCKETS) or validate_and_copy_bounds(bounds)
    local counts = {}
    for i = 1, #copied do
        counts[i] = 0
    end
    return {
        bounds = copied,
        counts = counts,
        count = 0,
        sum = 0,
    }
end

---在热路径记录一次直方图观测值（O(桶数) 计数，不分配内存）。
---@param state helper.HistogramState
---@param value number
function Metrics.observe(state, value)
    assert(type(state) == "table", "histogram 状态必须是 table")
    assert(is_finite_number(value), "histogram 观测值必须是有限数字")
    local bounds = state.bounds
    local counts = state.counts
    for i = 1, #bounds do
        if value <= bounds[i] then
            counts[i] = counts[i] + 1
            break
        end
    end
    state.count = state.count + 1
    state.sum = state.sum + value
end

---@param name string
---@param kind "counter"|"gauge"|"histogram"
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
        bounds = nil,
        samples = {},
    }
    self.families[name] = family
    return family
end

---@param name string
---@param kind "counter"|"gauge"|"histogram"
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

---将热路径直方图状态快照写入注册表（复制桶与计数，避免外部后续观测污染快照）。
---@param name string
---@param labels table<string, string|number|boolean>?
---@param state helper.HistogramState
---@param help string?
---@return integer
function Metrics:set_histogram(name, labels, state, help)
    local family = self:_ensure_family(name, "histogram", help)
    local bounds, counts, count, sum = validate_and_copy_histogram(state)
    if family.bounds ~= nil then
        assert(
            bounds_equal(family.bounds, bounds),
            string.format("histogram 桶边界不一致 name=%s", name)
        )
    else
        family.bounds = copy_array(bounds)
    end
    local merged, sorted_keys, sample_key = merge_and_key_labels(self.default_labels, labels)
    assert(merged.le == nil, "histogram 标签禁止使用保留名 le")
    family.samples[sample_key] = {
        labels = merged,
        sorted_keys = sorted_keys,
        bounds = bounds,
        counts = counts,
        count = count,
        sum = sum,
    }
    return count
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
                    bounds = nil,
                    samples = {},
                }
                merged_families[family.name] = dest
            end

            if family.samples then
                for _, sample in ipairs(family.samples) do
                    assert(type(sample) == "table", "sample 必须是 table")
                    local labels, sorted_keys, sample_key = merge_and_key_labels(empty_base, sample.labels)
                    local existing = dest.samples[sample_key]
                    if dest.type == "histogram" then
                        assert(labels.le == nil, "histogram 标签禁止使用保留名 le")
                        local bounds, counts, count, sum = validate_and_copy_histogram(sample)
                        if dest.bounds ~= nil then
                            assert(
                                bounds_equal(dest.bounds, bounds),
                                string.format("合并 histogram 桶边界不一致 name=%s", family.name)
                            )
                        else
                            dest.bounds = copy_array(bounds)
                        end
                        if existing then
                            for idx = 1, #bounds do
                                existing.counts[idx] = existing.counts[idx] + counts[idx]
                            end
                            existing.count = existing.count + count
                            existing.sum = existing.sum + sum
                        else
                            dest.samples[sample_key] = {
                                labels = labels,
                                sorted_keys = sorted_keys,
                                bounds = bounds,
                                counts = counts,
                                count = count,
                                sum = sum,
                            }
                        end
                    else
                        assert(type(sample.value) == "number", "sample.value 必须是数字")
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

            local base_labels = ""
            if #label_keys > 0 then
                local label_parts = {}
                for i = 1, #label_keys do
                    local k = label_keys[i]
                    label_parts[i] = string.format('%s="%s"', k, escape_label_value(sample.labels[k]))
                end
                base_labels = table.concat(label_parts, ",")
            end

            if family.type == "histogram" then
                local cum = 0
                local prefix = base_labels ~= "" and (base_labels .. ",") or ""
                for i = 1, #sample.bounds do
                    cum = cum + sample.counts[i]
                    lines[#lines + 1] = string.format(
                        '%s_bucket{%sle="%s"} %s',
                        family.name,
                        prefix,
                        format_value(sample.bounds[i]),
                        format_value(cum)
                    )
                end
                lines[#lines + 1] = string.format(
                    '%s_bucket{%sle="+Inf"} %s',
                    family.name,
                    prefix,
                    format_value(sample.count)
                )
                if base_labels == "" then
                    lines[#lines + 1] = string.format("%s_sum %s", family.name, format_value(sample.sum))
                    lines[#lines + 1] = string.format("%s_count %s", family.name, format_value(sample.count))
                else
                    lines[#lines + 1] = string.format(
                        "%s_sum{%s} %s",
                        family.name,
                        base_labels,
                        format_value(sample.sum)
                    )
                    lines[#lines + 1] = string.format(
                        "%s_count{%s} %s",
                        family.name,
                        base_labels,
                        format_value(sample.count)
                    )
                end
            else
                local value_text = format_value(sample.value)
                if base_labels == "" then
                    lines[#lines + 1] = string.format("%s %s", family.name, value_text)
                else
                    lines[#lines + 1] = string.format("%s{%s} %s", family.name, base_labels, value_text)
                end
            end
        end
    end

    return table.concat(lines, "\n") .. "\n"
end

---@return table?
local function resolve_skynet()
    local loaded = package.loaded["skynet"]
    if type(loaded) == "table" then
        return loaded
    end
    local ok, mod = pcall(require, "skynet")
    if ok and type(mod) == "table" then
        return mod
    end
    return nil
end

---记录一次耗时采样起点，优先使用 skynet.hpc() 纳秒单调时钟，其次退回 skynet.now()。
---@return integer started
---@return number scale
function Metrics.clock_start()
    local skynet = resolve_skynet()
    if skynet then
        if type(skynet.hpc) == "function" then
            return skynet.hpc(), 1e9
        end
        if type(skynet.now) == "function" then
            return skynet.now(), 100
        end
    end
    return 0, 1
end

---计算自 Metrics.clock_start() 以来经过的秒数（时钟回退或无时钟源时返回 0）。
---@param started integer
---@param scale number
---@return number
function Metrics.clock_elapsed(started, scale)
    local skynet = resolve_skynet()
    if not skynet then
        return 0
    end
    local now
    if scale == 1e9 and type(skynet.hpc) == "function" then
        now = skynet.hpc()
    elseif scale == 100 and type(skynet.now) == "function" then
        now = skynet.now()
    else
        return 0
    end
    local delta = now - started
    if delta <= 0 then
        return 0
    end
    return delta / scale
end

return Metrics
