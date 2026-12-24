-- Markdown decorations: headings, breaks, checkboxes, bullets, quotes, code blocks.
-- Passive: rendermark.wrap calls it before laying out the same rows, since wrap's
-- collect_deco reads these extmarks for line widths.
-- A conceal replacement is a single character, so wider glyphs need extra padding.

local M = {}

local ut = require('nvim_config.util.hl')
local html = require 'nvim_config.rendermark.html'

-- Shade of 'Normal', for the code background.
local function code_bg()
    local normal = vim.api.nvim_get_hl(0, { name = 'Normal', link = false })
    return normal.bg and ut.shade(normal.bg, 8) or nil
end

local defaults = {
    -- Only the first glyph char is concealed in; the rest is inline padding.
    checkbox = { unchecked = ' ', checked = ' ' },
    bullet = { '●', '○', '◆' }, -- by nesting depth, cycled
    quote = '▎',
    heading = {
        -- Indent columns per heading level (toggle: vim.g.rendermark_heading_indent).
        per_level = 2,
        indent = false,
    },
    code = {
        min_width = 50,
        pad = 1,
    },
    diagram = {
        -- Fence languages drawn as images; a code-block background would show through.
        disable_deco_langs = { 'plantuml', 'puml', 'uml' },
    },
    dim_checked_sublist = true,
    -- nvim_set_hl specs, or functions returning one (re-run on ColorScheme).
    -- Headings override @markup.heading.N.markdown so wrapped rows stay styled.
    highlight = {
        RendermarkHeading = { bold = true },
        RendermarkRule = { link = 'Comment' },
        RendermarkQuote = { link = 'Comment' },
        RendermarkBullet = { link = 'Comment' },
        RendermarkUnchecked = { link = 'Comment' },
        RendermarkChecked = { link = 'Comment' },
        RendermarkCode = function()
            local bg = code_bg()
            return bg and { bg = bg } or {}
        end,
        RendermarkCodeInfo = function()
            local bg = code_bg()
            local comment = vim.api.nvim_get_hl(0, { name = 'Comment', link = false })
            return bg and { bg = bg, fg = comment.fg } or { link = 'Comment' }
        end,
        ['@markup.heading.1.markdown'] = { link = 'RendermarkHeading' },
        ['@markup.heading.2.markdown'] = { link = 'RendermarkHeading' },
        ['@markup.heading.3.markdown'] = { link = 'RendermarkHeading' },
        ['@markup.heading.4.markdown'] = { link = 'RendermarkHeading' },
        ['@markup.heading.5.markdown'] = { link = 'RendermarkHeading' },
        ['@markup.heading.6.markdown'] = { link = 'RendermarkHeading' },
    },
}

local config = vim.deepcopy(defaults)
local base_ns = vim.api.nvim_create_namespace('rendermark_deco')
local ns = base_ns -- namespace of the render_range call in progress
local fence_query
local fence_highlighters = {}

local function query_source(name)
    local parts = {}
    for _, path in ipairs(vim.treesitter.query.get_files('markdown', name)) do
        parts[#parts + 1] = table.concat(vim.fn.readfile(path), '\n')
    end
    return table.concat(parts, '\n')
end

-- One combined injection makes every parse inject the whole buffer, i.e. every table
-- cell on each typed character. Without it only the visible rows are injected; HTML
-- blocks are then parsed one by one.
local function inject_visible_rows()
    local source = query_source('injections'):gsub('%(#set! injection%.combined%)', '')
    vim.treesitter.query.set('markdown', 'injections', source)
end

-- Each parse of rows drops the injected trees outside them, and the highlighter parses
-- row by row under 'wrap'. Parsing a screenful more on each side keeps those trees.
local function parse_with_margin(parser)
    if rawget(parser, 'parse') then return end
    local parse = parser.parse
    parser.parse = function(self, range, on_parse)
        if type(range) ~= 'table' or self:is_valid(false, range) then return parse(self, range, on_parse) end
        local margin, merged = vim.o.lines, {}
        for _, r in ipairs(type(range[1]) == 'table' and range or { range }) do
            -- { first, last } or { first, col, last, col }
            local first, last = math.max(0, r[1] - margin), (r[4] and r[3] + 1 or r[2]) + margin
            local prev = merged[#merged]
            if prev and first <= prev[2] and first >= prev[1] then
                prev[2] = math.max(prev[2], last)
            else
                merged[#merged + 1] = { first, last }
            end
        end
        return parse(self, merged, on_parse)
    end
end

-- Strip conceal_lines from fence rows so each stays one screen row.
local function query_with_visible_fences()
    if fence_query then return fence_query end
    fence_query = query_source('highlights'):gsub('(%(%#set! conceal ""%)%s*)%(%#set! conceal_lines ""%)', '%1')
    return fence_query
end

function M.visible_fences(buf, enable)
    if enable and fence_highlighters[buf] == vim.treesitter.highlighter.active[buf] then return end
    if not enable and not fence_highlighters[buf] then return end
    if enable then
        local ok, parser = pcall(vim.treesitter.get_parser, buf, 'markdown')
        if not ok then return end
        parse_with_margin(parser)
        vim.treesitter.stop(buf)
        fence_highlighters[buf] = vim.treesitter.highlighter.new(parser,
            { queries = { markdown = query_with_visible_fences() } })
    else
        if fence_highlighters[buf] == vim.treesitter.highlighter.active[buf] then
            vim.treesitter.stop(buf)
            pcall(vim.treesitter.start, buf)
        end
        fence_highlighters[buf] = nil
    end
end

-- `col` is the starting screen column (tab width depends on it).
local function dw(s, col)
    return vim.fn.strdisplaywidth(s, col or 0)
end

local function line_at(buf, row)
    return vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1]
end

-- Rows of the render_range call in progress; marks outside it are dropped so a
-- partial repaint of [first, last) reproduces exactly what it cleared.
local clip_first, clip_last = 0, math.huge

local function mark(buf, row, col, opts)
    if row < clip_first or row >= clip_last or html.is_concealed(buf, row, col) then return end
    pcall(vim.api.nvim_buf_set_extmark, buf, ns, row, col, opts)
end

local deco_query
local function get_query()
    if deco_query == nil then
        local ok, q = pcall(vim.treesitter.query.parse, 'markdown', [[
            (atx_heading) @heading
            (setext_heading (paragraph) @setext)
            [(setext_h1_underline) (setext_h2_underline)] @underline
            (thematic_break) @rule
            (fenced_code_block) @code
            (indented_code_block) @verbatim
            (html_block) @html
            (minus_metadata) @metadata
            (list_item) @item
        ]])
        deco_query = ok and q or false
    end
    return deco_query or nil
end

-- Truthy enables it; a number overrides the per-level column count.
local function heading_cols()
    local g = vim.g.rendermark_heading_indent
    if g == nil then
        return config.heading.indent and config.heading.per_level or 0
    end
    if type(g) == 'number' then
        return g
    end
    return g and config.heading.per_level or 0
end

-- Rendered prefix widths for wrap_text.compute_indent. Refreshed in place.
local metrics = { checkbox = 0, heading = 0 }
function M.metrics()
    metrics.checkbox = dw(config.checkbox.unchecked) + 1
    metrics.heading = heading_cols()
    return metrics
end

-- 'formatlistpat' whose match length is the hanging indent 'breakindent' uses:
-- quote and list markers, minus the columns a checkbox glyph saves.
function M.list_pattern()
    local quote = [[\%(\s*>[> ]*\)\?\s*]]
    local box = [[\[.\]\s\+]]
    local function checkbox(marker, saved)
        saved = math.max(0, saved)
        return ([[\%%(^%s%s%s\)\@=\_^.\{%d}\zs.\{-}\]\s\+]]):format(quote, marker, box, saved)
    end
    local glyph = dw(config.checkbox.unchecked) + 1
    return table.concat({
        checkbox([[[-*+]\s\+]], 2 + 4 - glyph), -- the bullet is hidden as well
        checkbox([[\d\+[.)]\s\+]], 4 - glyph),
        '^' .. quote .. [[\%([-*+]\|\d\+[.)]\)\s\+]],
        [[^\s*>[> ]*]],
    }, [[\|]])
end

-- Block width: widest line + padding + label, at least min_width, at most `limit`.
function M.code_width(widths, lang_w, limit)
    local pad = config.code.pad
    local width = config.code.min_width
    for _, w in ipairs(widths) do
        width = math.max(width, w + pad * 2)
    end
    if lang_w > 0 then
        width = math.max(width, lang_w + pad * 2)
    end
    return limit and math.max(1, math.min(width, limit)) or width
end

-- One virt_line spanning the block, with an optional right-aligned `label`.
function M.code_bar(width, label, indent)
    local chunks = {}
    if indent and indent > 0 then
        chunks[1] = { string.rep(' ', indent) }
    end
    if not label or label == '' then
        chunks[#chunks + 1] = { string.rep(' ', width), 'RendermarkCode' }
        return chunks
    end
    local pad = config.code.pad
    local lead = math.max(0, width - pad - dw(label))
    chunks[#chunks + 1] = { string.rep(' ', lead), 'RendermarkCode' }
    chunks[#chunks + 1] = { label, 'RendermarkCodeInfo' }
    chunks[#chunks + 1] = { string.rep(' ', pad), 'RendermarkCode' }
    return chunks
end

function M.rule_chunks(width)
    return { { string.rep('─', math.max(0, width)), 'RendermarkRule' } }
end

-- Prefix chunks for continuation rows (quote bars); nil for plain spaces.
function M.prefix_chunks(text, indent)
    if indent <= 0 then
        return nil
    end
    local quote = text:match('^%s*>[%s>]*')
    if not quote then
        return nil
    end
    -- Mirror the source prefix char by char, as render_quote conceals it.
    local chunks = {}
    for i = 1, #quote do
        local c = quote:sub(i, i)
        if c == '>' then
            chunks[#chunks + 1] = { config.quote, 'RendermarkQuote' }
        else
            chunks[#chunks + 1] = { c }
        end
    end
    local used = 0
    for _, c in ipairs(chunks) do
        used = used + dw(c[1])
    end
    if used > indent then
        return nil
    end
    if used < indent then
        chunks[#chunks + 1] = { string.rep(' ', indent - used) }
    end
    return chunks
end

local function render_heading(buf, node)
    local marker, inline
    for child in node:iter_children() do
        local t = child:type()
        if t:match('^atx_h%d_marker$') then
            marker = child
        elseif t == 'inline' then
            inline = child
        end
    end
    if not marker then
        return
    end
    local row, s_col, _, e_col = marker:range()
    local line = line_at(buf, row)
    if not line then
        return
    end
    local text_col = line:find('%S', e_col + 1)
    local stop = text_col and (text_col - 1) or #line
    mark(buf, row, s_col, { end_col = stop, conceal = '' })
    local closing = line:find('[ \t]+#+[ \t]*$', e_col + 1)
    if closing then
        local start = math.max(stop, closing - 1)
        if start < #line then mark(buf, row, start, { end_col = #line, conceal = '' }) end
    end
    local cols = heading_cols()
    if cols > 0 then
        -- Inline virt_text, since a conceal replacement is one character only.
        local level = e_col - s_col
        if level > 1 then
            mark(buf, row, s_col, {
                virt_text = { { string.rep(' ', (level - 1) * cols) } },
                virt_text_pos = 'inline',
            })
        end
    end
    if inline then
        local irow, icol, ierow, iecol = inline:range()
        mark(buf, irow, icol, {
            end_row = ierow,
            end_col = iecol,
            hl_group = 'RendermarkHeading',
        })
    end
end

-- Standalone thematic break, after its container's indent and quote bars.
local function render_rule(buf, node, rule_width)
    local row, col = node:range()
    local line = line_at(buf, row) or ''
    local prefix = line:match('^[%s>]*')
    col = math.max(col, #prefix)
    mark(buf, row, col, { end_col = #line, conceal = '' })
    mark(buf, row, col, {
        virt_text = M.rule_chunks(rule_width - dw(prefix)),
        virt_text_pos = 'overlay',
    })
end

local function bullet_for(depth)
    local list = config.bullet
    if #list == 0 then
        return nil
    end
    return list[((depth - 1) % #list) + 1]
end

local function list_depth(node)
    local depth, parent = 0, node:parent()
    while parent do
        if parent:type() == 'list' then
            depth = depth + 1
        end
        parent = parent:parent()
    end
    return depth
end

-- Verbatim/table rows inside `node`; a checked item's dim skips them.
local function collect_verbatim_rows(node, out)
    for child in node:iter_children() do
        local t = child:type()
        if t == 'fenced_code_block' or t == 'indented_code_block'
            or t == 'pipe_table' then
            local r1, _, r2, c2 = child:range()
            for row = r1, (c2 == 0 and r2 - 1 or r2) do
                out[row] = true
            end
        else
            collect_verbatim_rows(child, out)
        end
    end
end

local function list_marker_col(line)
    local indent = line:match('^(%s*)[%-%*%+]%s+')
        or line:match('^(%s*)%d+[%.%)]%s+')
    return indent and #indent or nil
end

local function render_list_item(buf, node, cur)
    local marker, box, checked
    for child in node:iter_children() do
        local t = child:type()
        if t:match('^list_marker_') then
            marker = child
        elseif t == 'task_list_marker_unchecked' then
            box, checked = child, false
        elseif t == 'task_list_marker_checked' then
            box, checked = child, true
        end
    end
    if not marker then
        return
    end
    local row, m_s, _, m_e = marker:range()
    -- Nested markers include their indent ('  - '); skip it.
    local line = line_at(buf, row) or ''
    local off = line:sub(m_s + 1, m_e):find('%S')
    if not off then
        return
    end
    local c_s = m_s + off - 1
    local box_end = c_s

    local unordered = marker:type():match('^list_marker_[mps]') ~= nil
    local b_s, b_e
    if box then
        local _
        _, b_s, _, b_e = box:range()
    else
        local state = line:sub(m_e + 1):match('^%[([ xX])%]%s*$')
        if state then
            b_s, b_e, checked = m_e, m_e + 3, state ~= ' '
        end
    end

    if b_s then
        -- Keep ordered markers visible beside the glyph.
        local glyph = checked and config.checkbox.checked or config.checkbox.unchecked
        local hl = checked and 'RendermarkChecked' or 'RendermarkUnchecked'
        local head = vim.fn.strcharpart(glyph, 0, 1)
        box_end = b_e
        if unordered then mark(buf, row, c_s, { end_col = m_e, conceal = '' }) end
        mark(buf, row, b_s, { end_col = b_e, conceal = head, hl_group = hl })
        -- Rest of the glyph is drawn after the box.
        local pad = glyph:sub(#head + 1)
        -- No inline pad on the cursor row, where conceal yields.
        if pad ~= '' and row ~= cur then
            mark(buf, row, b_e, {
                virt_text = { { pad, hl } },
                virt_text_pos = 'inline',
            })
        end
    elseif unordered then
        -- '- ' -> '<bullet> ' (ordered lists left alone).
        local glyph = bullet_for(list_depth(node))
        if glyph then
            mark(buf, row, c_s, {
                end_col = c_s + 1,
                conceal = glyph,
                hl_group = 'RendermarkBullet',
            })
        end
    end

    -- Dim a completed item row by row, so collect_deco can forward it to wrapped rows.
    if checked and config.dim_checked_sublist then
        local i_row, _, e_row, e_col = node:range()
        local skip = {}
        collect_verbatim_rows(node, skip)
        for r = i_row, (e_col == 0 and e_row - 1 or e_row) do
            local text = line_at(buf, r)
            -- Stop at a sibling marker the parser absorbed into this node.
            local next_marker = r > i_row and text and list_marker_col(text)
            if next_marker and next_marker <= c_s then
                break
            end
            -- Past the checkbox, so the glyph keeps its highlight.
            local from = r == i_row and box_end or 0
            if text and #text > from and not skip[r] then
                mark(buf, r, from, {
                    end_row = r,
                    end_col = #text,
                    hl_group = 'Comment',
                    hl_eol = true,
                })
            end
        end
    end
end

-- Returns the block's row span. `cur` is the 0-based cursor row, or nil.
local function render_code(buf, node, first, last, cur, view_width)
    local r1, c1, r2, c2 = node:range()
    if c2 == 0 then
        r2 = r2 - 1
    end
    local lang, closing
    for child in node:iter_children() do
        if child:type() == 'info_string' then
            lang = vim.treesitter.get_node_text(child, buf):match('^%S+')
        elseif child:type() == 'fenced_code_block_delimiter' then
            local row = child:range()
            if row > r1 then closing = row end
        end
    end
    -- Inside a quote the node also covers the next row's '> '.
    if closing then r2 = closing end
    if lang and vim.tbl_contains(config.diagram.disable_deco_langs, lang:lower()) then
        return r1, r2
    end

    local pad = config.code.pad
    -- Every row must cover exactly columns [indent_w, indent_w + width).
    local indent_w = dw((line_at(buf, r1) or ''):sub(1, c1))
    -- Content row geometry: background start byte, missing indent, drawn width.
    local function row_geom(line)
        local start = math.min(c1, #line)
        return start, indent_w - dw(line:sub(1, start)),
            dw(line:sub(start + 1), indent_w + pad)
    end
    -- Read the whole block: width depends on off-screen rows too.
    local body_end = closing or r2 + 1
    local body = vim.api.nvim_buf_get_lines(buf, r1 + 1, body_end, false)
    local widths = {}
    for _, line in ipairs(body) do
        local _, lead, text_w = row_geom(line)
        widths[#widths + 1] = lead + text_w
    end
    local width = M.code_width(widths, lang and dw(lang) or 0, view_width - indent_w)

    -- One row of the background rectangle.
    local function paint_row(row, line)
        local start, lead, text_w = row_geom(line)
        -- Left edge: always placed, so blank rows leave no hole.
        if lead + pad > 0 then
            mark(buf, row, start, {
                virt_text = { { string.rep(' ', lead + pad), 'RendermarkCode' } },
                virt_text_pos = 'inline',
            })
        end
        if #line > start then
            -- rendermark.wrap clips a line wider than the block; fill to the edge.
            local clipped = pad + lead + text_w > width
            mark(buf, row, start, {
                end_row = clipped and row + 1 or nil, end_col = clipped and 0 or #line,
                hl_group = 'RendermarkCode', hl_eol = clipped or nil, strict = false,
            })
        end
        -- Right edge: 'inline', not 'eol', which leaves a gap column at line end.
        local fill = width - pad - lead - text_w
        if fill > 0 then
            mark(buf, row, #line, {
                virt_text = { { string.rep(' ', fill), 'RendermarkCode' } },
                virt_text_pos = 'inline',
            })
        end
    end

    -- Bars sit on the fence rows themselves, for smooth scrolling.
    local function place_bar(fence, label)
        if fence < first or fence >= last then return end
        local line = line_at(buf, fence) or ''
        if cur == fence then
            paint_row(fence, line) -- keep the source editable under the cursor
        else
            local start, lead = row_geom(line)
            mark(buf, fence, start, { end_col = #line, conceal = '' })
            mark(buf, fence, start, {
                virt_text = M.code_bar(width, label, lead),
                virt_text_pos = 'overlay',
            })
        end
    end
    place_bar(r1, lang)
    if closing then place_bar(closing, nil) end

    for row = math.max(r1 + 1, first), math.min(body_end - 1, last - 1) do
        local line = body[row - r1]
        if line then
            paint_row(row, line)
        end
    end
    return r1, r2, c1
end

-- Quote markers from raw text: the grammar marks only the first line. `limit`
-- keeps a '>' that belongs to quoted code literal.
local function render_quote(buf, row, line, limit, cur, wrap_width)
    local prefix = line:sub(1, limit or -1):match('^%s*>[%s>]*')
    if not prefix then
        return
    end
    -- The conceal draws the first screen row, the overlay repeats it on wrapped ones.
    local wraps = row ~= cur and (dw(line) >= wrap_width or line:lower():find('<br', 1, true))
    for i = 1, #prefix do
        if prefix:sub(i, i) == '>' then
            mark(buf, row, i - 1, {
                end_col = i,
                conceal = config.quote,
                hl_group = 'RendermarkQuote',
            })
            if wraps then
                mark(buf, row, i - 1, {
                    virt_text = { { config.quote, 'RendermarkQuote' } },
                    virt_text_pos = 'overlay',
                    virt_text_repeat_linebreak = true,
                })
            end
        end
    end
end

-- Decorate rows [first, last). `cursor_row` is 1-based.
function M.render_range(buf, first, last, rule_width, cursor_row, target_ns, wrap_width)
    local q = get_query()
    if not q then
        return
    end
    local ok, parser = pcall(vim.treesitter.get_parser, buf, 'markdown')
    if not ok or not parser then
        return
    end
    local ok_tree, trees = pcall(function() return parser:parse({ first, last }) end)
    local tree = ok_tree and trees and trees[1]
    if not tree then
        return
    end

    local cur = cursor_row and cursor_row - 1
    local verbatim, quote_limit = {}, {}
    ns = target_ns or base_ns
    clip_first, clip_last = first, last
    for id, node in q:iter_captures(tree:root(), buf, first, last) do
        local name = q.captures[id]
        if name == 'heading' then
            render_heading(buf, node)
        elseif name == 'setext' then
            local r1, c1, r2, c2 = node:range()
            for row = math.max(r1, first), math.min(c2 == 0 and r2 - 1 or r2, last - 1) do
                local line = line_at(buf, row)
                mark(buf, row, row == r1 and c1 or 0, {
                    end_col = row == r2 and c2 or #line,
                    hl_group = 'RendermarkHeading',
                })
            end
        elseif name == 'underline' then
            -- Drawn as a rule: hiding the row would shift the text below it
            -- whenever the cursor passes.
            local row, col = node:range()
            local line = line_at(buf, row) or ''
            if row ~= cur and row < clip_last then
                mark(buf, row, col, {
                    virt_text = M.rule_chunks(dw(vim.trim(line:sub(col + 1)))),
                    virt_text_pos = 'overlay',
                })
            end
        elseif name == 'rule' then
            local row = node:range()
            if row ~= cur then render_rule(buf, node, rule_width) end
        elseif name == 'item' then
            render_list_item(buf, node, cur)
        elseif name == 'code' then
            local r1, r2, col = render_code(buf, node, first, last, cur, rule_width)
            for row = r1, r2 do
                if col and col > 0 then quote_limit[row] = col else verbatim[row] = true end
            end
        elseif name == 'verbatim' or name == 'metadata' or name == 'html' then
            -- Literal rows: a leading '>' is not a quote.
            local r1, c1, r2, c2 = node:range()
            if name ~= 'html' or (line_at(buf, r1) or ''):sub(c1 + 1):match('^%s*<!%-%-') then
                for row = math.max(r1, first), math.min(c2 == 0 and r2 - 1 or r2, last - 1) do
                    verbatim[row] = true
                end
            end
        end
    end

    for row = first, last - 1 do
        if not verbatim[row] then
            local line = line_at(buf, row)
            if line then
                render_quote(buf, row, line, quote_limit[row], cur, wrap_width or rule_width)
            end
        end
    end
    clip_first, clip_last = 0, math.huge
end

-- Rows [first, last), default all.
function M.clear(buf, first, last, target_ns)
    vim.api.nvim_buf_clear_namespace(buf, target_ns or base_ns, first or 0, last or -1)
end

local function define_highlights()
    for group, spec in pairs(config.highlight) do
        if type(spec) == 'function' then spec = spec() end
        vim.api.nvim_set_hl(0, group, spec)
    end
end

function M.setup(opts)
    config = vim.tbl_deep_extend('force', vim.deepcopy(defaults), opts or {})
    -- Replace, not merge: a kept { link } would win over { fg }.
    for group, spec in pairs((opts or {}).highlight or {}) do
        config.highlight[group] = spec
    end
    define_highlights()
    inject_visible_rows()
    vim.api.nvim_create_autocmd('ColorScheme', {
        group = vim.api.nvim_create_augroup('rendermark_deco', { clear = true }),
        callback = define_highlights,
    })
end

return M
