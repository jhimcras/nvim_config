local M = {}

local function escaped(line, col)
    local first = col
    while first > 1 and line:sub(first - 1, first - 1) == '\\' do
        first = first - 1
    end
    return (col - first) % 2 == 1
end

local function inline_syntax(line)
    if not line:find('`', 1, true) and not line:find('](', 1, true) then return {}, {} end
    -- The Markdown inline grammar rejects angle brackets in valid link titles.
    -- Mask them for parsing while keeping every source byte offset unchanged.
    local masked = line:gsub([[(%]%([^%s]+%s+)(["'])(.-)%2(%s*%))]], function(prefix, quote, title, suffix)
        return prefix .. quote .. title:gsub('[<>]', 'x') .. quote .. suffix
    end)
    local ok, parser = pcall(vim.treesitter.get_string_parser, masked, 'markdown_inline')
    if not ok then return {}, {} end
    local tree = parser:parse()[1]
    local syntax, conceal, repaired = {}, {}, {}
    local function walk(node)
        local kind = node:type()
        local _, first, _, last = node:range()
        if kind == 'code_span' or kind == 'link_destination' or kind == 'link_title' then
            syntax[first + 1] = last
        end
        if kind == 'code_span_delimiter' then
            conceal[first + 1] = last
        elseif kind == 'inline_link' then
            local changed = line:sub(first + 1, last) ~= masked:sub(first + 1, last)
            for child in node:iter_children() do
                if child:type() ~= 'link_text' then
                    local _, a, _, b = child:range()
                    conceal[a + 1] = b
                    if changed then repaired[a + 1] = b end
                end
            end
        end
        for child in node:iter_children() do walk(child) end
    end
    walk(tree:root())
    return syntax, conceal, repaired
end

function M.scan(line, in_comment, inline_code)
    local tokens = {}
    if not in_comment and not line:find('<', 1, true) then return tokens, false, {} end
    local source = line
    -- A delimiter from another row cannot open a new span in the line parser.
    if inline_code then
        for first, last in pairs(inline_code) do
            source = source:sub(1, first - 1) .. string.rep('x', last - first + 1) .. source:sub(last + 1)
        end
    end
    local syntax, conceal, repaired = inline_syntax(source)
    if inline_code then
        for first, last in pairs(inline_code) do syntax[first] = last end
    end
    local from = 1
    while from <= #line do
        local first = in_comment and from or line:find('<', from, true)
        if not first then break end
        local literal
        for start, finish in pairs(syntax) do
            if first >= start and first <= finish then literal = finish; break end
        end
        if literal and not in_comment then
            from = literal + 1
        elseif in_comment or line:sub(first, first + 3) == '<!--' and not escaped(line, first) then
            local _, last = line:find('-->', in_comment and first or first + 4, true)
            in_comment = last == nil
            from = (last or #line) + 1
        else
            local _, name_end, slash, name = line:find('^<(/?)([%a][%w:_%-]*)', first)
            from = first + 1
            if name and not escaped(line, first) and line:sub(name_end + 1, name_end + 1):match('[%s/>]') then
                local pos = name_end + 1
                local boundary = line:find("[\"'<>]", pos)
                while boundary do
                    local char = line:sub(boundary, boundary)
                    if char == '>' then
                        tokens[#tokens + 1] = {
                            first = first, last = boundary, name = name:lower(), close = slash == '/',
                            attrs = line:sub(name_end + 1, boundary - 1),
                        }
                        from = boundary + 1
                        break
                    elseif char == '<' then
                        break
                    end
                    local quote_end = line:find(char, boundary + 1, true)
                    if not quote_end then break end
                    boundary = line:find("[\"'<>]", quote_end + 1)
                end
            end
        end
    end
    return tokens, in_comment, conceal, repaired
end

function M.has_attribute(attrs, target)
    local pos = 1
    while true do
        local _, last, name = attrs:find('^%s*([^%s=/]+)', pos)
        if not name then return false end
        if name:lower() == target then return true end
        pos = last + 1
        local _, eq = attrs:find('^%s*=%s*', pos)
        if eq then
            local quote = attrs:sub(eq + 1, eq + 1)
            if quote == '"' or quote == "'" then
                pos = (attrs:find(quote, eq + 2, true) or #attrs) + 1
            else
                local _, finish = attrs:find('^%S*', eq + 1)
                pos = finish + 1
            end
        end
    end
end

return M
