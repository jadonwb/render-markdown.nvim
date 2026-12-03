-- Atomic row and column structural operations for interactive tables.
--
-- Adapted from markdown-pipetable.nvim (MIT License, Copyright (c) 2026 Dominic Lee).

local M = {}

---@param buf integer
---@param fn fun()
local function with_modifiable(buf, fn)
    local was_mod = vim.bo[buf].modifiable
    vim.bo[buf].modifiable = true
    local ok, err = pcall(fn)
    vim.bo[buf].modifiable = was_mod
    if not ok then
        error(err)
    end
end

---@param cells string[]
---@return string
local function format_row(cells)
    local parts = {}
    for _, c in ipairs(cells) do
        local trimmed = vim.trim(c)
        parts[#parts + 1] = trimmed == '' and '   ' or (' ' .. trimmed .. ' ')
    end
    return '|' .. table.concat(parts, '|') .. '|'
end

---@param align render.md.table.col.Alignment
---@return string
local function format_delim_cell(align)
    if align == 'left' then
        return ' :--- '
    elseif align == 'right' then
        return ' ---: '
    elseif align == 'center' then
        return ' :---: '
    else
        return ' --- '
    end
end

---@param buf integer
---@param tbl render.md.table.TableMeta
---@param new_lnum integer 0-based
---@param new_col? integer
local function finish_op(buf, tbl, new_lnum, new_col)
    local nav = require('render-markdown.table')
    local st = nav.peek(buf)
    if st and st.active then
        st.active.lnum = new_lnum
        st.last_lnum = new_lnum
        if new_col then
            st.active.col = new_col
        end
    end
    local win = nav.win_for(buf)
    if win and st then
        st.internal_move = true
        vim.api.nvim_win_set_cursor(win, { new_lnum + 1, 0 })
        nav.force_refresh(buf, win)
    end
    local _ = tbl
end

---@param buf integer
---@param where 'above'|'below'
function M.insert_row(buf, where)
    local nav = require('render-markdown.table')
    local st = nav.peek(buf)
    if not st or not st.active then
        return
    end
    local tbl, ri = nav.find_row(st.tables, st.active.lnum)
    if not tbl or not ri then
        return
    end
    local blank = {}
    for i = 1, #tbl.cols do
        blank[i] = '...'
    end
    local line = format_row(blank)
    local insert_at
    if ri == 1 and where == 'below' then
        insert_at = tbl.delim_row + 1
    elseif where == 'above' then
        insert_at = ri == 1 and tbl.delim_row + 1 or tbl.rows[ri].lnum
    else
        insert_at = tbl.rows[ri].lnum + 1
    end
    with_modifiable(buf, function()
        vim.api.nvim_buf_set_lines(buf, insert_at, insert_at, false, { line })
    end)
    finish_op(buf, tbl, insert_at)
end

---@param buf integer
function M.delete_row(buf)
    local nav = require('render-markdown.table')
    local st = nav.peek(buf)
    if not st or not st.active then
        return
    end
    local tbl, ri = nav.find_row(st.tables, st.active.lnum)
    if not tbl or not ri or ri == 1 or #tbl.rows <= 2 then
        return
    end
    local lnum = tbl.rows[ri].lnum
    st.yanked_row = vim.api.nvim_buf_get_lines(buf, lnum, lnum + 1, false)[1]
    with_modifiable(buf, function()
        vim.api.nvim_buf_set_lines(buf, lnum, lnum + 1, false, {})
    end)
    local next_lnum = ri < #tbl.rows and lnum or tbl.rows[ri - 1].lnum
    finish_op(buf, tbl, next_lnum)
end

---@param buf integer
function M.yank_row(buf)
    local nav = require('render-markdown.table')
    local st = nav.peek(buf)
    if not st or not st.active then
        return
    end
    local lnum = st.active.lnum
    local line = vim.api.nvim_buf_get_lines(buf, lnum, lnum + 1, false)[1]
    if line then
        st.yanked_row = line
        vim.fn.setreg('"', line, 'l')
    end
end

---@param buf integer
---@param where 'above'|'below'
function M.paste_row(buf, where)
    local nav = require('render-markdown.table')
    local st = nav.peek(buf)
    if not st or not st.active or not st.yanked_row then
        return
    end
    local tbl, ri = nav.find_row(st.tables, st.active.lnum)
    if not tbl or not ri then
        return
    end
    local insert_at
    if ri == 1 and where == 'below' then
        insert_at = tbl.delim_row + 1
    elseif where == 'above' then
        insert_at = ri == 1 and tbl.delim_row + 1 or tbl.rows[ri].lnum
    else
        insert_at = tbl.rows[ri].lnum + 1
    end
    with_modifiable(buf, function()
        vim.api.nvim_buf_set_lines(buf, insert_at, insert_at, false, { st.yanked_row })
    end)
    finish_op(buf, tbl, insert_at)
end

---@param buf integer
---@param delta integer -1 = up, 1 = down
function M.move_row(buf, delta)
    local nav = require('render-markdown.table')
    local st = nav.peek(buf)
    if not st or not st.active then
        return
    end
    local tbl, ri = nav.find_row(st.tables, st.active.lnum)
    if not tbl or not ri or ri == 1 then
        return
    end
    local target_ri = ri + delta
    if target_ri < 2 or target_ri > #tbl.rows then
        return
    end
    local l1 = tbl.rows[ri].lnum
    local l2 = tbl.rows[target_ri].lnum
    local top, bot = math.min(l1, l2), math.max(l1, l2)
    local lines = vim.api.nvim_buf_get_lines(buf, top, bot + 1, false)
    lines[1], lines[#lines] = lines[#lines], lines[1]
    with_modifiable(buf, function()
        vim.api.nvim_buf_set_lines(buf, top, bot + 1, false, lines)
    end)
    finish_op(buf, tbl, l2)
end

---@param buf integer
---@param tbl render.md.table.TableMeta
---@param transform_cells fun(cells: string[], is_delim: boolean): string[]
---@param new_col integer
local function rewrite_table_cols(buf, tbl, transform_cells, new_col)
    local new_lines = {} ---@type string[]
    local delim_parts = {} ---@type string[]
    for _, col in ipairs(tbl.cols) do
        delim_parts[#delim_parts + 1] = format_delim_cell(col.alignment)
    end
    local row_by_lnum = {} ---@type table<integer, render.md.table.MetaRow>
    for _, r in ipairs(tbl.rows) do
        row_by_lnum[r.lnum] = r
    end

    for lnum = tbl.start_row, tbl.end_row do
        if lnum == tbl.delim_row then
            local parts = transform_cells(delim_parts, true)
            new_lines[#new_lines + 1] = '|' .. table.concat(parts, '|') .. '|'
        elseif row_by_lnum[lnum] then
            local raw_cells = {}
            for _, c in ipairs(row_by_lnum[lnum].cells) do
                raw_cells[#raw_cells + 1] = c.raw_text
            end
            new_lines[#new_lines + 1] = format_row(transform_cells(raw_cells, false))
        else
            new_lines[#new_lines + 1] =
                vim.api.nvim_buf_get_lines(buf, lnum, lnum + 1, false)[1] or ''
        end
    end

    with_modifiable(buf, function()
        vim.api.nvim_buf_set_lines(buf, tbl.start_row, tbl.end_row + 1, false, new_lines)
    end)
    local nav = require('render-markdown.table')
    local st = nav.peek(buf)
    finish_op(buf, tbl, st and st.active and st.active.lnum or tbl.start_row, new_col)
end

---@param buf integer
---@param side 'left'|'right'
function M.insert_col(buf, side)
    local nav = require('render-markdown.table')
    local st = nav.peek(buf)
    if not st or not st.active then
        return
    end
    local tbl = nav.find_table(st.tables, st.active.lnum)
    if not tbl then
        return
    end
    local idx = side == 'left' and st.active.col or (st.active.col + 1)
    rewrite_table_cols(buf, tbl, function(cells, is_delim)
        local out = vim.list_extend({}, cells)
        table.insert(out, idx, is_delim and ' --- ' or '...')
        return out
    end, idx)
end

---@param buf integer
function M.delete_col(buf)
    local nav = require('render-markdown.table')
    local st = nav.peek(buf)
    if not st or not st.active then
        return
    end
    local tbl = nav.find_table(st.tables, st.active.lnum)
    if not tbl or #tbl.cols <= 1 then
        return
    end
    local col = st.active.col
    rewrite_table_cols(buf, tbl, function(cells)
        local out = vim.list_extend({}, cells)
        table.remove(out, col)
        return out
    end, math.min(col, #tbl.cols - 1))
end

---@param buf integer
---@param delta integer -1 = left, 1 = right
function M.move_col(buf, delta)
    local nav = require('render-markdown.table')
    local st = nav.peek(buf)
    if not st or not st.active then
        return
    end
    local tbl = nav.find_table(st.tables, st.active.lnum)
    if not tbl then
        return
    end
    local col = st.active.col
    local target = col + delta
    if target < 1 or target > #tbl.cols then
        return
    end
    rewrite_table_cols(buf, tbl, function(cells)
        local out = vim.list_extend({}, cells)
        out[col], out[target] = out[target], out[col]
        return out
    end, target)
end

---@param buf integer
---@param align render.md.table.col.Alignment
function M.set_align(buf, align)
    local nav = require('render-markdown.table')
    local st = nav.peek(buf)
    if not st or not st.active then
        return
    end
    local tbl = nav.find_table(st.tables, st.active.lnum)
    if not tbl then
        return
    end
    local parts = {}
    for i, col in ipairs(tbl.cols) do
        local a = i == st.active.col and align or col.alignment
        parts[#parts + 1] = format_delim_cell(a)
    end
    local line = '|' .. table.concat(parts, '|') .. '|'
    with_modifiable(buf, function()
        vim.api.nvim_buf_set_lines(buf, tbl.delim_row, tbl.delim_row + 1, false, { line })
    end)
    finish_op(buf, tbl, st.active.lnum, st.active.col)
end

return M
