local Extmark = require('render-markdown.lib.extmark')
local compat = require('render-markdown.lib.compat')
local replacements = require('render-markdown.lib.replacements')

---@class render.md.Decorator
---@field private buf integer
---@field private timer uv.uv_timer_t
---@field private marks render.md.Extmark[]
---@field private generated render.md.Extmark[]
---@field private table_wraps table<integer, render.md.Extmark>
---@field private table_rows table<integer, render.md.Extmark[]>
---@field private tables render.md.table.TableMeta[]
---@field private tick integer?
---@field n integer
local Decorator = {}
Decorator.__index = Decorator

---@param buf integer
---@return render.md.Decorator
function Decorator.new(buf)
    local self = setmetatable({}, Decorator)
    self.buf = buf
    self.timer = assert(compat.uv.new_timer())
    self.marks = {}
    self.generated = {}
    self.table_wraps = {}
    self.table_rows = {}
    self.tables = {}
    self.tick = nil
    self.n = 0
    return self
end

---@return boolean
function Decorator:initial()
    return self.tick == nil
end

---@return boolean
function Decorator:changed()
    return self.tick ~= self:get_tick()
end

---@return render.md.Extmark[]
function Decorator:get()
    local result = {} ---@type render.md.Extmark[]
    vim.list_extend(result, self.marks)
    vim.list_extend(result, self.generated)
    return result
end

---@param marks render.md.Extmark[]
function Decorator:set(marks)
    self.marks = marks
    self.table_wraps = {}
    self.table_rows = {}
    self.tables = {}
    local seen_tables = {} ---@type table<render.md.table.TableMeta, true>
    for _, extmark in ipairs(marks) do
        local mark = extmark:get()
        if mark.table_wrap then
            self.table_wraps[mark.start_row] = extmark
        end
        if mark.table_row then
            local row_marks = self.table_rows[mark.start_row]
            if not row_marks then
                row_marks = {}
                self.table_rows[mark.start_row] = row_marks
            end
            row_marks[#row_marks + 1] = extmark
            local tm = mark.table_row.table_meta
            if not seen_tables[tm] then
                seen_tables[tm] = true
                self.tables[#self.tables + 1] = tm
            end
        end
    end
    self.tick = self:get_tick()
    self.n = self.n + 1
end

---@param row integer
---@return render.md.Extmark?
function Decorator:table_wrap(row)
    return self.table_wraps[row]
end

---@return table<integer, render.md.Extmark>
function Decorator:table_wrap_map()
    return self.table_wraps
end

---@param row integer
---@return render.md.Extmark[]?
function Decorator:table_row_marks(row)
    return self.table_rows[row]
end

---@return table<integer, render.md.Extmark[]>
function Decorator:table_row_map()
    return self.table_rows
end

---@return render.md.table.TableMeta[]
function Decorator:table_metas()
    return self.tables
end

---@param ns integer
function Decorator:clear(ns)
    for _, extmark in ipairs(self:get()) do
        extmark:hide(ns, self.buf)
    end
    self.generated = {}
end

---@param ns integer
---@param hide fun(extmark: render.md.Extmark): boolean
function Decorator:display(ns, hide)
    local visible = {} ---@type render.md.Mark[]
    for _, extmark in ipairs(self.marks) do
        if hide(extmark) then
            extmark:hide(ns, self.buf)
        else
            extmark:show(ns, self.buf)
            visible[#visible + 1] = extmark:get()
        end
    end

    local line_count = vim.api.nvim_buf_line_count(self.buf)
    local generated = replacements.resolve(visible, line_count)
    local current = {} ---@type render.md.Mark[]
    for _, extmark in ipairs(self.generated) do
        current[#current + 1] = extmark:get()
    end
    if vim.deep_equal(current, generated) then
        return
    end
    for _, extmark in ipairs(self.generated) do
        extmark:hide(ns, self.buf)
    end
    self.generated = {}
    for _, mark in ipairs(generated) do
        local extmark = Extmark.new(mark)
        extmark:show(ns, self.buf)
        self.generated[#self.generated + 1] = extmark
    end
end

---@param debounce boolean
---@param ms integer
---@param callback fun()
function Decorator:schedule(debounce, ms, callback)
    if not debounce or ms <= 0 then
        vim.schedule(callback)
        return
    end
    if not self.timer:is_active() then
        vim.schedule(callback)
    end
    self.timer:start(ms, 0, function() end)
end

---@private
---@return integer
function Decorator:get_tick()
    return vim.api.nvim_buf_get_changedtick(self.buf)
end

return Decorator
