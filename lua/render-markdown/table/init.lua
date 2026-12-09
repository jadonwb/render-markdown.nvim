-- Interactive modal table navigation and editing controller.
--
-- Adapted from markdown-pipetable.nvim (MIT License, Copyright (c) 2026 Dominic Lee)
-- and integrated with render-markdown.nvim's multi-line wrapped table layout.

---@class render.md.table.Active
---@field lnum integer 0-based buffer row of focused table row
---@field col integer 1-based column index
---@field table_start integer 0-based start_row of focused table

---@class render.md.table.State
---@field mode 'inactive'|'navigate'|'edit'
---@field active? render.md.table.Active
---@field tables render.md.table.TableMeta[]
---@field saved table
---@field edit? table
---@field internal_move boolean
---@field suppressed_start? integer
---@field last_lnum? integer
---@field yanked_kind? 'row'|'cell'
---@field yanked_row? string
---@field yanked_cell? string
---@field search_pos? integer[] { lnum_0based, col_0based }
---@field pending_search? integer[] { lnum_0based, col_0based }

local M = {}

---@private
---@type table<integer, render.md.table.State>
M.states = {}

---@param buf integer
---@return render.md.table.State
function M.get(buf)
    local st = M.states[buf]
    if not st then
        st = {
            mode = 'inactive',
            active = nil,
            tables = {},
            saved = {},
            edit = nil,
            internal_move = false,
            suppressed_start = nil,
            last_lnum = nil,
            yanked_row = nil,
            search_pos = nil,
        }
        M.states[buf] = st
    end
    return st
end

---@param buf integer
---@return render.md.table.State?
function M.peek(buf)
    return M.states[buf]
end

---@param buf integer
---@return render.md.table.Active?
function M.get_active(buf)
    local st = M.states[buf]
    if st and st.mode == 'navigate' then
        return st.active
    end
    return nil
end

---@param buf integer
---@return integer[]?
function M.get_search_pos(buf)
    local st = M.states[buf]
    return st and st.search_pos or nil
end

---@param tbl render.md.table.TableMeta
---@param lnum integer 0-based
---@param byte_col integer 0-based
---@return integer?
local function col_for_byte(tbl, lnum, byte_col)
    for _, row in ipairs(tbl.rows) do
        if row.lnum == lnum then
            for ci, cell in ipairs(row.cells) do
                if
                    byte_col >= cell.pipe_left_end
                    and byte_col <= cell.pipe_right_start
                then
                    return ci
                end
            end
            if #row.cells > 0 and byte_col > row.cells[#row.cells].pipe_right_start then
                return #row.cells
            end
            return 1
        end
    end
    return nil
end

---@param buf integer
---@return boolean
function M.is_active(buf)
    local st = M.states[buf]
    return st ~= nil and st.mode ~= 'inactive'
end

---@param buf integer
---@param tables render.md.table.TableMeta[]
function M.set_tables(buf, tables)
    local st = M.get(buf)
    st.tables = tables
    if st.active then
        local tbl, row_idx = M.find_row(st.tables, st.active.lnum)
        if tbl and row_idx then
            st.active.table_start = tbl.start_row
            st.active.col = math.max(1, math.min(st.active.col, #tbl.cols))
        end
    end
end

---@param tables render.md.table.TableMeta[]
---@param lnum integer 0-based
---@return render.md.table.TableMeta?, integer?
function M.find_table(tables, lnum)
    for i, tbl in ipairs(tables) do
        if lnum >= tbl.start_row and lnum <= tbl.end_row then
            return tbl, i
        end
    end
    return nil, nil
end

---@param tables render.md.table.TableMeta[]
---@param lnum integer 0-based
---@return render.md.table.TableMeta?, integer?
function M.find_row(tables, lnum)
    local tbl = M.find_table(tables, lnum)
    if not tbl then
        return nil, nil
    end
    for ri, row in ipairs(tbl.rows) do
        if row.lnum == lnum then
            return tbl, ri
        end
    end
    return tbl, nil
end

---@param buf integer
---@param win integer
function M.refresh(buf, win)
    local ui = require('render-markdown.core.ui')
    ui.update(buf, win, 'TableNav', false)
end

---@param buf integer
---@param win integer
---@param on_done? fun()
function M.force_refresh(buf, win, on_done)
    local ui = require('render-markdown.core.ui')
    ui.update(buf, win, 'TableEdit', true, on_done)
end

---@param buf integer
---@return integer?
function M.win_for(buf)
    local cur = vim.api.nvim_get_current_win()
    if vim.api.nvim_win_is_valid(cur) and vim.api.nvim_win_get_buf(cur) == buf then
        return cur
    end
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
            return win
        end
    end
    return nil
end

---@param buf integer
---@param st render.md.table.State
local function install_maps(buf, st)
    local edit = require('render-markdown.table.edit')
    local ops = require('render-markdown.table.ops')

    local maps = {
        { 'h', function() M.move_col(buf, -1) end, 'Table: prev column' },
        { 'l', function() M.move_col(buf, 1) end, 'Table: next column' },
        { 'k', function() M.move_row(buf, -1) end, 'Table: prev row' },
        { 'j', function() M.move_row(buf, 1) end, 'Table: next row' },
        { '<Left>', function() M.move_col(buf, -1) end, 'Table: prev column' },
        { '<Right>', function() M.move_col(buf, 1) end, 'Table: next column' },
        { '<Up>', function() M.move_row(buf, -1) end, 'Table: prev row' },
        { '<Down>', function() M.move_row(buf, 1) end, 'Table: next row' },
        { '0', function() M.goto_col(buf, 'first') end, 'Table: first column' },
        { '^', function() M.goto_col(buf, 'first') end, 'Table: first column' },
        { '_', function() M.goto_col(buf, 'first') end, 'Table: first column' },
        { '$', function() M.goto_col(buf, 'last') end, 'Table: last column' },
        { 'gg', function() M.goto_row(buf, 'first') end, 'Table: first row' },
        { 'G', function() M.goto_row(buf, 'last') end, 'Table: last row' },
        { '<CR>', function() edit.open(buf, 'normal') end, 'Table: edit cell (normal)' },
        { 'i', function() edit.open(buf, 'insert_start') end, 'Table: edit cell (insert)' },
        { 'a', function() edit.open(buf, 'insert_end') end, 'Table: edit cell (append)' },
        { 'c', function() edit.open(buf, 'change') end, 'Table: change cell' },
        { 'cc', function() edit.open(buf, 'change') end, 'Table: change cell' },
        { 'o', function() ops.insert_row(buf, 'below') end, 'Table: insert row below' },
        { 'O', function() ops.insert_row(buf, 'above') end, 'Table: insert row above' },
        { 'dd', function() ops.delete_row(buf) end, 'Table: delete row' },
        { 'dic', function() ops.delete_cell(buf) end, 'Table: delete cell' },
        { 'dac', function() ops.delete_cell(buf) end, 'Table: delete cell' },
        { 'yy', function() ops.yank_row(buf) end, 'Table: yank row' },
        { 'yic', function() ops.yank_cell(buf, false) end, 'Table: yank cell' },
        { 'yac', function() ops.yank_cell(buf, true) end, 'Table: yank cell (with padding)' },
        { 'p', function() ops.paste_row(buf, 'below') end, 'Table: paste cell or row below' },
        { 'P', function() ops.paste_row(buf, 'above') end, 'Table: paste cell or row above' },
        { '<leader>mic', function() ops.insert_col(buf, 'right') end, 'Table: insert column right' },
        { '<leader>miC', function() ops.insert_col(buf, 'left') end, 'Table: insert column left' },
        { '<leader>mdc', function() ops.delete_col(buf) end, 'Table: delete column' },
        { '<leader>mmh', function() ops.move_col(buf, -1) end, 'Table: move column left' },
        { '<leader>mml', function() ops.move_col(buf, 1) end, 'Table: move column right' },
        { '<leader>mmj', function() ops.move_row(buf, 1) end, 'Table: move row down' },
        { '<leader>mmk', function() ops.move_row(buf, -1) end, 'Table: move row up' },
        { '<leader>mal', function() ops.set_align(buf, 'left') end, 'Table: align column left' },
        { '<leader>mac', function() ops.set_align(buf, 'center') end, 'Table: align column center' },
        { '<leader>mar', function() ops.set_align(buf, 'right') end, 'Table: align column right' },
        { '<leader>mad', function() ops.set_align(buf, 'default') end, 'Table: align column default' },
        { 'u', function() M.undo(buf, false) end, 'Table: undo' },
        { '<C-r>', function() M.undo(buf, true) end, 'Table: redo' },
        { 'n', function() M.search_next(buf, false) end, 'Table: next search match' },
        { 'N', function() M.search_next(buf, true) end, 'Table: prev search match' },
        { '*', function() M.search_cell(buf, true) end, 'Table: search cell forward' },
        { '#', function() M.search_cell(buf, false) end, 'Table: search cell backward' },
    }

    local saved = {}
    for _, m in ipairs(maps) do
        local lhs, rhs, desc = m[1], m[2], m[3]
        saved[lhs] = vim.fn.maparg(lhs, 'n', false, true)
        vim.keymap.set('n', lhs, rhs, {
            buffer = buf,
            nowait = true,
            silent = true,
            desc = desc,
        })
    end
    st.saved.maps = saved
end

---@param buf integer
---@param st render.md.table.State
local function restore_maps(buf, st)
    if not st.saved.maps then
        return
    end
    for lhs, prev in pairs(st.saved.maps) do
        pcall(vim.keymap.del, 'n', lhs, { buffer = buf })
        if prev and not vim.tbl_isempty(prev) then
            pcall(vim.fn.mapset, 'n', false, prev)
        end
    end
    st.saved.maps = nil
end

---@param st render.md.table.State
function M.hide_cursor(st)
    if st.saved.guicursor == nil then
        st.saved.guicursor = vim.o.guicursor
    end
    vim.o.guicursor = 'a:hor1-RenderMarkdownHiddenCursor'
end

---@param st render.md.table.State
function M.show_cursor(st)
    if st.saved.guicursor ~= nil then
        vim.o.guicursor = st.saved.guicursor
        st.saved.guicursor = nil
    end
end

---@param buf integer
---@param tbl render.md.table.TableMeta
---@param lnum integer 0-based
---@param win integer
---@param skip_refresh? boolean
---@param col_override? integer
function M.enter(buf, tbl, lnum, win, skip_refresh, col_override)
    local st = M.get(buf)
    local keep_col = col_override
        or ((st.active and st.active.table_start == tbl.start_row) and st.active.col or 1)
    st.active = {
        lnum = lnum,
        col = math.max(1, math.min(keep_col, #tbl.cols)),
        table_start = tbl.start_row,
    }
    if st.mode == 'inactive' then
        st.mode = 'navigate'
        st.saved.modifiable = vim.bo[buf].modifiable
        vim.bo[buf].modifiable = false
        M.hide_cursor(st)
        install_maps(buf, st)
    end
    if vim.api.nvim_win_is_valid(win) then
        st.internal_move = true
        vim.api.nvim_win_set_cursor(win, { lnum + 1, 0 })
        if vim.fn.winsaveview().leftcol > 0 then
            vim.api.nvim_win_call(win, function()
                vim.fn.winrestview({ leftcol = 0 })
            end)
        end
    end
    st.last_lnum = lnum
    if not skip_refresh then
        M.refresh(buf, win)
    end
end

---@param buf integer
---@param suppress? boolean
---@param skip_refresh? boolean
function M.exit(buf, suppress, skip_refresh)
    local st = M.states[buf]
    if not st or st.mode == 'inactive' then
        return
    end
    if suppress and st.active then
        st.suppressed_start = st.active.table_start
    end
    if st.edit and st.edit.ewin and vim.api.nvim_win_is_valid(st.edit.ewin) then
        pcall(vim.api.nvim_win_close, st.edit.ewin, true)
    end
    st.edit = nil
    st.mode = 'inactive'
    st.active = nil
    st.search_pos = nil
    restore_maps(buf, st)
    M.show_cursor(st)
    if st.saved.modifiable ~= nil then
        if vim.api.nvim_buf_is_valid(buf) then
            vim.bo[buf].modifiable = st.saved.modifiable
        end
        st.saved.modifiable = nil
    end
    if not skip_refresh then
        local win = M.win_for(buf)
        if win then
            M.refresh(buf, win)
        end
    end
end

---@param buf integer
---@param win integer
---@param enabled boolean
---@param skip_refresh? boolean
function M.on_cursor(buf, win, enabled, skip_refresh)
    local st = M.states[buf]
    if not st then
        return
    end
    if st.mode == 'edit' then
        return
    end
    if st.internal_move then
        st.internal_move = false
        return
    end
    local mode = vim.api.nvim_get_mode().mode
    if not enabled or mode ~= 'n' then
        if st.mode == 'navigate' then
            M.exit(buf, false, skip_refresh)
        end
        return
    end
    if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= buf then
        return
    end
    local pos = vim.api.nvim_win_get_cursor(win)
    local cur_lnum = pos[1] - 1
    local cur_col = pos[2]
    local tbl = M.find_table(st.tables, cur_lnum)
    if not tbl then
        st.suppressed_start = nil
        st.last_lnum = cur_lnum
        st.search_pos = nil
        if st.mode == 'navigate' then
            M.exit(buf, false, skip_refresh)
        end
        return
    end
    if st.suppressed_start == tbl.start_row then
        st.last_lnum = cur_lnum
        return
    end
    local target_lnum = cur_lnum
    if cur_lnum == tbl.delim_row then
        local going_up = st.last_lnum ~= nil and st.last_lnum > cur_lnum
        if going_up then
            target_lnum = tbl.rows[1].lnum
        elseif tbl.rows[2] then
            target_lnum = tbl.rows[2].lnum
        else
            target_lnum = tbl.rows[1].lnum
        end
    end
    local col_override = nil ---@type integer?
    local from_search = false
    if st.pending_search and st.pending_search[1] == target_lnum then
        local pcol = st.pending_search[2]
        st.pending_search = nil
        col_override = col_for_byte(tbl, target_lnum, pcol)
        st.search_pos = { target_lnum, pcol }
        from_search = true
    elseif cur_col > 0 and target_lnum == cur_lnum then
        col_override = col_for_byte(tbl, target_lnum, cur_col)
        if vim.v.hlsearch == 1 and vim.fn.getreg('/') ~= '' then
            st.search_pos = { target_lnum, cur_col }
            from_search = true
        end
    end
    M.enter(buf, tbl, target_lnum, win, true, col_override)
    if from_search and vim.api.nvim_win_is_valid(win) then
        vim.api.nvim_win_call(win, function()
            vim.cmd('normal! zz')
        end)
    end
end

---@param buf? integer
---@param win? integer
function M.enter_at_cursor(buf, win)
    buf = (buf == nil or buf == 0) and vim.api.nvim_get_current_buf() or buf
    win = (win == nil or win == 0) and vim.api.nvim_get_current_win() or win
    local st = M.get(buf)
    st.suppressed_start = nil
    local pos = vim.api.nvim_win_get_cursor(win)
    local cur_lnum = pos[1] - 1
    local tbl = M.find_table(st.tables, cur_lnum)
    if not tbl then
        return
    end
    local target_lnum = cur_lnum
    if cur_lnum == tbl.delim_row then
        target_lnum = tbl.rows[2] and tbl.rows[2].lnum or tbl.rows[1].lnum
    end
    M.enter(buf, tbl, target_lnum, win, false)
end

---@param buf integer
---@param delta integer
function M.move_col(buf, delta)
    local st = M.states[buf]
    if not st or not st.active then
        return
    end
    local tbl = M.find_table(st.tables, st.active.lnum)
    if not tbl then
        M.exit(buf, false)
        return
    end
    st.active.col = math.max(1, math.min(st.active.col + delta, #tbl.cols))
    st.search_pos = nil
    local win = M.win_for(buf)
    if win then
        M.refresh(buf, win)
    end
end

---@param buf integer
---@param delta integer
function M.move_row(buf, delta)
    local st = M.states[buf]
    if not st or not st.active then
        return
    end
    local tbl, ri = M.find_row(st.tables, st.active.lnum)
    if not tbl or not ri then
        M.exit(buf, false)
        return
    end
    local win = M.win_for(buf)
    local next_ri = ri + delta
    if next_ri < 1 then
        local target = math.max(1, tbl.start_row)
        M.exit(buf, false)
        if win then
            vim.api.nvim_win_set_cursor(win, { target, 0 })
        end
        return
    elseif next_ri > #tbl.rows then
        local line_count = vim.api.nvim_buf_line_count(buf)
        local target = math.min(line_count, tbl.end_row + 2)
        M.exit(buf, false)
        if win then
            vim.api.nvim_win_set_cursor(win, { target, 0 })
        end
        return
    end
    local next_lnum = tbl.rows[next_ri].lnum
    st.active.lnum = next_lnum
    st.last_lnum = next_lnum
    st.search_pos = nil
    if win then
        st.internal_move = true
        vim.api.nvim_win_set_cursor(win, { next_lnum + 1, 0 })
        M.refresh(buf, win)
    end
end

---@param buf integer
---@param which 'first'|'last'
function M.goto_col(buf, which)
    local st = M.states[buf]
    if not st or not st.active then
        return
    end
    local tbl = M.find_table(st.tables, st.active.lnum)
    if not tbl then
        return
    end
    st.active.col = which == 'first' and 1 or #tbl.cols
    st.search_pos = nil
    local win = M.win_for(buf)
    if win then
        M.refresh(buf, win)
    end
end

---@param buf integer
---@param which 'first'|'last'
function M.goto_row(buf, which)
    local st = M.states[buf]
    if not st or not st.active then
        return
    end
    local tbl = M.find_table(st.tables, st.active.lnum)
    if not tbl or #tbl.rows == 0 then
        return
    end
    local target = which == 'first' and tbl.rows[1].lnum
        or tbl.rows[#tbl.rows].lnum
    st.active.lnum = target
    st.last_lnum = target
    st.search_pos = nil
    local win = M.win_for(buf)
    if win then
        st.internal_move = true
        vim.api.nvim_win_set_cursor(win, { target + 1, 0 })
        M.refresh(buf, win)
    end
end

---@param buf integer
---@param forward boolean
function M.search_cell(buf, forward)
    local st = M.states[buf]
    if not st or not st.active then
        return
    end
    local tbl, ri = M.find_row(st.tables, st.active.lnum)
    local cell = tbl and ri and tbl.rows[ri].cells[st.active.col]
    if not cell or cell.raw_text == '' then
        return
    end
    -- Strip outer backticks if it's an inline code cell, then escape regex.
    local term = cell.raw_text:gsub('^`(.+)`$', '%1')
    local escaped = vim.fn.escape(term, '\\/.*$^~[]')
    vim.fn.setreg('/', escaped)
    vim.v.searchforward = forward and 1 or 0
    vim.cmd('let v:hlsearch = 1')
    M.search_next(buf, false)
end

---@param buf integer
---@param reverse boolean
function M.search_next(buf, reverse)
    local st = M.states[buf]
    if not st or not st.active then
        return
    end
    local pat = vim.fn.getreg('/')
    if not pat or pat == '' then
        return
    end
    local win = M.win_for(buf)
    if not win then
        return
    end

    vim.cmd('let v:hlsearch = 1')
    local forward = vim.v.searchforward == 1
    if reverse then
        forward = not forward
    end

    local start_lnum = st.active.lnum
    local start_col = 0
    if st.search_pos and st.search_pos[1] == start_lnum then
        start_col = st.search_pos[2]
    else
        local tbl, ri = M.find_row(st.tables, start_lnum)
        local cell = tbl and ri and tbl.rows[ri].cells[st.active.col]
        if cell then
            start_col = forward and cell.pipe_left_end or cell.pipe_right_start
        end
    end

    local flags = (forward and '' or 'b') .. (vim.o.wrapscan and 'w' or 'W')
    local match = { 0, 0 }
    local saved_ei = vim.o.eventignore
    vim.o.eventignore = 'CursorMoved,WinScrolled'
    local ok = pcall(vim.api.nvim_win_call, win, function()
        vim.api.nvim_win_set_cursor(win, { start_lnum + 1, start_col })
        match = vim.fn.searchpos(pat, flags)
        vim.api.nvim_win_set_cursor(win, { start_lnum + 1, 0 })
        vim.fn.winrestview({ leftcol = 0 })
    end)
    vim.o.eventignore = saved_ei

    if not ok or match[1] == 0 then
        return
    end

    local m_lnum = match[1] - 1
    local m_col = match[2] - 1
    local m_tbl = M.find_table(st.tables, m_lnum)
    if m_tbl and m_lnum ~= m_tbl.delim_row then
        local m_col_idx = col_for_byte(m_tbl, m_lnum, m_col) or 1
        st.search_pos = { m_lnum, m_col }
        st.pending_search = nil
        st.suppressed_start = nil
        M.enter(buf, m_tbl, m_lnum, win, true, m_col_idx)
        vim.api.nvim_win_call(win, function()
            vim.cmd('normal! zz')
        end)
        M.refresh(buf, win)
    else
        local dest_line =
            vim.api.nvim_buf_get_lines(buf, m_lnum, m_lnum + 1, false)[1] or ''
        local looks_like_table = dest_line:match('^%s*>?%s*|') ~= nil
        st.search_pos = nil
        st.pending_search = looks_like_table and { m_lnum, m_col } or nil
        M.exit(buf, false, true)
        vim.api.nvim_win_call(win, function()
            vim.api.nvim_win_set_cursor(
                win,
                { match[1], looks_like_table and 0 or m_col }
            )
            vim.fn.winrestview({ leftcol = 0 })
            vim.cmd('normal! zz')
        end)
        M.refresh(buf, win)
    end
end

---@param buf integer
---@param is_redo boolean
function M.undo(buf, is_redo)
    local st = M.states[buf]
    if not st then
        return
    end
    local was_mod = vim.bo[buf].modifiable
    vim.bo[buf].modifiable = true
    pcall(vim.cmd, is_redo and 'silent redo' or 'silent undo')
    vim.bo[buf].modifiable = was_mod
    local win = M.win_for(buf)
    if win then
        M.force_refresh(buf, win)
    end
end

return M
