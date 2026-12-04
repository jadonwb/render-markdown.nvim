local Base = require('render-markdown.render.base')
local Parser = require('render-markdown.parser.table')
local env = require('render-markdown.lib.env')
local iter = require('render-markdown.lib.iter')
local str = require('render-markdown.lib.str')

---@class render.md.render.Table: render.md.Render
---@field private config render.md.table.Config
---@field private data render.md.table.Data
local Render = setmetatable({}, Base)
Render.__index = Render

---@protected
---@return boolean
function Render:setup()
    self.config = self.context.config.pipe_table
    if not self.config.enabled then
        return false
    end
    local parser = Parser.new(self.context, self.config)
    local data = parser:parse(self.node, self.marks)
    if not data then
        return false
    end
    self.data = data
    return true
end

---@protected
function Render:run()
    self:delimiter()

    if
        self.config.interactive
        and self.data.layout.wrap
        and self.config.cell ~= 'overlay'
    then
        self:run_interactive()
        return
    end

    for i, row in ipairs(self.data.rows) do
        local lines = nil ---@type render.md.mark.Line[]?
        local inline_wrap = false
        local wrap_meta = nil ---@type render.md.table.WrapMeta?
        if self.data.layout.wrap and not self:row_fits(row) then
            if self.config.cell ~= 'overlay' then
                inline_wrap = true
                lines, wrap_meta = self:wrapped_row_inline(row)
            else
                lines = self:wrapped_row(row)
            end
        else
            self:row(row)
        end

        if self.data.layout.valid and self:border_equal(row) then
            if i == 1 and self.config.border_enabled then
                self:border_row(row, 'above', inline_wrap and nil or lines)
            elseif i == #self.data.rows and self.config.border_enabled then
                self:border_row(row, 'below', lines)
            elseif i > 1 and i < #self.data.rows and self.config.grid then
                self:border_row(row, 'body', lines)
            end
        end

        if inline_wrap and wrap_meta then
            if (lines and #lines > 0) or #wrap_meta.cells > 0 then
                self.marks:table_wrap(self.config, row.node, lines, wrap_meta)
            end
        elseif lines then
            self.marks:replace(self.config, row.node, lines)
        end
    end
end

---@private
function Render:delimiter()
    local delim = self.data.delim

    local replace = false
    if self.data.layout.wrap and env.win.get(self.context.win, 'wrap') then
        local _, source = delim:line('first', 0)
        local width = str.width(source) + self:indent():size()
        replace = width > env.win.width(self.context.win)
    end

    local delimiter = self:border_line('body', { delimiter = true })

    local line = self:line()
    if self.config.interactive and self.data.layout.wrap then
        -- The indent handler (and any blockquote prefix before delim.start_col)
        -- already renders on this line; only conceal the raw delimiter itself.
        line:extend(delimiter)
        local _, raw = delim:line('first', 0)
        local raw_len = raw and #raw or delim.end_col
        if raw_len > delim.start_col then
            self.marks:add(
                self.config,
                'table_border',
                delim.start_row,
                delim.start_col,
                {
                    priority = 200,
                    end_col = raw_len,
                    conceal = '',
                }
            )
        end
        self.marks:add(self.config, 'table_border', delim.start_row, raw_len, {
            virt_text = line:get(),
            virt_text_pos = 'inline',
        })
    elseif replace then
        line:extend(self.data.prefixes[delim.start_row])
        line:extend(delimiter)
        self.marks:replace(self.config, delim, { line:get() })
    else
        line:pad(str.spaces('start', delim.text))
        line:extend(delimiter)
        line:pad(str.width(delim.text) - line:width())
        self.marks:over(self.config, 'table_border', delim, {
            virt_text = line:get(),
            virt_text_pos = 'overlay',
        })
    end
end

---@class render.md.table.TableMeta
---@field start_row integer
---@field end_row integer
---@field delim_row integer
---@field padding integer
---@field cols render.md.table.MetaCol[]
---@field rows render.md.table.MetaRow[]

---@class render.md.table.MetaCol
---@field width integer
---@field alignment render.md.table.col.Alignment
---@field screen_col integer
---@field box_start integer
---@field box_end integer

---@class render.md.table.MetaRow
---@field lnum integer
---@field is_header boolean
---@field height integer
---@field cells render.md.table.MetaCell[]

---@class render.md.table.MetaCell
---@field pipe_left_end integer
---@field pipe_right_start integer
---@field raw_text string

---@class render.md.table.RowMeta
---@field table_meta render.md.table.TableMeta
---@field row_idx integer
---@field height integer
---@field kind 'first'|'rest'

---@private
function Render:run_interactive()
    local padding = self.config.padding
    local icon_w = str.width(self.config.border[10])
    local first_row = self.data.rows[1]
    local last_row = self.data.rows[#self.data.rows]
    local prefix = self.data.prefixes[first_row.node.start_row] or {}
    local prefix_w = str.line_width(prefix)

    local meta_cols = {} ---@type render.md.table.MetaCol[]
    local x = prefix_w + icon_w
    for _, col in ipairs(self.data.cols) do
        meta_cols[#meta_cols + 1] = {
            width = col.width,
            alignment = col.alignment,
            screen_col = x + padding,
            box_start = x,
            box_end = x + col.width,
        }
        x = x + col.width + icon_w
    end

    ---@type render.md.table.TableMeta
    local table_meta = {
        start_row = first_row.node.start_row,
        end_row = last_row.node.start_row,
        delim_row = self.data.delim.start_row,
        padding = padding,
        cols = meta_cols,
        rows = {},
    }

    for i, row in ipairs(self.data.rows) do
        local lines = self:wrapped_row(row)
        local content_height = #lines
        local lnum = row.node.start_row
        local _, raw = row.node:line('first', 0)
        local raw_len = raw and #raw or row.node.end_col

        local meta_cells = {} ---@type render.md.table.MetaCell[]
        for ci, cell in ipairs(row.cells) do
            local left_end = row.pipes[ci].end_col
            local right_start = row.pipes[ci + 1].start_col
            local raw_cell = raw and raw:sub(left_end + 1, right_start) or cell.node.text
            meta_cells[#meta_cells + 1] = {
                pipe_left_end = left_end,
                pipe_right_start = right_start,
                raw_text = vim.trim(raw_cell),
            }
        end
        table_meta.rows[i] = {
            lnum = lnum,
            is_header = row.node.type == 'pipe_table_header',
            height = content_height,
            cells = meta_cells,
        }

        if raw_len > 0 then
            self.marks:add(self.config, 'table_border', lnum, 0, {
                priority = 200,
                end_col = raw_len,
                conceal = '',
            })
        end

        self.marks:table_row(self.config, lnum, raw_len, {
            virt_text = lines[1],
            virt_text_pos = 'inline',
        }, {
            table_meta = table_meta,
            row_idx = i,
            height = content_height,
            kind = 'first',
        })

        local rest = {} ---@type render.md.mark.Line[]
        for f = 2, content_height do
            rest[#rest + 1] = lines[f]
        end

        if self.data.layout.valid and self:border_equal(row) then
            if i == 1 and self.config.border_enabled then
                self:border_row(row, 'above', nil)
            elseif i == #self.data.rows and self.config.border_enabled then
                self:border_row(row, 'below', rest)
            elseif i > 1 and i < #self.data.rows and self.config.grid then
                self:border_row(row, 'body', rest)
            end
        end

        if #rest > 0 then
            self.marks:table_row(self.config, lnum, 0, {
                virt_lines = rest,
                virt_lines_above = false,
            }, {
                table_meta = table_meta,
                row_idx = i,
                height = content_height,
                kind = 'rest',
            })
        end
    end
end

---@private
---@param row render.md.table.Row
---@return boolean
function Render:row_fits(row)
    local added = self.context.inline:width(row.node)
    for i, cell in ipairs(row.cells) do
        local col = self.data.cols[i]
        local units = assert(cell.units, 'missing cell units')
        local width = Parser.measure(units)
        if width + 2 * self.config.padding > col.width then
            return false
        end
        local left, right = self:shifts(col, cell)
        if width ~= cell.width - cell.space.left - cell.space.right then
            return false
        end
        added = added + math.max(left, 0) + math.max(right, 0) ---@type integer
    end
    if env.win.get(self.context.win, 'wrap') then
        local _, source = row.node:line('first', 0)
        local width = str.width(source) + self:indent():size() + added
        return width <= env.win.width(self.context.win)
    end
    return true
end

---@private
---@param row render.md.table.Row
function Render:row(row)
    local icon = self.config.border[10]
    local header = row.node.type == 'pipe_table_header'
    local highlight = header and self.config.head or self.config.row

    if
        vim.tbl_contains(
            { 'fit', 'trimmed', 'padded', 'raw' },
            self.config.cell
        )
    then
        for _, pipe in ipairs(row.pipes) do
            self.marks:over(self.config, 'table_border', pipe, {
                virt_text = { { icon, highlight } },
                virt_text_pos = 'overlay',
            })
        end
    end

    if vim.tbl_contains({ 'fit', 'trimmed', 'padded' }, self.config.cell) then
        for i, cell in ipairs(row.cells) do
            local left, right = self:shifts(self.data.cols[i], cell)
            self:shift(cell.node, 'left', left)
            self:shift(cell.node, 'right', right)
        end
    elseif self.config.cell == 'overlay' then
        self.marks:over(self.config, 'table_border', row.node, {
            virt_text = { { row.node.text:gsub('|', icon), highlight } },
            virt_text_pos = 'overlay',
        })
    end
end

---@private
---@param row render.md.table.Row
---@return render.md.mark.Line[]
function Render:wrapped_row(row)
    local prefixes = self.data.prefixes
    local padding = self.config.padding
    local icon = self.config.border[10]
    local header = row.node.type == 'pipe_table_header'
    local highlight = header and self.config.head or self.config.row

    local cells = {} ---@type render.md.mark.Line[][]
    local height = 1
    for i, cell in ipairs(row.cells) do
        local col = self.data.cols[i]
        local units = assert(cell.units, 'missing cell units')
        cells[i] = Parser.wrap(units, col.width - 2 * padding)
        height = math.max(height, #cells[i])
    end

    local lines = {} ---@type render.md.mark.Line[]
    for fragment = 1, height do
        local line = self:line()
            :extend(prefixes[row.node.start_row])
            :text(icon, highlight)
        for i, col in ipairs(self.data.cols) do
            local cell = Parser.align(
                cells[i][fragment] or {},
                col.width,
                col.alignment,
                padding,
                highlight
            )
            line:extend(cell)
            line:text(icon, highlight)
        end
        lines[#lines + 1] = line:get()
    end
    return lines
end

---@class render.md.table.WrapMeta
---@field cells render.md.table.WrapCell[]

---@class render.md.table.WrapCell
---@field overflow_start integer
---@field overflow_end integer
---@field fragments render.md.table.WrapFragment[]

---@class render.md.table.WrapFragment
---@field virt_line_idx integer
---@field vcol_offset integer
---@field units render.md.table.Unit[]

---Render fragment 1 of each cell in-place on the real buffer line (so the real
---cursor sits accurately on line 1) and put continuation fragments 2..N in
---virt_lines below, recording byte-to-visual-column metadata for a virtual
---cursor on continuation lines.
---@private
---@param row render.md.table.Row
---@return render.md.mark.Line[], render.md.table.WrapMeta
function Render:wrapped_row_inline(row)
    local prefixes = self.data.prefixes
    local padding = self.config.padding
    local icon = self.config.border[10]
    local header = row.node.type == 'pipe_table_header'
    local highlight = header and self.config.head or self.config.row

    for _, pipe in ipairs(row.pipes) do
        self.marks:over(self.config, 'table_border', pipe, {
            virt_text = { { icon, highlight } },
            virt_text_pos = 'overlay',
        })
    end

    local cell_frags = {} ---@type render.md.table.Fragment[][]
    local cell_meta = {} ---@type table<integer, render.md.table.WrapCell>
    local wrap_cells = {} ---@type render.md.table.WrapCell[]
    local height = 1

    for i, cell in ipairs(row.cells) do
        local col = self.data.cols[i]
        local units = assert(cell.units, 'missing cell units')
        local fragments = Parser.wrap_fragments(units, col.width - 2 * padding)
        cell_frags[i] = fragments
        height = math.max(height, #fragments)

        local pipe_left = row.pipes[i]
        local pipe_right = row.pipes[i + 1]
        local frag1 = fragments[1]

        if #frag1.units == 0 then
            local raw_total = pipe_right.start_col - pipe_left.end_col
            local diff = col.width - raw_total
            if diff > 0 then
                self.marks:add(
                    self.config,
                    'table_border',
                    row.node.start_row,
                    pipe_right.start_col,
                    {
                        priority = 0,
                        virt_text = self:line():pad(diff):get(),
                        virt_text_pos = 'inline',
                    }
                )
            elseif diff < 0 then
                self.marks:add(
                    self.config,
                    'table_border',
                    row.node.start_row,
                    pipe_left.end_col,
                    {
                        priority = 0,
                        end_col = pipe_left.end_col - diff,
                        conceal = '',
                    }
                )
            end
        else
            local extra = col.width - 2 * padding - frag1.width
            local align_left = col.alignment == Parser.Alignment.right and extra
                or col.alignment == Parser.Alignment.center and math.floor(
                    extra / 2
                )
                or 0
            local want_left = padding + align_left
            local want_right = padding + extra - align_left

            local left_spaces = str.spaces('start', cell.node.text)
            local right_spaces = str.spaces('end', cell.node.text)
            local content_start = cell.node.start_col + left_spaces
            local content_end = cell.node.end_col - right_spaces

            -- Left padding adjustment
            local raw_left = math.max(content_start - pipe_left.end_col, 0)
            local left_diff = want_left - raw_left
            if left_diff > 0 then
                self.marks:add(
                    self.config,
                    'table_border',
                    row.node.start_row,
                    pipe_left.end_col,
                    {
                        priority = 0,
                        virt_text = self:line():pad(left_diff):get(),
                        virt_text_pos = 'inline',
                    }
                )
            elseif left_diff < 0 then
                self.marks:add(
                    self.config,
                    'table_border',
                    row.node.start_row,
                    pipe_left.end_col,
                    {
                        priority = 0,
                        end_col = pipe_left.end_col - left_diff,
                        conceal = '',
                    }
                )
            end

            if #fragments > 1 then
                local split_col = content_start
                for _, unit in ipairs(frag1.units) do
                    if unit.end_col and unit.end_col > split_col then
                        split_col = unit.end_col
                    end
                end
                local overflow_end = pipe_right.start_col
                if split_col < overflow_end then
                    self.marks:add(
                        self.config,
                        'table_border',
                        row.node.start_row,
                        split_col,
                        {
                            priority = 200,
                            end_col = overflow_end,
                            conceal = '',
                        }
                    )
                end
                if want_right > 0 then
                    self.marks:add(
                        self.config,
                        'table_border',
                        row.node.start_row,
                        pipe_right.start_col,
                        {
                            priority = 0,
                            virt_text = self:line():pad(want_right):get(),
                            virt_text_pos = 'inline',
                        }
                    )
                end
                local meta = {
                    overflow_start = split_col,
                    overflow_end = overflow_end,
                    fragments = {},
                }
                cell_meta[i] = meta
                wrap_cells[#wrap_cells + 1] = meta
            else
                local raw_right = math.max(pipe_right.start_col - content_end, 0)
                local right_diff = want_right - raw_right
                if right_diff > 0 then
                    self.marks:add(
                        self.config,
                        'table_border',
                        row.node.start_row,
                        pipe_right.start_col,
                        {
                            priority = 0,
                            virt_text = self:line():pad(right_diff):get(),
                            virt_text_pos = 'inline',
                        }
                    )
                elseif right_diff < 0 then
                    self.marks:add(
                        self.config,
                        'table_border',
                        row.node.start_row,
                        pipe_right.start_col + right_diff,
                        {
                            priority = 0,
                            end_col = pipe_right.start_col,
                            conceal = '',
                        }
                    )
                end
            end
        end
    end

    local lines = {} ---@type render.md.mark.Line[]
    local prefix = prefixes[row.node.start_row] or {}
    local prefix_w = str.line_width(prefix)
    local icon_w = str.width(icon)

    for fragment = 2, height do
        local line = self:line():extend(prefix):text(icon, highlight)
        local vcol = prefix_w + icon_w
        local virt_line_idx = fragment - 1
        for i, col in ipairs(self.data.cols) do
            local frag = cell_frags[i][fragment]
            local frag_line = frag and frag.line or {}
            local frag_w = frag and frag.width or 0
            local extra = col.width - 2 * padding - frag_w
            local align_left = col.alignment == Parser.Alignment.right and extra
                or col.alignment == Parser.Alignment.center and math.floor(
                    extra / 2
                )
                or 0
            local aligned = Parser.align(
                frag_line,
                col.width,
                col.alignment,
                padding,
                highlight
            )
            if frag and cell_meta[i] then
                cell_meta[i].fragments[#cell_meta[i].fragments + 1] = {
                    virt_line_idx = virt_line_idx,
                    vcol_offset = vcol + padding + align_left,
                    units = frag.units,
                }
            end
            line:extend(aligned)
            line:text(icon, highlight)
            vcol = vcol + col.width + icon_w
        end
        lines[#lines + 1] = line:get()
    end

    return lines, { cells = wrap_cells }
end

---@private
---@param col render.md.table.Col
---@param cell render.md.table.row.Cell
---@return integer, integer
function Render:shifts(col, cell)
    local space = cell.space
    local fill = col.width - cell.width
    -- delim(20) : --------------------
    -- col(4,7,2): ----XXXXXXX--
    -- fill(7)   :              _______
    if not self.context.conceal:enabled() then
        -- result: ----XXXXXXX--_______
        -- without concealing it is impossible to do full alignment
        return 0, fill
    elseif col.alignment == Parser.Alignment.center then
        -- (7 + 2 - 4) // 2 = 5 // 2 = 2 -> move two spaces to the right
        -- result: __----XXXXXXX--_____
        local shift = math.floor((fill + space.right - space.left) / 2)
        return shift, fill - shift
    elseif col.alignment == Parser.Alignment.right then
        -- 2 - 1 = 1 -> conceal one space on right side
        -- result: -_______----XXXXXXX-
        local shift = space.right - self.config.padding
        return fill + shift, -shift
    else
        -- 4 - 1 = 3 -> conceal three spaces on left side
        -- result: -XXXXXXX--_______---
        local shift = space.left - self.config.padding
        return -shift, fill + shift
    end
end

---Use low priority to include pipe marks
---@private
---@param node render.md.Node
---@param side 'left'|'right'
---@param amount integer
function Render:shift(node, side, amount)
    local col = side == 'left' and node.start_col or node.end_col
    if amount > 0 then
        self.marks:add(self.config, 'table_border', node.start_row, col, {
            priority = 0,
            virt_text = self:line():pad(amount):get(),
            virt_text_pos = 'inline',
        })
    elseif amount < 0 then
        amount = amount - self.context.conceal:width('', 1)
        self.marks:add(
            self.config,
            'table_border',
            node.start_row,
            col + amount,
            {
                priority = 0,
                end_col = col,
                conceal = '',
            }
        )
    end
end

---@private
---@param row render.md.table.Row
---@param position 'above'|'body'|'below'
---@param lines? render.md.mark.Line[]
function Render:border_row(row, position, lines)
    local virtual = true
    local start_row = row.node.start_row
    local line = self:line()

    if position == 'body' then
        line:extend(self.data.prefixes[start_row])
    else
        -- needed for type narrowing
        position = position == 'above' and 'above' or 'below'
        local target_row, target = row.node:line(position, 1)
        virtual = self.config.border_virtual
            or not (target and str.width(target) == 0)
            or not self.context.used:take(target_row)
        start_row = virtual and start_row or target_row
        line:pad(self.data.layout.col)
    end

    line:extend(self:border_line(position, {}))

    if not virtual then
        self.marks:add(self.config, 'table_border', start_row, 0, {
            priority = self.config.border_priority,
            virt_text = line:get(),
            virt_text_pos = 'overlay',
        })
        return
    end

    -- `body` already includes `self.data.prefixes[start_row]`, which contains
    -- the section indent; only prepend indent for `above` and `below`.
    local output = position == 'body' and line:get()
        or self:indent():line(true):extend(line):get()
    if lines then
        local index = position == 'above' and 1 or #lines + 1
        table.insert(lines, index, output)
    else
        self.marks:add(self.config, 'virtual_lines', start_row, 0, {
            virt_lines = { output },
            virt_lines_above = position == 'above',
        })
    end
end

---@private
---@param position 'above'|'body'|'below'
---@param opts { delimiter?: boolean }
---@return render.md.mark.Line
function Render:border_line(position, opts)
    local border = self.config.border
    local indicator = self.config.alignment_indicator
    local base = border[11]

    local parts = iter.list.map(self.data.cols, function(col)
        if
            -- must be on delimiter node
            not opts.delimiter
            -- must have enough space to put the alignment indicator
            or col.width < 3
            -- alignment indicator must be exactly one character wide
            or str.width(indicator) ~= 1
            -- default alignment does not include an indicator
            or col.alignment == Parser.Alignment.default
        then
            return base:rep(col.width)
        elseif col.alignment == Parser.Alignment.left then
            return indicator .. base:rep(col.width - 1)
        elseif col.alignment == Parser.Alignment.right then
            return base:rep(col.width - 1) .. indicator
        else
            return indicator .. base:rep(col.width - 2) .. indicator
        end
    end)

    local index = ({ above = 1, body = 4, below = 7 })[position]

    local text = border[index]
        .. table.concat(parts, border[index + 1])
        .. border[index + 2]

    local highlight = (position == 'above' or opts.delimiter)
            and self.config.head
        or self.config.row

    return self:line():text(text, highlight):get()
end

---@private
---@param row render.md.table.Row
---@return boolean
function Render:border_equal(row)
    if vim.tbl_contains({ 'fit', 'trimmed', 'padded' }, self.config.cell) then
        -- assume table was modified to match
        return true
    elseif self.config.cell == 'raw' then
        -- want the computed widths to match
        for i, cell in ipairs(row.cells) do
            if cell.width ~= self.data.cols[i].width then
                return false
            end
        end
        return true
    elseif self.config.cell == 'overlay' then
        -- want the underlying text widths to match
        return str.width(row.node.text) == str.width(self.data.delim.text)
    else
        return false
    end
end

return Render
