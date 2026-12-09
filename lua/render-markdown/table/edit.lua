-- Anchored multi-line floating editor for interactive table cells.
--
-- Adapted from markdown-pipetable.nvim (MIT License, Copyright (c) 2026 Dominic Lee)
-- and extended for wrapped multi-line cells in render-markdown.nvim.

local M = {}

---@param text string
---@param width integer
---@return integer
local function wrapped_height(text, width)
    if width <= 0 then
        return 1
    end
    local total = 0
    for line in (text .. '\n'):gmatch('(.-)\n') do
        local w = vim.fn.strdisplaywidth(line)
        total = total + math.max(1, math.ceil(w / width))
    end
    return math.max(1, total)
end

---@param text string
---@return string
local function escape_cell(text)
    -- Collapse newlines to spaces and escape unescaped pipes.
    local one_line = vim.trim(text:gsub('\r?\n', ' '))
    return one_line:gsub('([^\\])|', '%1\\|'):gsub('^|', '\\|')
end

---@param buf integer
---@param st render.md.table.State
local function back_to_navigate(buf, st)
    vim.cmd('stopinsert')
    st.mode = 'navigate'
    local nav = require('render-markdown.table')
    nav.hide_cursor(st)
    local win = nav.win_for(buf)
    if win and vim.api.nvim_win_is_valid(win) then
        vim.api.nvim_set_current_win(win)
        if st.active then
            st.internal_move = true
            vim.api.nvim_win_set_cursor(win, { st.active.lnum + 1, 0 })
        end
    end
end

---@param buf integer
---@param start_mode 'normal'|'insert_start'|'insert_end'|'change'
function M.open(buf, start_mode)
    local nav = require('render-markdown.table')
    local st = nav.peek(buf)
    if not st or not st.active then
        return
    end
    local tbl, ri = nav.find_row(st.tables, st.active.lnum)
    if not tbl or not ri then
        return
    end
    local row = tbl.rows[ri]
    local cell = row.cells[st.active.col]
    local col_meta = tbl.cols[st.active.col]
    if not cell or not col_meta then
        return
    end
    local win = nav.win_for(buf)
    if not win then
        return
    end

    local value = start_mode == 'change' and '' or cell.raw_text
    local pad = tbl.padding
    local box_w = math.max(10, col_meta.width)
    local border_col = math.max(0, col_meta.box_start - 1)
    local max_w = math.max(10, vim.api.nvim_win_get_width(win) - border_col - 2)
    box_w = math.min(box_w, max_w)
    local text_w = math.max(4, box_w - pad)
    local height = math.max(row.height, wrapped_height(value, text_w))

    local ebuf = vim.api.nvim_create_buf(false, true)
    vim.bo[ebuf].bufhidden = 'wipe'
    vim.bo[ebuf].filetype = 'markdown.table_cell'
    vim.api.nvim_buf_set_lines(ebuf, 0, -1, false, { value })
    pcall(vim.treesitter.start, ebuf, 'markdown')

    -- Disable render-markdown inside the scratch cell editor so raw syntax is visible.
    local ok_state, rm_state = pcall(require, 'render-markdown.state')
    if ok_state then
        rm_state.get(ebuf, { enabled = false })
    end

    st.mode = 'edit'
    st.edit = {
        ebuf = ebuf,
        lnum = row.lnum,
        row_idx = ri,
        col = st.active.col,
        orig = cell.raw_text,
        width = text_w,
        min_height = row.height,
        is_header = row.is_header,
    }
    -- Clear the underlying cell focus fill while editing inside the float.
    nav.refresh(buf, win)

    local normal_hl = row.is_header and 'RenderMarkdownTableHead' or 'Normal'
    local function border_hl_for(m)
        local c = (m or ''):sub(1, 1)
        if c == 'i' then
            return 'RenderMarkdownTableBorderInsert'
        elseif c == 'R' or c == 'r' then
            return 'RenderMarkdownTableBorderReplace'
        elseif c == 'v' or c == 'V' or c == '\22' or c == 's' then
            return 'RenderMarkdownTableBorderVisual'
        end
        return 'RenderMarkdownTableBorderNormal'
    end

    local ewin = vim.api.nvim_open_win(ebuf, true, {
        relative = 'cursor',
        row = -1,
        col = border_col,
        width = box_w,
        height = height,
        style = 'minimal',
        border = { '┏', '━', '┓', '┃', '┛', '━', '┗', '┃' },
    })
    st.edit.ewin = ewin
    vim.wo[ewin].wrap = true
    vim.wo[ewin].linebreak = true
    vim.wo[ewin].conceallevel = 0
    if pad > 0 then
        vim.wo[ewin].statuscolumn = string.rep(' ', pad)
    end
    local init_mode = start_mode == 'normal' and 'n' or 'i'
    vim.wo[ewin].winhighlight = ('Normal:%s,FloatBorder:%s'):format(
        normal_hl,
        border_hl_for(init_mode)
    )
    nav.show_cursor(st)

    vim.api.nvim_create_autocmd('ModeChanged', {
        buffer = ebuf,
        callback = function()
            if not vim.api.nvim_win_is_valid(ewin) then
                return
            end
            local m = vim.api.nvim_get_mode().mode
            vim.wo[ewin].winhighlight = ('Normal:%s,FloatBorder:%s'):format(
                normal_hl,
                border_hl_for(m)
            )
        end,
    })

    local function sync_height()
        if not st.edit or st.edit.ewin ~= ewin or not vim.api.nvim_win_is_valid(ewin) then
            return
        end
        local lines = vim.api.nvim_buf_get_lines(ebuf, 0, -1, false)
        local text = table.concat(lines, '\n')
        local h = math.max(st.edit.min_height, wrapped_height(text, st.edit.width))
        vim.api.nvim_win_set_height(ewin, math.min(h, 12))
    end

    vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI' }, {
        buffer = ebuf,
        callback = sync_height,
    })

    local kopts = { buffer = ebuf, nowait = true, silent = true }
    vim.keymap.set({ 'n', 'x' }, 'j', 'gj', kopts)
    vim.keymap.set({ 'n', 'x' }, 'k', 'gk', kopts)
    vim.keymap.set({ 'n', 'x' }, '<Down>', 'gj', kopts)
    vim.keymap.set({ 'n', 'x' }, '<Up>', 'gk', kopts)
    vim.keymap.set({ 'n', 'i' }, '<CR>', function()
        M.commit(buf, 0)
    end, kopts)
    vim.keymap.set({ 'n', 'i' }, '<Tab>', function()
        M.commit(buf, 1)
    end, kopts)
    vim.keymap.set({ 'n', 'i' }, '<S-Tab>', function()
        M.commit(buf, -1)
    end, kopts)
    vim.keymap.set('n', '<Esc>', function()
        M.commit(buf, 0)
    end, kopts)
    vim.keymap.set('n', 'q', function()
        M.cancel(buf)
    end, kopts)
    local function commit_and_save()
        M.commit(buf, 0, true)
    end
    vim.keymap.set({ 'n', 'i', 'v' }, '<C-s>', commit_and_save, kopts)
    vim.keymap.set({ 'n', 'i', 'v' }, '<C-S-s>', commit_and_save, kopts)

    vim.api.nvim_create_autocmd({ 'BufLeave', 'WinLeave' }, {
        buffer = ebuf,
        once = true,
        callback = function()
            if st.edit and st.edit.ewin == ewin then
                vim.schedule(function()
                    if st.edit and st.edit.ewin == ewin then
                        M.commit(buf, 0)
                    end
                end)
            end
        end,
    })

    vim.api.nvim_create_autocmd('WinClosed', {
        pattern = tostring(ewin),
        once = true,
        callback = function()
            if st.edit and st.edit.ewin == ewin then
                M.cancel(buf)
            end
        end,
    })

    if start_mode == 'insert_end' or start_mode == 'change' then
        vim.cmd('startinsert!')
    elseif start_mode == 'insert_start' then
        vim.api.nvim_win_set_cursor(ewin, { 1, 0 })
        vim.cmd('startinsert')
    end
end

---@param buf integer
---@param step integer 0 = stay, 1 = next cell, -1 = prev cell
---@param save? boolean save parent buffer while keeping float over cell until re-rendered
function M.commit(buf, step, save)
    local nav = require('render-markdown.table')
    local st = nav.peek(buf)
    if not st or not st.edit then
        return
    end
    local ed = st.edit
    st.edit = nil

    local lines = vim.api.nvim_buf_is_valid(ed.ebuf)
            and vim.api.nvim_buf_get_lines(ed.ebuf, 0, -1, false)
        or { ed.orig }
    local new_val = escape_cell(table.concat(lines, ' '))
    local changed = new_val ~= ed.orig

    -- Write (and optionally save) while the float still covers the cell so the
    -- stale extmark underneath never flashes before the re-parse finishes.
    local tbl, ri = nav.find_row(st.tables, ed.lnum)
    if tbl and ri and changed then
        local row = tbl.rows[ri]
        local cell = row.cells[ed.col]
        if cell then
            local replacement = new_val == '' and '  ' or (' ' .. new_val .. ' ')
            local was_mod = vim.bo[buf].modifiable
            vim.bo[buf].modifiable = true
            vim.api.nvim_buf_set_text(
                buf,
                ed.lnum,
                cell.pipe_left_end,
                ed.lnum,
                cell.pipe_right_start,
                { replacement }
            )
            vim.bo[buf].modifiable = was_mod
        end
    end

    local function close_float()
        if ed.ewin and vim.api.nvim_win_is_valid(ed.ewin) then
            pcall(vim.api.nvim_win_close, ed.ewin, true)
        end
        if step ~= 0 then
            vim.schedule(function()
                if st.mode == 'navigate' then
                    M.open(buf, 'insert_end')
                end
            end)
        end
    end

    if step ~= 0 and tbl and ri then
        local next_col = ed.col + step
        local next_ri = ri
        if next_col > #tbl.cols then
            next_col = 1
            next_ri = math.min(#tbl.rows, ri + 1)
        elseif next_col < 1 then
            next_col = #tbl.cols
            next_ri = math.max(1, ri - 1)
        end
        st.active.col = next_col
        st.active.lnum = tbl.rows[next_ri].lnum
        st.last_lnum = st.active.lnum
    end

    -- Switch focus back to the main window BEFORE saving/re-parsing so
    -- render-markdown measures the real window, while keeping the float
    -- visually over the cell until the updated extmarks are painted.
    back_to_navigate(buf, st)

    if
        save
        and vim.api.nvim_buf_is_valid(buf)
        and vim.api.nvim_buf_get_name(buf) ~= ''
    then
        vim.api.nvim_buf_call(buf, function()
            vim.cmd('silent update')
        end)
    end

    local win = nav.win_for(buf)
    if win and (changed or save) then
        nav.force_refresh(buf, win, close_float)
    else
        close_float()
        if win then
            nav.refresh(buf, win)
        end
    end
end

---@param buf integer
function M.cancel(buf)
    local nav = require('render-markdown.table')
    local st = nav.peek(buf)
    if not st or not st.edit then
        return
    end
    local ed = st.edit
    st.edit = nil
    if ed.ewin and vim.api.nvim_win_is_valid(ed.ewin) then
        pcall(vim.api.nvim_win_close, ed.ewin, true)
    end
    back_to_navigate(buf, st)
    local win = nav.win_for(buf)
    if win then
        nav.refresh(buf, win)
    end
end

return M
