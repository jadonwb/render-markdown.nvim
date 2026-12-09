local Context = require('render-markdown.request.context')
local compat = require('render-markdown.lib.compat')
local env = require('render-markdown.lib.env')
local iter = require('render-markdown.lib.iter')
local log = require('render-markdown.core.log')
local state = require('render-markdown.state')
local str = require('render-markdown.lib.str')

---@class render.md.Ui
local M = {}

M.ns = vim.api.nvim_create_namespace('render-markdown.nvim')

---@private
---@type table<integer, render.md.Decorator>
M.cache = {}

---@private
---@type string?
M.saved_guicursor = nil

---@param active boolean
local function set_virtual_cursor_shape(active)
    if active then
        if not M.saved_guicursor then
            M.saved_guicursor = vim.o.guicursor
            vim.o.guicursor = 'n-v-c-sm:hor20,i-ci-ve:ver25,r-cr-o:hor20'
        end
    elseif M.saved_guicursor then
        vim.o.guicursor = M.saved_guicursor
        M.saved_guicursor = nil
    end
end

---called from state on setup
function M.setup()
    -- clear marks and reset cache
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        vim.api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)
    end
    M.cache = {}
end

---@param buf integer
---@return render.md.Decorator
function M.get(buf)
    local result = M.cache[buf]
    if not result then
        result = require('render-markdown.lib.decorator').new(buf)
        M.cache[buf] = result
    end
    return result
end

---@param buf integer
---@param win integer
---@param event string
---@param force boolean
---@param on_done? fun()
function M.update(buf, win, event, force, on_done)
    log.buf('info', 'Update', buf, event, ('force %s'):format(force))
    M.updater.new(buf, win, force, on_done):start()
end

---@class render.md.ui.Updater
---@field private buf integer
---@field private win integer
---@field private force boolean
---@field private on_done? fun()
---@field private decorator render.md.Decorator
---@field private config render.md.buf.Config
---@field private mode string
local Updater = {}
Updater.__index = Updater

---@param buf integer
---@param win integer
---@param force boolean
---@param on_done? fun()
---@return render.md.ui.Updater
function Updater.new(buf, win, force, on_done)
    local self = setmetatable({}, Updater)
    self.buf = buf
    self.win = win
    self.force = force
    self.on_done = on_done
    self.decorator = M.get(buf)
    self.config = state.get(buf)
    return self
end

---@private
function Updater:finish()
    local cb = self.on_done
    if cb then
        self.on_done = nil
        cb()
    end
end

function Updater:start()
    if not env.valid(self.buf, self.win) then
        self:finish()
        return
    end
    self.decorator:schedule(
        self:changed() and not self.force and not env.buf.empty(self.buf),
        self.config.debounce,
        log.runtime('update', function()
            self:run()
        end)
    )
end

---@private
---@return boolean
function Updater:changed()
    -- force or buffer has changed or we have not handled the visible range yet
    return self.force
        or self.decorator:changed()
        or not Context.contains(self.buf, self.win)
end

---@private
---@return boolean
function Updater:table_wrap_stays_rendered()
    local ignore_tb = self.config.anti_conceal.ignore.table_border
    if not self.config.anti_conceal.enabled then
        return true
    end
    if env.mode.is(self.mode, self.config.anti_conceal.disabled_modes) then
        return true
    end
    return ignore_tb ~= nil and env.mode.is(self.mode, ignore_tb)
end

---@private
function Updater:run()
    if not env.valid(self.buf, self.win) then
        self:finish()
        return
    end
    self.mode = env.mode.get() -- mode is only available after this point
    if
        self.config.enabled
        and self.config.pipe_table.interactive
        and self.mode == 'n'
        and env.win.current() == self.win
        and env.buf.current() == self.buf
    then
        local pos = vim.api.nvim_win_get_cursor(self.win)
        if self.decorator:table_row_marks(pos[1] - 1) then
            require('render-markdown.table').on_cursor(self.buf, self.win, true)
        end
    end
    local render = self.config.enabled
        and self.config.resolved:render(self.mode)
        and env.win.view(self.win).leftcol == 0
        and (self.config.render.diff or not env.win.get(self.win, 'diff'))
    log.buf('info', 'Render', self.buf, render)
    local next_state = render and 'rendered' or 'default'
    for _, win in ipairs(env.buf.wins(self.buf)) do
        for name, value in pairs(self.config.win_options) do
            env.win.set(win, name, value[next_state])
        end
    end
    if not render then
        require('render-markdown.table').exit(self.buf, false)
        self:clear()
        self:finish()
    else
        self:render()
    end
end

---@private
function Updater:clear()
    set_virtual_cursor_shape(false)
    self.decorator:clear(M.ns)
    vim.api.nvim_buf_clear_namespace(self.buf, M.ns, 0, -1)
    state.on.clear({ buf = self.buf, win = self.win })
end

---@private
function Updater:render()
    if self:changed() then
        self:parse(function(extmarks)
            if not extmarks then
                self:finish()
                return
            end
            local initial = self.decorator:initial()
            self:clear()
            self.decorator:set(extmarks)
            require('render-markdown.table').set_tables(
                self.buf,
                self.decorator:table_metas()
            )
            if initial then
                compat.fix_lsp_window(self.buf, self.win, extmarks)
                state.on.initial({ buf = self.buf, win = self.win })
            end
            self:display()
            self:finish()
        end)
    else
        self:display()
        self:finish()
    end
end

---@private
---@param callback fun(extmarks: render.md.Extmark[]|nil)
function Updater:parse(callback)
    local ok, parser = pcall(vim.treesitter.get_parser, self.buf)
    if ok and parser then
        -- reset buffer context
        local context = Context.new(self.buf, self.win, self.config)
        if context then
            -- make sure injections are processed
            context.view:parse(parser, function()
                local Extmark = require('render-markdown.lib.extmark')
                local handlers = require('render-markdown.core.handlers')
                local marks = handlers.run(context, parser)
                callback(iter.list.map(marks, Extmark.new))
            end)
        else
            log.buf('debug', 'Skip', self.buf, 'in progress')
            callback(nil)
        end
    else
        log.buf('error', 'Fail', self.buf, 'no treesitter parser found')
        callback(nil)
    end
end

---@param line render.md.mark.Line
---@param target_vcol integer
---@param cursor_hl string
---@return render.md.mark.Line
local function highlight_virt_line(line, target_vcol, cursor_hl)
    local result = {} ---@type render.md.mark.Line
    local vcol = 0
    local applied = false
    for _, chunk in ipairs(line) do
        local text, hl = chunk[1], chunk[2]
        local w = str.width(text)
        if not applied and target_vcol >= vcol and target_vcol < vcol + w then
            local before = {}
            local after = {}
            local cur = vcol
            for _, char in ipairs(str.chars(text)) do
                local cw = str.width(char)
                if
                    not applied
                    and target_vcol >= cur
                    and target_vcol < cur + math.max(cw, 1)
                then
                    if #before > 0 then
                        result[#result + 1] = { table.concat(before), hl }
                    end
                    result[#result + 1] = { char, cursor_hl }
                    applied = true
                elseif not applied then
                    before[#before + 1] = char
                else
                    after[#after + 1] = char
                end
                cur = cur + cw
            end
            if #after > 0 then
                result[#result + 1] = { table.concat(after), hl }
            end
        else
            result[#result + 1] = chunk
        end
        vcol = vcol + w
    end
    return result
end

---@param cell render.md.table.WrapCell
---@param cur_col integer
---@return integer?, integer?
local function find_virtual_cursor(cell, cur_col)
    if cur_col < cell.overflow_start or cur_col >= cell.overflow_end then
        return nil, nil
    end
    local prev_frag = nil ---@type render.md.table.WrapFragment?
    local prev_end_vcol = nil ---@type integer?
    for _, frag in ipairs(cell.fragments) do
        local vcol = frag.vcol_offset
        local frag_first_col = nil ---@type integer?
        for _, unit in ipairs(frag.units) do
            if unit.start_col and unit.end_col and not unit.inline then
                if not frag_first_col then
                    frag_first_col = unit.start_col
                end
                if cur_col >= unit.start_col and cur_col < unit.end_col then
                    return frag.virt_line_idx, vcol
                end
            end
            vcol = vcol + unit.width
        end
        if frag_first_col and cur_col < frag_first_col then
            return frag.virt_line_idx, frag.vcol_offset
        end
        prev_frag = frag
        prev_end_vcol = vcol
    end
    if prev_frag and prev_end_vcol then
        return prev_frag.virt_line_idx, prev_end_vcol
    end
    return nil, nil
end

---@param hl render.md.mark.Hl
---@param focus_hl string
---@return render.md.mark.Hl
local function stack_hl(hl, focus_hl)
    if type(hl) == 'table' then
        local copy = {}
        for i, h in ipairs(hl) do
            copy[i] = h
        end
        copy[#copy + 1] = focus_hl
        return copy
    elseif hl and hl ~= '' then
        return { hl, focus_hl }
    end
    return focus_hl
end

---@param line render.md.mark.Line
---@param start_vcol integer
---@param end_vcol integer
---@param focus_hl string
---@return render.md.mark.Line
local function highlight_span(line, start_vcol, end_vcol, focus_hl)
    local result = {} ---@type render.md.mark.Line
    local vcol = 0
    for _, chunk in ipairs(line) do
        local text, hl = chunk[1], chunk[2]
        local w = str.width(text)
        local c_end = vcol + w
        if c_end <= start_vcol or vcol >= end_vcol then
            result[#result + 1] = chunk
        elseif vcol >= start_vcol and c_end <= end_vcol then
            result[#result + 1] = { text, stack_hl(hl, focus_hl) }
        else
            local cur = vcol
            local buf_text = {}
            local buf_hl = nil ---@type render.md.mark.Hl?
            local function flush()
                if #buf_text > 0 then
                    result[#result + 1] = { table.concat(buf_text), buf_hl }
                    buf_text = {}
                end
            end
            for _, char in ipairs(str.chars(text)) do
                local cw = str.width(char)
                local in_span = cur >= start_vcol and cur < end_vcol
                local ch_hl = in_span and stack_hl(hl, focus_hl) or hl
                if buf_hl ~= nil and not vim.deep_equal(buf_hl, ch_hl) then
                    flush()
                end
                buf_hl = ch_hl
                buf_text[#buf_text + 1] = char
                cur = cur + cw
            end
            flush()
        end
        vcol = c_end
    end
    return result
end

---@private
function Updater:display()
    local range = self:hidden()
    self.decorator:display(M.ns, function(extmark)
        return self:hide(extmark, range)
    end)
    self:update_table_focus()
    self:update_table_cursor()
    state.on.render({ buf = self.buf, win = self.win })
end

---@param line render.md.mark.Line
---@param start_vcol integer
---@param end_vcol integer
---@return string, integer[]
local function slice_line_text(line, start_vcol, end_vcol)
    local chars = {} ---@type string[]
    local byte_to_vcol = {} ---@type integer[]
    local vcol = 0
    for _, chunk in ipairs(line) do
        local text = chunk[1]
        local w = str.width(text)
        local c_end = vcol + w
        if c_end > start_vcol and vcol < end_vcol then
            local cur = vcol
            for _, char in ipairs(str.chars(text)) do
                local cw = str.width(char)
                if cur >= start_vcol and cur < end_vcol then
                    chars[#chars + 1] = char
                    for _ = 1, #char do
                        byte_to_vcol[#byte_to_vcol + 1] = cur
                    end
                end
                cur = cur + cw
            end
        end
        vcol = c_end
    end
    return table.concat(chars), byte_to_vcol
end

---@param line render.md.mark.Line
---@param re vim.regex
---@param cols render.md.table.MetaCol[]
---@param cur_col_idx? integer
---@param cur_hl string
---@return render.md.mark.Line, boolean
local function highlight_search_on_line(line, re, cols, cur_col_idx, cur_hl)
    local out = line
    local matched = false
    for ci, col_meta in ipairs(cols) do
        local text, b2v = slice_line_text(out, col_meta.box_start, col_meta.box_end)
        if #text > 0 then
            local hl = (cur_col_idx == ci) and cur_hl or 'Search'
            local pos = 1
            while pos <= #text do
                local s, e = re:match_str(text:sub(pos))
                if not s or not e or e <= s then
                    break
                end
                local abs_s = pos + s
                local abs_e = pos + e - 1
                local vs = b2v[abs_s]
                local ve = b2v[abs_e]
                if vs and ve then
                    out = highlight_span(out, vs, ve + 1, hl)
                    matched = true
                end
                pos = pos + math.max(e, 1)
            end
        end
    end
    return out, matched
end

---@return vim.regex?, string?, boolean
local function active_search_regex(mode)
    local pat = nil ---@type string?
    local is_inc = false
    if mode == 'c' then
        local ct = vim.fn.getcmdtype()
        if ct == '/' or ct == '?' then
            local cl = vim.fn.getcmdline()
            if cl ~= '' then
                pat = cl
                is_inc = true
            end
        end
    elseif vim.v.hlsearch == 1 then
        local reg = vim.fn.getreg('/')
        if reg ~= '' then
            pat = reg
        end
    end
    if not pat then
        return nil, nil, false
    end
    local ok, re = pcall(vim.regex, pat)
    if not ok or not re then
        return nil, nil, false
    end
    return re, pat, is_inc
end

---@private
function Updater:update_table_focus()
    local row_map = self.decorator:table_row_map()
    if not next(row_map) then
        return
    end
    local table_nav = require('render-markdown.table')
    if self.config.pipe_table.interactive then
        table_nav.on_cursor(self.buf, self.win, self.config.enabled)
    end
    local active = table_nav.get_active(self.buf)
    local search_pos = table_nav.get_search_pos(self.buf)
    local re, search_pat, is_inc = active_search_regex(self.mode)
    local cur_search_hl = is_inc and 'IncSearch' or 'CurSearch'
    local search_tag = search_pat and ((is_inc and 'i:' or 's:') .. search_pat)
        or ''
    local sp_tag = search_pos and (('%d:%d'):format(search_pos[1], search_pos[2]))
        or ''

    for row_lnum, extmarks in pairs(row_map) do
        local is_active_row = active ~= nil and active.lnum == row_lnum
        local cur_col_idx = nil ---@type integer?
        if is_active_row and active and (search_pos or is_inc) then
            cur_col_idx = active.col
        end
        if is_active_row or re then
            local key = ('%d:%d|%s|%s'):format(
                is_active_row and row_lnum or -1,
                is_active_row and active.col or 0,
                search_tag,
                sp_tag
            )
            for _, extmark in ipairs(extmarks) do
                local mark = extmark:get()
                local meta = mark.table_row
                if meta then
                    local cols = meta.table_meta.cols
                    local col_meta = is_active_row and active and cols[active.col]
                        or nil
                    if meta.kind == 'first' and mark.opts.virt_text then
                        local updated = mark.opts.virt_text
                        local changed = false
                        if col_meta then
                            updated = highlight_span(
                                updated,
                                col_meta.box_start,
                                col_meta.box_end,
                                'RenderMarkdownTableFocus'
                            )
                            changed = true
                        end
                        if re then
                            local sm
                            updated, sm = highlight_search_on_line(
                                updated,
                                re,
                                cols,
                                cur_col_idx,
                                cur_search_hl
                            )
                            changed = changed or sm
                        end
                        if changed then
                            extmark:set_virt_text(M.ns, self.buf, updated, key)
                        else
                            extmark:reset_virt_text(M.ns, self.buf)
                        end
                    elseif meta.kind == 'rest' and mark.opts.virt_lines then
                        local content_rest = meta.height - 1
                        local updated = {} ---@type render.md.mark.Line[]
                        local changed = false
                        for i, line in ipairs(mark.opts.virt_lines) do
                            if i <= content_rest then
                                local l = line
                                if col_meta then
                                    l = highlight_span(
                                        l,
                                        col_meta.box_start,
                                        col_meta.box_end,
                                        'RenderMarkdownTableFocus'
                                    )
                                    changed = true
                                end
                                if re then
                                    local sm
                                    l, sm = highlight_search_on_line(
                                        l,
                                        re,
                                        cols,
                                        cur_col_idx,
                                        cur_search_hl
                                    )
                                    changed = changed or sm
                                end
                                updated[i] = l
                            else
                                updated[i] = line
                            end
                        end
                        if changed then
                            extmark:set_virt_lines(M.ns, self.buf, updated, key)
                        else
                            extmark:reset_virt_lines(M.ns, self.buf)
                        end
                    end
                end
            end
        else
            for _, extmark in ipairs(extmarks) do
                local mark = extmark:get()
                local meta = mark.table_row
                if meta then
                    if meta.kind == 'first' then
                        extmark:reset_virt_text(M.ns, self.buf)
                    else
                        extmark:reset_virt_lines(M.ns, self.buf)
                    end
                end
            end
        end
    end
end

---@private
function Updater:update_table_cursor()
    local wraps = self.decorator:table_wrap_map()
    if not next(wraps) then
        set_virtual_cursor_shape(false)
        return
    end
    local stays_rendered = self:table_wrap_stays_rendered()
    local cur_row, cur_col = nil, nil ---@type integer?, integer?
    if
        stays_rendered
        and env.win.current() == self.win
        and env.buf.current() == self.buf
    then
        local pos = vim.api.nvim_win_get_cursor(self.win)
        cur_row, cur_col = pos[1] - 1, pos[2]
    end

    local virtual_active = false
    for row, extmark in pairs(wraps) do
        local mark = extmark:get()
        local virt_lines = mark.opts.virt_lines
        local meta = mark.table_wrap
        if virt_lines and meta and row == cur_row and cur_col then
            local line_idx, target_vcol = nil, nil
            for _, cell in ipairs(meta.cells) do
                line_idx, target_vcol = find_virtual_cursor(cell, cur_col)
                if line_idx and target_vcol then
                    break
                end
            end
            if line_idx and target_vcol and virt_lines[line_idx] then
                virtual_active = true
                local updated = {} ---@type render.md.mark.Line[]
                for i, line in ipairs(virt_lines) do
                    if i == line_idx then
                        updated[i] = highlight_virt_line(
                            line,
                            target_vcol,
                            'RenderMarkdownTableCursor'
                        )
                    else
                        updated[i] = line
                    end
                end
                local key = ('%d:%d'):format(line_idx, target_vcol)
                extmark:set_virt_lines(M.ns, self.buf, updated, key)
            else
                extmark:reset_virt_lines(M.ns, self.buf)
            end
        else
            extmark:reset_virt_lines(M.ns, self.buf)
        end
    end
    set_virtual_cursor_shape(virtual_active)
end

---@private
---@return render.md.Range?
function Updater:hidden()
    -- anti-conceal is not enabled -> hide nothing
    -- in disabled mode -> hide nothing
    local config = self.config.anti_conceal
    if not config.enabled or env.mode.is(self.mode, config.disabled_modes) then
        return nil
    end
    -- row is not known -> buffer is not active -> hide nothing
    local row = env.row.get(self.buf, self.win)
    if not row then
        return nil
    end
    if env.mode.is(self.mode, { 'v', 'V', '\22' }) then
        local start = vim.fn.getpos('v')[2] - 1
        ---@type render.md.Range
        return { math.min(row, start), math.max(row, start) }
    else
        ---@type render.md.Range
        return { row - config.above, row + config.below }
    end
end

---@private
---@param extmark render.md.Extmark
---@param range? render.md.Range
---@return boolean
function Updater:hide(extmark, range)
    local mark = extmark:get()

    -- virtual row -> no editable screen cells -> must hide
    if mark.replace then
        local row = env.row.get(self.buf, self.win)
        if row and row == mark.start_row then
            return true
        end
    end

    -- not in top level or mark level modes -> hide
    local show = env.mode.join(self.config.render_modes, mark.modes)
    if not env.mode.is(self.mode, show) then
        return true
    end

    -- interactive table rows conceal the entire raw line and render all inline
    -- content inside virt_text/virt_lines, so hide other inline marks on that row
    -- (but keep virtual_lines like the table's top border).
    if mark.conceal ~= 'table_border' and mark.conceal ~= 'virtual_lines' then
        local row_marks = self.decorator:table_row_marks(mark.start_row)
        if row_marks and #row_marks > 0 then
            local row_extmark = row_marks[1]
            local row_mark = row_extmark:get()
            local row_show =
                env.mode.join(self.config.render_modes, row_mark.modes)
            local row_visible = env.mode.is(self.mode, row_show)
            if row_visible and row_extmark:overlaps(range) then
                local ignore_tb = self.config.anti_conceal.ignore.table_border
                row_visible = ignore_tb ~= nil
                    and env.mode.is(self.mode, ignore_tb)
            end
            if row_visible then
                return true
            end
        end
    end

    -- inline marks inside a wrapped table cell's concealed overflow are already
    -- rendered in virt_lines; hide them on the real line so inline virt_text
    -- does not leak through the conceal. Keep fragment-1 inline marks visible
    -- while the wrapped row stays rendered so column widths stay aligned.
    if mark.conceal ~= 'table_border' then
        local wrap_extmark = self.decorator:table_wrap(mark.start_row)
        if wrap_extmark then
            local wrap_mark = wrap_extmark:get()
            local wrap_show =
                env.mode.join(self.config.render_modes, wrap_mark.modes)
            local wrap_visible = env.mode.is(self.mode, wrap_show)
            if wrap_visible and wrap_extmark:overlaps(range) then
                local ignore_tb = self.config.anti_conceal.ignore.table_border
                wrap_visible = ignore_tb ~= nil
                    and env.mode.is(self.mode, ignore_tb)
            end
            if wrap_visible and wrap_mark.table_wrap then
                for _, cell in ipairs(wrap_mark.table_wrap.cells) do
                    if
                        mark.start_col >= cell.overflow_start
                        and mark.start_col < cell.overflow_end
                    then
                        return true
                    end
                end
                return false
            end
        end
    end

    -- does not overlap with hidden range -> show
    if not extmark:overlaps(range) then
        return false
    end

    local conceal = mark.conceal
    if type(conceal) == 'boolean' then
        -- mark has conceal value -> respect
        return conceal
    else
        -- mark has conceal element -> show if anti-conceal is ignored
        local ignore = self.config.anti_conceal.ignore[conceal]
        return not (ignore and env.mode.is(self.mode, ignore))
    end
end

---@private
M.updater = Updater

return M
