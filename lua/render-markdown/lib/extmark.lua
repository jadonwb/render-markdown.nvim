local interval = require('render-markdown.lib.interval')

---@class render.md.Extmark
---@field private id? integer
---@field private mark render.md.Mark
---@field private range render.md.Range
---@field private cursor_key? string
local Extmark = {}
Extmark.__index = Extmark

---@param mark render.md.Mark
---@return render.md.Extmark
function Extmark.new(mark)
    local self = setmetatable({}, Extmark)
    self.id = nil
    self.mark = mark
    self.cursor_key = nil
    local top = mark.start_row
    local bottom = mark.opts.end_row or top
    -- hl_eol should not include last line
    if mark.opts.hl_eol then
        bottom = bottom - 1
    end
    self.range = { top, bottom }
    return self
end

---@return render.md.Mark
function Extmark:get()
    return self.mark
end

---@param range? render.md.Range
---@return boolean
function Extmark:overlaps(range)
    if not range then
        return false
    end
    return interval.overlap(self.range, range) ~= nil
end

---@param ns integer
---@param buf integer
function Extmark:show(ns, buf)
    if self.id then
        return
    end
    local mark = self.mark
    mark.opts.strict = false
    local ok, id = pcall(
        vim.api.nvim_buf_set_extmark,
        buf,
        ns,
        mark.start_row,
        mark.start_col,
        mark.opts
    )
    if ok then
        self.id = id
    else
        local compat = require('render-markdown.lib.compat')
        compat.release(('nvim_buf_set_extmark error (%s)'):format(id))
    end
end

---@param ns integer
---@param buf integer
function Extmark:hide(ns, buf)
    if not self.id then
        return
    end
    vim.api.nvim_buf_del_extmark(buf, ns, self.id)
    self.id = nil
    self.cursor_key = nil
end

---@param ns integer
---@param buf integer
---@param virt_lines render.md.mark.Line[]
---@param key string
function Extmark:set_virt_lines(ns, buf, virt_lines, key)
    if not self.id or self.cursor_key == key then
        return
    end
    local mark = self.mark
    local opts = vim.tbl_extend('force', mark.opts, {
        id = self.id,
        virt_lines = virt_lines,
        strict = false,
    })
    local ok = pcall(
        vim.api.nvim_buf_set_extmark,
        buf,
        ns,
        mark.start_row,
        mark.start_col,
        opts
    )
    if ok then
        self.cursor_key = key
    end
end

---@param ns integer
---@param buf integer
function Extmark:reset_virt_lines(ns, buf)
    if not self.id or not self.cursor_key then
        return
    end
    local mark = self.mark
    local opts = vim.tbl_extend('force', mark.opts, {
        id = self.id,
        strict = false,
    })
    local ok = pcall(
        vim.api.nvim_buf_set_extmark,
        buf,
        ns,
        mark.start_row,
        mark.start_col,
        opts
    )
    if ok then
        self.cursor_key = nil
    end
end

---@param ns integer
---@param buf integer
---@param virt_text render.md.mark.Line
---@param key string
function Extmark:set_virt_text(ns, buf, virt_text, key)
    if not self.id or self.cursor_key == key then
        return
    end
    local mark = self.mark
    local opts = vim.tbl_extend('force', mark.opts, {
        id = self.id,
        virt_text = virt_text,
        strict = false,
    })
    local ok = pcall(
        vim.api.nvim_buf_set_extmark,
        buf,
        ns,
        mark.start_row,
        mark.start_col,
        opts
    )
    if ok then
        self.cursor_key = key
    end
end

---@param ns integer
---@param buf integer
function Extmark:reset_virt_text(ns, buf)
    if not self.id or not self.cursor_key then
        return
    end
    local mark = self.mark
    local opts = vim.tbl_extend('force', mark.opts, {
        id = self.id,
        strict = false,
    })
    local ok = pcall(
        vim.api.nvim_buf_set_extmark,
        buf,
        ns,
        mark.start_row,
        mark.start_col,
        opts
    )
    if ok then
        self.cursor_key = nil
    end
end

return Extmark
