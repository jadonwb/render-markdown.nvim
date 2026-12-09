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
---@type table<integer, boolean>
M.running = {}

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
    local changed = self:changed()
    -- When buffer content and parsed range are unchanged (cursor/mode/search
    -- movement), update synchronously before Neovim paints the next frame so
    -- concealcursor, table focus borders, and search centering never flash a
    -- stale intermediate frame.
    if
        not changed
        and not self.force
        and not self.decorator:initial()
        and not vim.in_fast_event()
        and not M.running[self.buf]
    then
        M.running[self.buf] = true
        local ok, err = pcall(
            log.runtime('update', function()
                self:run()
            end)
        )
        M.running[self.buf] = nil
        if not ok then
            error(err)
        end
        return
    end
    self.decorator:schedule(
        changed and not self.force and not env.buf.empty(self.buf),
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
            require('render-markdown.table').on_cursor(self.buf, self.win, true, true)
        end
    end
    local has_tables = next(self.decorator:table_row_map()) ~= nil
    local leftcol_ok = env.win.view(self.win).leftcol == 0
        or (
            self.config.pipe_table.interactive
            and has_tables
            and (
                self.mode == 'c'
                or self.decorator:table_row_marks(
                    vim.api.nvim_win_get_cursor(self.win)[1] - 1
                ) ~= nil
            )
        )
    local render = self.config.enabled
        and self.config.resolved:render(self.mode)
        and leftcol_ok
        and (self.config.render.diff or not env.win.get(self.win, 'diff'))
    log.buf('info', 'Render', self.buf, render)
    local next_state = render and 'rendered' or 'default'
    for _, win in ipairs(env.buf.wins(self.buf)) do
        for name, value in pairs(self.config.win_options) do
            if name == 'concealcursor' and render and self.config.pipe_table.interactive then
                local pos = vim.api.nvim_win_get_cursor(win)
                local on_table = self.decorator:table_row_marks(pos[1] - 1) ~= nil
                local has_tables = next(self.decorator:table_row_map()) ~= nil
                env.win.set(
                    win,
                    name,
                    (on_table or (self.mode == 'c' and has_tables)) and 'nc'
                        or value[next_state]
                )
            else
                env.win.set(win, name, value[next_state])
            end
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

---@param mode string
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
    local effective = pat
    if
        vim.o.ignorecase
        and not pat:find('\\[cC]')
        and not (vim.o.smartcase and pat:find('%u'))
    then
        effective = '\\c' .. pat
    end
    local ok, re = pcall(vim.regex, effective)
    if not ok or not re then
        return nil, nil, false
    end
    return re, pat, is_inc
end

---@param line render.md.mark.Line
---@param start_vcol integer
---@param end_vcol integer
---@param hl string
---@param edge 'top'|'bottom'|'side'
---@return render.md.mark.Line
local function highlight_heavy_border(line, start_vcol, end_vcol, hl, edge)
    local result = {} ---@type render.md.mark.Line
    local vcol = 0
    for _, chunk in ipairs(line) do
        local text, orig_hl = chunk[1], chunk[2]
        local w = str.width(text)
        local c_end = vcol + w
        if c_end <= start_vcol or vcol >= end_vcol then
            result[#result + 1] = chunk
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
                local out_char = char
                local ch_hl = orig_hl
                if in_span then
                    ch_hl = hl
                    if edge == 'side' then
                        out_char = '┃'
                    elseif cur == start_vcol then
                        out_char = edge == 'top' and '┏' or '┗'
                    elseif cur == end_vcol - 1 then
                        out_char = edge == 'top' and '┓' or '┛'
                    else
                        out_char = '━'
                    end
                end
                if buf_hl ~= nil and not vim.deep_equal(buf_hl, ch_hl) then
                    flush()
                end
                buf_hl = ch_hl
                buf_text[#buf_text + 1] = out_char
                cur = cur + cw
            end
            flush()
        end
        vcol = c_end
    end
    return result
end

---@param line render.md.mark.Line
---@param col_meta render.md.table.MetaCol
---@param hl string
---@return render.md.mark.Line
local function highlight_side_borders(line, col_meta, hl)
    local out = highlight_heavy_border(
        line,
        col_meta.box_start - 1,
        col_meta.box_start,
        hl,
        'side'
    )
    return highlight_heavy_border(
        out,
        col_meta.box_end,
        col_meta.box_end + 1,
        hl,
        'side'
    )
end

---@private
function Updater:update_table_focus()
    local row_map = self.decorator:table_row_map()
    if not next(row_map) then
        return
    end
    local table_nav = require('render-markdown.table')
    if self.config.pipe_table.interactive then
        table_nav.on_cursor(self.buf, self.win, self.config.enabled, true)
        local cc = self.config.win_options.concealcursor
        if cc and vim.api.nvim_win_is_valid(self.win) then
            local pos = vim.api.nvim_win_get_cursor(self.win)
            local on_table = row_map[pos[1] - 1] ~= nil
            env.win.set(
                self.win,
                'concealcursor',
                (on_table or self.mode == 'c') and 'nc' or cc.rendered
            )
        end
    end
    local active = table_nav.get_active(self.buf)
    local search_pos = table_nav.get_search_pos(self.buf)
    local re, search_pat, is_inc = active_search_regex(self.mode)
    local cur_search_hl = is_inc and 'IncSearch' or 'CurSearch'
    local search_tag = search_pat and ((is_inc and 'i:' or 's:') .. search_pat)
        or ''
    local sp_tag = search_pos and (('%d:%d'):format(search_pos[1], search_pos[2]))
        or ''

    -- Locate active table metadata + row index so we can color all 4 borders
    -- (top, bottom, left, right) of the focused cell without background fill.
    local active_tm = nil ---@type render.md.table.TableMeta?
    local active_ri = nil ---@type integer?
    local active_col_meta = nil ---@type render.md.table.MetaCol?
    local top_border_lnum = nil ---@type integer?
    local prev_grid_lnum = nil ---@type integer?
    local delim_border_lnum = nil ---@type integer?
    if active then
        local am = row_map[active.lnum]
        if am and #am > 0 and am[1]:get().table_row then
            local tm = am[1]:get().table_row.table_meta
            active_tm = tm
            active_col_meta = tm.cols[active.col]
            for ri, r in ipairs(tm.rows) do
                if r.lnum == active.lnum then
                    active_ri = ri
                    break
                end
            end
            if active_ri == 1 then
                top_border_lnum = active.lnum
                delim_border_lnum = tm.delim_row
            elseif active_ri == 2 then
                delim_border_lnum = tm.delim_row
            elseif active_ri and active_ri > 2 then
                prev_grid_lnum = tm.rows[active_ri - 1].lnum
            end
        end
    end

    local border_hl = 'RenderMarkdownTableFocusBorder'
    local focus_tag = active and (('%d:%d'):format(active.lnum, active.col)) or ''

    for row_lnum, extmarks in pairs(row_map) do
        local is_active_row = active ~= nil and active.lnum == row_lnum
        local is_prev_grid = prev_grid_lnum ~= nil and row_lnum == prev_grid_lnum
        local is_delim_row = delim_border_lnum ~= nil and row_lnum == delim_border_lnum
        local cur_col_idx = nil ---@type integer?
        if is_active_row and active and (search_pos or is_inc) then
            cur_col_idx = active.col
        end

        if is_active_row or is_prev_grid or is_delim_row or re then
            local key = ('%s|%s|%s'):format(focus_tag, search_tag, sp_tag)
            for _, extmark in ipairs(extmarks) do
                local mark = extmark:get()
                local meta = mark.table_row
                if meta then
                    local cols = meta.table_meta.cols
                    if meta.kind == 'delim' and mark.opts.virt_text then
                        if is_delim_row and active_col_meta and active_tm then
                            local off = active_tm.prefix_w or 0
                            local s = math.max(0, active_col_meta.box_start - 1 - off)
                            local e = math.max(s, active_col_meta.box_end + 1 - off)
                            local edge = active_ri == 1 and 'bottom' or 'top'
                            local updated = highlight_heavy_border(
                                mark.opts.virt_text,
                                s,
                                e,
                                border_hl,
                                edge
                            )
                            extmark:set_virt_text(M.ns, self.buf, updated, key)
                        else
                            extmark:reset_virt_text(M.ns, self.buf)
                        end
                    elseif meta.kind == 'top' and mark.opts.virt_lines then
                        if top_border_lnum == row_lnum and active_col_meta then
                            local updated = {
                                highlight_heavy_border(
                                    mark.opts.virt_lines[1],
                                    active_col_meta.box_start - 1,
                                    active_col_meta.box_end + 1,
                                    border_hl,
                                    'top'
                                ),
                            }
                            extmark:set_virt_lines(M.ns, self.buf, updated, key)
                        else
                            extmark:reset_virt_lines(M.ns, self.buf)
                        end
                    elseif meta.kind == 'first' and mark.opts.virt_text then
                        local updated = mark.opts.virt_text
                        local changed = false
                        if is_active_row and active_col_meta then
                            updated = highlight_side_borders(
                                updated,
                                active_col_meta,
                                border_hl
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
                            local l = line
                            if i <= content_rest then
                                if is_active_row and active_col_meta then
                                    l = highlight_side_borders(
                                        l,
                                        active_col_meta,
                                        border_hl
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
                            elseif
                                (is_active_row or is_prev_grid)
                                and active_col_meta
                            then
                                local edge = is_prev_grid and 'top' or 'bottom'
                                l = highlight_heavy_border(
                                    l,
                                    active_col_meta.box_start - 1,
                                    active_col_meta.box_end + 1,
                                    border_hl,
                                    edge
                                )
                                changed = true
                            end
                            updated[i] = l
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
                    if meta.kind == 'first' or meta.kind == 'delim' then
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
    -- (but keep virtual_lines and keep indent on delimiter rows).
    if mark.conceal ~= 'table_border' and mark.conceal ~= 'virtual_lines' then
        local row_marks = self.decorator:table_row_marks(mark.start_row)
        if
            row_marks
            and #row_marks > 0
            and row_marks[1]:get().table_row.kind ~= 'delim'
        then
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

    -- does not overlap with hidden range -> show
    if not extmark:overlaps(range) then
        return false
    end

    local conceal = mark.conceal
    if type(conceal) == 'boolean' then
        -- mark has conceal value -> respect
        return conceal
    else
        -- interactive tables stay rendered in normal and command ('/', '?') modes
        if
            conceal == 'table_border'
            and self.config.pipe_table.interactive
            and (self.mode == 'n' or self.mode == 'c')
        then
            return false
        end
        -- mark has conceal element -> show if anti-conceal is ignored
        local ignore = self.config.anti_conceal.ignore[conceal]
        return not (ignore and env.mode.is(self.mode, ignore))
    end
end

---@private
M.updater = Updater

return M
